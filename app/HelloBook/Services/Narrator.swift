import AVFoundation
import Foundation

/// Listen / Read aloud — the book's narrator (full-cast clips, backend/app/narration.py) with exact word timings.
/// A paragraph without narration is read by the device's own voice instead (user, 2026-12-01): Apple's voice writes it
/// to a temporary audio file with word timings, so it plays in the same queue (highlight, speed, sleep timer).
/// `word` is the word being spoken, as a range in the book's text, so the reader can highlight and follow it.
///
/// Listen plays through a queue: the next paragraph is always loaded while the current one plays (no loading gap),
/// and every clip is trimmed so the pause between paragraphs is `paragraphPause` seconds of *audio* — it speeds up
/// with the voice (≈0.45 s at 1×, ≈0.3 s at 1.5×).
@MainActor
final class Narrator: NSObject, ObservableObject {
    struct Paragraph {
        let n: Int
        let text: String
        let range: NSRange      // where the paragraph sits in the book text
        let prefix: Int         // characters the reader adds before the paragraph's own text ("•  " for lists)
        var startAt = 0         // start reading here (characters into `text`): the line on the reading dot
    }

    /// Silence between two paragraphs, in audio seconds (so it scales with the listening speed).
    static let paragraphPause = 0.45

    @Published private(set) var isPlaying = false        // Listen (continuous) is running
    @Published private(set) var word: NSRange?            // spoken word, in book-text coordinates
    private(set) var currentN: Int?                       // paragraph being read (Listen)
    /// Changes when Listen moves into a new chapter (for the lock-screen title).
    @Published private(set) var currentChapterKey = 0

    var clips: [Int: NarrationClip] = [:]
    /// Called when a paragraph starts: (paragraph, seconds into its clip) — for the lock-screen chapter progress.
    var onParagraph: ((Int, Double) -> Void)?
    /// Short message for the reader ("This part isn't narrated yet."), cleared after a few seconds.
    @Published var notice: String?

    // MARK: sleep timer
    enum Sleep: Equatable { case off, chapter, minutes(Int) }
    @Published var sleep: Sleep = .off {
        didSet { if case .minutes(let m) = sleep { sleepAt = Date().addingTimeInterval(Double(m) * 60) } else { sleepAt = nil } }
    }
    @Published private(set) var sleepAt: Date?
    /// Is paragraph n the first of a chapter? (for "end of chapter")
    var isChapterStart: ((Int) -> Bool)?
    private var playedInSession = 0
    private var sleepTimer: Timer?
    private var fading = false
    /// Listening speed (0.6×–1.6×). Changes the narrator immediately.
    @Published var speed: Double = UserDefaults.standard.object(forKey: "hb.listenSpeed") as? Double ?? 1.0 {
        didSet {
            UserDefaults.standard.set(speed, forKey: "hb.listenSpeed")
            if let queue {
                queue.defaultRate = Float(speed)
                if queue.rate > 0 { queue.rate = Float(speed) }
            }
        }
    }
    var sign: ((String) async -> URL?)?

    var hasNarration: Bool { !clips.isEmpty }

    private var session = 0                               // bumps on stop: late callbacks are ignored
    private var urls: [String: URL] = [:]

    private func tell(_ message: String) {
        notice = message
        Task { try? await Task.sleep(for: .seconds(3.5)); if notice == message { notice = nil } }
    }

    private func activateAudio() {
        #if os(iOS)
        // no .duckOthers / .mixWithOthers: only a "primary" audio app gets the lock-screen player
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    private func url(for path: String) async -> URL? {
        if path.hasPrefix("file://") { return URL(string: path) }          // the device voice's own file
        if let u = urls[path] { return u }
        let u = await sign?(path)
        if let u { urls[path] = u }
        return u
    }

    // MARK: - Read aloud (a selection, once) — its own small player
    private var once: AVPlayer?
    private var onceObserver: Any?

    /// `paragraph` = the paragraph the selection is in: plays that part of the narrator's clip.
    func say(_ text: String, range: NSRange, slow: Bool = false, paragraph: Paragraph? = nil) {
        stop()
        activateAudio()
        guard let p = paragraph else { tell("Select some text in the book to hear it."); return }
        let local = NSRange(location: range.location - p.range.location - p.prefix, length: range.length)
        let s = session
        Task {
            var found = clip(p.n)
            if found == nil { found = await synthesize(p) }
            guard s == session, let clip = found else { return }
            let inside = clip.words.filter { NSIntersectionRange(NSRange(location: $0[2], length: $0[3]), local).length > 0 }
            guard let first = inside.first, let last = inside.last else { return }
            guard let url = await url(for: clip.path), s == session else { return }
            let item = AVPlayerItem(url: url)
            item.audioTimePitchAlgorithm = .spectral
            item.forwardPlaybackEndTime = CMTime(value: CMTimeValue(last[1] + 80), timescale: 1000)
            let player = AVPlayer(playerItem: item)
            once = player
            let base = p.range.location + p.prefix
            onceObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                let ms = Int(t.seconds * 1000)
                MainActor.assumeIsolated {
                    guard let self, s == self.session else { return }
                    if ms >= last[1] + 60 { self.stopOnce(); return }
                    if let w = inside.last(where: { $0[0] <= ms }) {
                        let r = NSRange(location: base + w[2], length: w[3])
                        if self.word != r { self.word = r }
                    }
                }
            }
            await player.seek(to: CMTime(value: CMTimeValue(max(0, first[0] - 40)), timescale: 1000),
                              toleranceBefore: .zero, toleranceAfter: .zero)
            guard s == session else { return }
            player.play()
        }
    }

    private func stopOnce() {
        if let o = onceObserver { once?.removeTimeObserver(o) }
        onceObserver = nil
        once?.pause()
        once = nil
        word = nil
    }

    // MARK: - The device's voice, for paragraphs without narration
    private let synth = AVSpeechSynthesizer()
    private var localClips: [Int: NarrationClip] = [:]
    private var toldDeviceVoice = false

    private func clip(_ n: Int) -> NarrationClip? { clips[n] ?? localClips[n] }

    private static func speakable(_ text: String) -> Bool { text.contains { $0.isLetter || $0.isNumber } }

    /// The best English voice on the device (premium / enhanced if downloaded).
    private static let deviceVoice: AVSpeechSynthesisVoice? = {
        let en: [AVSpeechSynthesisVoice] = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        for q: AVSpeechSynthesisVoiceQuality in [.premium, .enhanced] {
            if let v = en.first(where: { $0.quality == q && $0.language == "en-US" }) { return v }
            if let v = en.first(where: { $0.quality == q }) { return v }
        }
        return AVSpeechSynthesisVoice(language: "en-US")
    }()

    /// Paragraph → a temporary audio file + word timings (word starts = how much audio was written when Apple's
    /// voice reported the word). Nil when there's nothing to say or the voice fails.
    private func synthesize(_ p: Paragraph) async -> NarrationClip? {
        if let c = localClips[p.n] { return c }
        guard Self.speakable(p.text) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hb-voice-\(p.n)-\(UUID().uuidString.prefix(8)).caf")
        let job = DeviceVoiceJob(url: url)
        synth.delegate = job
        let u = AVSpeechUtterance(string: p.text)
        u.voice = Self.deviceVoice
        let ok: Bool = await withCheckedContinuation { cont in
            job.done = { cont.resume(returning: $0) }
            synth.write(u, toBufferCallback: { job.add($0) }, toMarkerCallback: { _ in })
            Task { try? await Task.sleep(for: .seconds(60)); job.finish(false) }      // never hang Listen
        }
        synth.delegate = nil
        guard ok, let made = job.result() else { return nil }
        let clip = NarrationClip(n: p.n, path: url.absoluteString, duration: made.duration, words: made.words)
        localClips[p.n] = clip
        return clip
    }

    // MARK: - Listen
    private struct Queued {
        let n: Int
        let clip: NarrationClip
        let base: Int           // where the clip's text starts in the book text
        let starts: [Int]       // word start times (ms), for the highlight
        let startSec: Double    // where playback of this clip begins
    }

    private var queue: AVQueuePlayer?
    private var queued: [ObjectIdentifier: Queued] = [:]
    private var queueObserver: Any?
    private var endObservers: [NSObjectProtocol] = []
    private var next: (() -> Paragraph?)?
    private var buffer: [Paragraph] = []                  // look-ahead (to know the next clip's leading silence)
    private var misses = 0
    private var noMore = false                            // nothing left to queue (end, sleep timer, not narrated)
    private var notNarrated = false
    private var filling = false
    private var enqueuedCount = 0

    // MARK: background music — a separate player under the voice; OFF unless the reader turns it on (Aa)
    static let musicKey = "hb.music"
    static let musicVolumeKey = "hb.musicVolume"
    private var music: AVAudioPlayer?
    private var musicObserver: NSObjectProtocol?
    private var musicOn: Bool { UserDefaults.standard.bool(forKey: Self.musicKey) }
    private var musicLevel: Float { Float(UserDefaults.standard.object(forKey: Self.musicVolumeKey) as? Double ?? 0.7) }

    /// Start (or follow the switch / volume) — only while Listen is playing.
    private func syncMusic() {
        guard isPlaying, musicOn else { fadeMusicOut(); return }
        if music == nil, let url = Bundle.main.url(forResource: "piano-bed", withExtension: "m4a") {
            music = try? AVAudioPlayer(contentsOf: url)
            music?.numberOfLoops = -1                     // seamless 2-minute loop
            music?.volume = 0
        }
        guard let music else { return }
        if !music.isPlaying { music.play() }
        music.setVolume(musicLevel, fadeDuration: 1.5)
    }

    private func fadeMusicOut() {
        guard let m = music, m.isPlaying else { return }
        m.setVolume(0, fadeDuration: 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !(self.isPlaying && self.musicOn) else { return }
                m.pause()
            }
        }
    }

    func play(next: @escaping () -> Paragraph?) {
        stop()
        activateAudio()
        self.next = next
        isPlaying = true
        syncMusic()
        if musicObserver == nil {                         // the switch / volume can change while listening
            musicObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                                   object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncMusic() }
            }
        }
        playedInSession = 0
        if case .minutes(let m) = sleep { sleepAt = Date().addingTimeInterval(Double(m) * 60) }
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, let at = self.sleepAt, Date() >= at else { return }
                self.fadeOutAndStop()
            }
        }
        fill()
    }

    func stop() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        fading = false
        session += 1
        next = nil
        buffer = []
        isPlaying = false
        noMore = false
        notNarrated = false
        filling = false
        misses = 0
        enqueuedCount = 0
        if let o = queueObserver { queue?.removeTimeObserver(o) }
        queueObserver = nil
        endObservers.forEach { NotificationCenter.default.removeObserver($0) }
        endObservers = []
        queue?.pause()
        queue?.removeAllItems()
        queue = nil
        queued = [:]
        stopOnce()
        word = nil
        fadeMusicOut()
    }

    /// Next paragraph that has narration (skips a few unnarrated ones quietly — title pages etc.).
    private func pull() -> Paragraph? {
        while true {
            let p = buffer.isEmpty ? next?() : buffer.removeFirst()
            guard let p else { return nil }
            if clips[p.n] != nil || Self.speakable(p.text) { misses = 0; return p }
            misses += 1
            if misses > 3 { notNarrated = true; return nil }
        }
    }

    /// Leading silence (s) of the paragraph that will follow, without consuming it.
    private func nextLead() -> Double {
        if buffer.isEmpty, let p = next?() { buffer.append(p) }
        guard let p = buffer.first, let c = clip(p.n), let w = c.words.first else { return 0.25 }
        return Double(w[0]) / 1000
    }

    /// Keep the current paragraph + one more queued.
    private func fill() {
        guard isPlaying, !filling, !noMore else { return }
        let waiting = queue?.items().count ?? 0
        guard waiting < 2 else { return }
        guard let p = pull() else { noMore = true; endIfDone(); return }
        if sleep == .chapter, enqueuedCount > 0, isChapterStart?(p.n) == true {   // sleep timer: stop after this chapter
            noMore = true; endIfDone(); return
        }
        filling = true
        let s = session
        let first = enqueuedCount == 0
        enqueuedCount += 1
        Task {
            var c = clip(p.n)
            if c == nil {                                  // not narrated: the device's voice reads this paragraph
                c = await synthesize(p)
                if c != nil, !toldDeviceVoice { toldDeviceVoice = true; tell("No narration here yet — your device’s voice reads it.") }
            }
            guard s == session, isPlaying else { return }
            guard let c else { filling = false; enqueuedCount -= 1; fill(); return }    // nothing to say: next one
            let url = await url(for: c.path)
            guard s == session, isPlaying else { return }
            filling = false
            guard let url else { stop(); tell("Couldn’t load the narration. Check your connection."); return }
            enqueue(p, url: url, first: first)
            fill()
        }
    }

    private func enqueue(_ p: Paragraph, url: URL, first: Bool) {
        guard let clip = clip(p.n) else { return }
        let startMs = first && p.startAt > 0 ? (clip.words.first { $0[2] >= p.startAt - p.prefix }?[0] ?? 0) : 0
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .spectral          // faster/slower without a chipmunk voice
        // end shortly after the last word: (trail + the next clip's lead) = one natural pause, in audio time
        let lastEnd = Double(clip.words.last?[1] ?? Int(clip.duration * 1000)) / 1000
        let trail = max(0.06, Self.paragraphPause - nextLead())
        item.forwardPlaybackEndTime = CMTime(seconds: min(clip.duration, lastEnd + trail), preferredTimescale: 1000)
        let info = Queued(n: p.n, clip: clip, base: p.range.location + p.prefix, starts: clip.words.map { $0[0] },
                          startSec: Double(startMs) / 1000)
        queued[ObjectIdentifier(item)] = info
        let s = session
        endObservers.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item,
                                                                   queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.itemEnded(item, session: s) }
        })
        if let queue {
            queue.insert(item, after: nil)
        } else {
            let q = AVQueuePlayer(items: [item])
            q.defaultRate = Float(speed)
            queue = q
            queueObserver = q.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                MainActor.assumeIsolated { self?.tick(t, session: s) }
            }
            Task {
                if startMs > 0 {
                    await q.seek(to: CMTime(value: CMTimeValue(max(0, startMs - 40)), timescale: 1000),
                                 toleranceBefore: .zero, toleranceAfter: .zero)
                }
                guard s == session else { return }
                q.playImmediately(atRate: Float(speed))
                started(item)
            }
        }
    }

    /// A paragraph starts playing.
    private func started(_ item: AVPlayerItem) {
        guard let info = queued[ObjectIdentifier(item)] else { return }
        playedInSession += 1
        currentN = info.n
        if isChapterStart?(info.n) == true { currentChapterKey = info.n }
        onParagraph?(info.n, info.startSec)
    }

    private func itemEnded(_ item: AVPlayerItem, session s: Int) {
        guard s == session, let queue else { return }
        queued.removeValue(forKey: ObjectIdentifier(item))
        if let cur = queue.currentItem, cur !== item { started(cur) }
        else if let nextItem = queue.items().first(where: { $0 !== item }) { started(nextItem) }
        fill()
        endIfDone()
    }

    /// Nothing playing and nothing left: finish (and say why, if the rest isn't narrated).
    private func endIfDone() {
        guard noMore, !filling else { return }
        let remaining = queue?.items().filter { queued[ObjectIdentifier($0)] != nil } ?? []
        guard remaining.isEmpty else { return }
        let why = notNarrated
        stop()
        if sleep == .chapter { sleep = .off }
        if why { tell("This part isn’t narrated yet.") }
    }

    private func tick(_ t: CMTime, session s: Int) {
        guard s == session, let item = queue?.currentItem, let info = queued[ObjectIdentifier(item)] else { return }
        let ms = Int(item.currentTime().seconds * 1000)
        var lo = 0, hi = info.starts.count - 1, hit = -1
        while lo <= hi { let mid = (lo + hi) / 2; if info.starts[mid] <= ms { hit = mid; lo = mid + 1 } else { hi = mid - 1 } }
        if hit >= 0 {
            let w = info.clip.words[hit]
            let r = NSRange(location: info.base + w[2], length: w[3])
            if word != r { word = r }
        }
    }

    /// Sleep timer: lower the voice over ~4 s, then stop.
    private func fadeOutAndStop() {
        guard !fading else { return }
        fading = true
        let s = session
        guard let queue else { stop(); sleep = .off; return }
        var step = 0
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, s == self.session else { t.invalidate(); return }
                step += 1
                queue.volume = max(0, 1 - Float(step) / 40)
                if step >= 40 { t.invalidate(); self.stop(); self.sleep = .off }
            }
        }
    }
}


/// One paragraph being written by Apple's voice: audio → file, and each word's start (frames written when the voice
/// reports the word — the callbacks arrive in order with the audio).
private final class DeviceVoiceJob: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    let url: URL
    var done: ((Bool) -> Void)?
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var frames: AVAudioFramePosition = 0
    private var rate: Double = 22_050
    private var starts: [(AVAudioFramePosition, NSRange)] = []
    private var finished = false

    init(url: URL) { self.url = url }

    func add(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer else { return }
        if pcm.frameLength == 0 { finish(true); return }               // the end
        let ok: Bool = lock.withLock {
            guard !finished else { return true }
            do {
                if file == nil {
                    rate = pcm.format.sampleRate
                    file = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                           commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
                }
                try file?.write(from: pcm)
                frames += AVAudioFramePosition(pcm.frameLength)
                return true
            } catch { return false }
        }
        if !ok { finish(false) }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance: AVSpeechUtterance) {
        lock.withLock { starts.append((frames, r)) }
    }

    func finish(_ ok: Bool) {
        let call: ((Bool) -> Void)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            file = nil                                                   // closes the file
            return done
        }
        call?(ok && frames > 0)
    }

    /// (duration s, words [start_ms, end_ms, char_offset, char_len]) — a word ends where the next one starts.
    func result() -> (duration: Double, words: [[Int]])? {
        lock.withLock {
            guard frames > 0 else { return nil }
            let total = Int(Double(frames) / rate * 1000)
            let ms = starts.map { Int(Double($0.0) / rate * 1000) }
            let words = starts.indices.map { i in
                [ms[i], i + 1 < ms.count ? ms[i + 1] : total, starts[i].1.location, starts[i].1.length]
            }
            return (Double(total) / 1000, words)
        }
    }
}
