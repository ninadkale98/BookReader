import AVFoundation
import Foundation
import Speech

/// Talk mode audio: listens and speaks at the same time.
/// - Mic through the voice-processing (echo-cancelling) input, so the AI's own voice isn't heard as the reader.
/// - The reader's turn ends when they pause for 1.2 s (no new words, mic quiet). Apple's on-device speech recognizer
///   only tells us when words are being said (pause + interrupt); the words themselves are transcribed by DeepSeek.
/// - The answer is spoken by Vincent (HeyGen Voice Turbo via our /speech), sentence by sentence as it is written,
///   streamed into one player so there are no gaps. No device voice.
@MainActor
final class TalkEngine: ObservableObject {
    enum State: Equatable { case off, listening, thinking, speaking, paused }

    @Published private(set) var state: State = .off {
        didSet {
            #if DEBUG
            if state != oldValue { talkLog("state \(state)") }
            #endif
        }
    }
    @Published private(set) var level: Float = 0            // mic level 0…1 (the orb ripples with it)
    @Published private(set) var heard = ""                    // live words (for the "Listening…" line)

    /// The reader finished a turn (paused): 16 kHz mono 16-bit WAV of what they said.
    var onTurn: ((Data) -> Void)?
    /// The reader started talking over the AI.
    var onInterrupt: (() -> Void)?
    var token: (() async throws -> String)?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!
    private let recFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private let sink = TapSink()                              // audio-thread side: level, recognizer feed, recording
    private var configObserver: NSObjectProtocol?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var wordsAtSpeakStart = 0

    /// End of the reader's turn: this long with no new words (and the mic quiet), after they've said something.
    static let endPause: TimeInterval = 1.2
    /// …or this long with no new words even if the room is noisy, so a TV or fan can't keep the turn open forever.
    static let endPauseNoisy: TimeInterval = 2.5
    private var wordCount = 0
    private var lastWordAt = Date.distantPast
    private var lastLoudAt = Date.distantPast
    private var pauseTimer: Timer?

    private var sentences: [String] = []
    private var speakTask: Task<Void, Never>?
    private var answerComplete = false
    private var pendingBuffers = 0
    private var generation = 0

    // MARK: lifecycle
    static func requestPermissions() async -> Bool {
        let mic = await Recorder.requestPermission()
        let speech = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
        return mic && speech
    }

    func start() throws {
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try s.setActive(true)
        #endif
        let input = engine.inputNode
        do { try input.setVoiceProcessingEnabled(true) }      // echo cancellation: don't hear Vincent as the reader
        catch {
            #if DEBUG
            talkLog("voice processing failed: \(error)")
            #endif
        }
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {   // no usable microphone (AVAudioEngine would raise)
            throw NSError(domain: "HelloBook.Talk", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone available."])
        }
        sink.configure(from: inFormat, to: recFormat)
        sink.onLevel = { [weak self] l in
            DispatchQueue.main.async {
                guard let self else { return }
                self.level = l
                if l > 0.45 { self.lastLoudAt = Date() }        // ≈ −27 dBFS: someone is talking
            }
        }
        let sink = self.sink
        // AVAudioEngine raises Objective-C exceptions on misuse; catch them here (see ObjCCatch.m)
        var startError: Error?
        try ObjC.attempt { [engine, player, playFormat] in
            if player.engine == nil { engine.attach(player) }
            engine.connect(player, to: engine.mainMixerNode, format: playFormat)
            input.removeTap(onBus: 0)                        // a tap left over from a stop while the engine was down
            input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { buf, _ in sink.handle(buf) }   // audio thread
            engine.prepare()
            do { try engine.start() } catch { startError = error }
        }
        if let startError { throw startError }
        // enabling echo cancellation (or AirPods connecting) can reconfigure the hardware and stop the engine:
        // restart it whenever that happens while Talk mode is on
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureRunning() }
        }
        #if DEBUG
        talkLog("engine started: running=\(engine.isRunning) in=\(inFormat) recognizer=\(recognizer?.isAvailable ?? false)")
        #endif
        listen()
    }

    func stop() {
        #if DEBUG
        talkLog("stop() from state \(state)")
        #endif
        generation += 1
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        speakTask?.cancel()
        speakTask = nil
        stopPauseTimer()
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        sink.setRequest(nil)
        try? ObjC.attempt { [engine, player] in             // the tap goes even if the engine stopped by itself
            player.stop()
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning { engine.stop() }
        }
        state = .off
        level = 0
        heard = ""
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// (Re)start the engine if the hardware stopped it.
    private func ensureRunning() {
        guard !engine.isRunning else { return }
        do {
            var startError: Error?
            try ObjC.attempt { [engine] in
                engine.prepare()
                do { try engine.start() } catch { startError = error }
            }
            if let startError { throw startError }
        } catch {
            #if DEBUG
            talkLog("restart failed: \(error)")
            #endif
        }
        #if DEBUG
        talkLog("engine restarted: running=\(engine.isRunning)")
        #endif
    }

    func togglePause() {
        if state == .paused { listen() } else { stopSpeaking(); stopPauseTimer(); task?.cancel(); state = .paused; level = 0 }
    }

    // MARK: listening
    /// Start the reader's turn: fresh recording + recognizer.
    func listen() {
        #if DEBUG
        talkLog("listen(): running=\(engine.isRunning) state=\(state)")
        #endif
        ensureRunning()
        state = .listening
        #if DEBUG
        talkLog("listen(): now \(state)")
        #endif
        newTurn()
    }

    private func newTurn() {
        sink.resetPCM()
        heard = ""
        wordCount = 0
        armPauseTimer()
        task?.cancel()
        request?.endAudio()
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true
        if recognizer?.supportsOnDeviceRecognition == true { r.requiresOnDeviceRecognition = true }
        request = r
        sink.setRequest(r)
        let gen = generation
        task = recognizer?.recognitionTask(with: r) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            Task { @MainActor in self?.heard(text, gen: gen) }
        }
    }

    private func heard(_ text: String, gen: Int) {
        guard gen == generation else { return }
        heard = text
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        switch state {
        case .listening:
            if words.count != wordCount { wordCount = words.count; lastWordAt = Date() }
        case .speaking, .thinking:
            if words.count >= wordsAtSpeakStart + 2 {           // the reader started talking over the AI
                stopSpeaking()
                state = .listening
                wordCount = words.count; lastWordAt = Date()      // what they're saying now is their next turn
                armPauseTimer()
                onInterrupt?()
            }
        default: break
        }
    }

    private func armPauseTimer() {
        pauseTimer?.invalidate()
        pauseTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPause() }
        }
    }

    private func stopPauseTimer() { pauseTimer?.invalidate(); pauseTimer = nil }

    /// The reader has said something and then paused → their turn is over.
    private func checkPause() {
        guard state == .listening, wordCount > 0 else { return }
        let now = Date()
        let sinceWord = now.timeIntervalSince(lastWordAt)
        let quiet = now.timeIntervalSince(lastLoudAt) >= 0.8
        if (sinceWord >= Self.endPause && quiet) || sinceWord >= Self.endPauseNoisy { finishTurn() }
    }

    private func finishTurn() {
        stopPauseTimer()
        let pcm = sink.takePCM()
        state = .thinking
        heard = ""
        task?.cancel()
        wordsAtSpeakStart = 0
        newTurnRecognizerForInterrupt()
        onTurn?(Self.wav(pcm))
    }

    /// While the AI thinks / speaks, keep a recognizer running so the reader can interrupt.
    private func newTurnRecognizerForInterrupt() {
        sink.resetPCM()                                       // what they say while interrupting is their next turn
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true
        if recognizer?.supportsOnDeviceRecognition == true { r.requiresOnDeviceRecognition = true }
        request = r
        sink.setRequest(r)
        let gen = generation
        task = recognizer?.recognitionTask(with: r) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            Task { @MainActor in self?.heard(text, gen: gen) }
        }
    }


    /// An answer is on its way (however the question was asked): stop taking the turn, keep the interrupt ear open.
    func expectAnswer() {
        guard state == .listening else { return }
        stopPauseTimer()
        state = .thinking
        heard = ""
        task?.cancel()
        wordsAtSpeakStart = 0
        newTurnRecognizerForInterrupt()
    }

    // MARK: speaking
    /// Add a sentence of the answer (in order); speaking starts with the first one.
    func say(_ sentence: String) {
        let s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        #if DEBUG
        talkLog("say(\(s.prefix(40))) in state \(state)")
        #endif
        guard !s.isEmpty, state == .thinking || state == .speaking else { return }
        sentences.append(s)
        if speakTask == nil { runSpeaker() }
    }

    /// The answer has been fully written (no more sentences will come).
    func answerDone() {
        answerComplete = true
        if speakTask == nil && pendingBuffers == 0 && state != .listening && state != .paused && state != .off { listen() }
    }

    private func runSpeaker() {
        let gen = generation
        answerComplete = false
        speakTask = Task { [weak self] in
            while let self, gen == self.generation, !Task.isCancelled {
                guard !self.sentences.isEmpty else {
                    if self.answerComplete { break }
                    try? await Task.sleep(for: .milliseconds(60)); continue
                }
                let s = self.sentences.removeFirst()
                #if DEBUG
                talkLog("sentence → voice: \(s)")
                #endif
                await self.stream(s, gen: gen)
            }
            guard let self, gen == self.generation else { return }
            self.speakTask = nil
            if self.pendingBuffers == 0, self.state == .speaking || self.state == .thinking { self.listen() }
        }
    }

    private func stream(_ text: String, gen: Int) async {
        guard let token = try? await token?() else { return }
        var req = URLRequest(url: Config.apiURL.appending(path: "speech"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONEncoder().encode(["text": text])
        guard let (bytes, resp) = try? await URLSession.shared.bytes(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else {
            #if DEBUG
            talkLog("speech request failed")
            #endif
            return
        }
        var chunk = Data()
        chunk.reserveCapacity(8_820)
        do {
            for try await b in bytes {
                guard gen == generation else { return }
                chunk.append(b)
                if chunk.count >= 8_820 { schedule(chunk, gen: gen); chunk.removeAll(keepingCapacity: true) }   // 0.1 s
            }
        } catch { return }
        if !chunk.isEmpty { schedule(chunk, gen: gen) }
    }

    /// 16-bit PCM (44.1 kHz mono) → the player, in order.
    private func schedule(_ pcm: Data, gen: Int) {
        let frames = pcm.count / 2
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let dst = buf.floatChannelData![0]
            for i in 0..<frames { dst[i] = Float(src[i]) / 32768 }
        }
        if state == .thinking { state = .speaking; wordsAtSpeakStart = heard.split(separator: " ").count }
        pendingBuffers += 1
        #if DEBUG
        talkLog("audio +\(Double(frames) / 44_100)s queued \(pendingBuffers)")
        #endif
        ensureRunning()
        guard engine.isRunning else {                        // e.g. the Mac slept: don't start a player on a stopped engine
            pendingBuffers -= 1
            return
        }
        let scheduled = (try? ObjC.attempt { [player] in
            player.scheduleBuffer(buf) { [weak self] in
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    self.pendingBuffers -= 1
                    if self.pendingBuffers == 0, self.speakTask == nil, self.state == .speaking { self.listen() }
                }
            }
            if !player.isPlaying { player.play() }
        }) != nil
        if !scheduled { pendingBuffers -= 1 }
    }

    func stopSpeaking() {
        generation += 1
        speakTask?.cancel()
        speakTask = nil
        sentences = []
        pendingBuffers = 0
        try? ObjC.attempt { [player] in player.stop() }
    }

    // MARK: WAV
    static func wav(_ pcm: Data) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + pcm.count)); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }
}


/// Audio-thread side of Talk mode: mic level, feeding the pause/interrupt recognizer, and recording the reader's
/// turn as 16 kHz mono 16-bit PCM (what DeepSeek ASR takes). Thread-safe.
final class TapSink: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var outFormat: AVAudioFormat?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var pcm = Data()
    var onLevel: ((Float) -> Void)?

    func configure(from: AVAudioFormat, to: AVAudioFormat) {
        lock.withLock { converter = AVAudioConverter(from: from, to: to); outFormat = to }
    }
    func setRequest(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.withLock { request = r } }
    func resetPCM() { lock.withLock { pcm = Data() } }
    func takePCM() -> Data { lock.withLock { let d = pcm; pcm = Data(); return d } }

    func handle(_ buf: AVAudioPCMBuffer) {
        if let ch = buf.floatChannelData?[0], buf.frameLength > 0 {
            var sum: Float = 0
            for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
            let db = 10 * log10(max(sum / Float(buf.frameLength), 1e-10))
            onLevel?(max(0, min(1, (db + 50) / 50)))
        }
        let (r, conv, fmt) = lock.withLock { (request, converter, outFormat) }
        r?.append(buf)
        guard let conv, let fmt else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * fmt.sampleRate / buf.format.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap) else { return }
        var fed = false
        conv.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard out.frameLength > 0, let p = out.int16ChannelData?[0] else { return }
        let bytes = Data(bytes: p, count: Int(out.frameLength) * 2)
        lock.withLock { pcm.append(bytes) }
    }
}


#if DEBUG
/// Simulator-only trace for testing Talk mode (written next to the test screenshots).
func talkLog(_ s: String) {
    let line = "\(Date().timeIntervalSince1970) \(s)\n"
    if let h = FileHandle(forWritingAtPath: "/tmp/hb-talk-app.log") { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
    else { try? line.write(toFile: "/tmp/hb-talk-app.log", atomically: true, encoding: .utf8) }
}
#endif
