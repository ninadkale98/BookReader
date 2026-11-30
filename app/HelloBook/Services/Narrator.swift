import AVFoundation
import Foundation

/// Listen / Read aloud. Paragraphs with a narration clip (VoiceStudio, backend/scripts/narrate.py) play the real
/// narrator with exact word timings; others fall back to Apple's best installed English voice.
/// `word` is the word being spoken, as a range in the book's text, so the reader can highlight and follow it.
@MainActor
final class Narrator: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    struct Paragraph {
        let n: Int
        let text: String
        let range: NSRange      // where the paragraph sits in the book text
        let prefix: Int         // characters the reader adds before the paragraph's own text ("•  " for lists)
        var startAt = 0         // start reading here (characters into `text`): the line on the reading dot
    }

    @Published private(set) var isPlaying = false        // Listen (continuous) is running
    @Published private(set) var word: NSRange?            // spoken word, in book-text coordinates
    private(set) var currentN: Int?                       // paragraph being read (Listen)
    /// Changes when Listen moves into a new chapter (for the lock-screen title).
    @Published private(set) var currentChapterKey = 0

    var clips: [Int: NarrationClip] = [:]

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
    /// Listening speed (0.6×–1.6×). Changes the narrator immediately; Apple's voice from its next sentence.
    @Published var speed: Double = UserDefaults.standard.object(forKey: "hb.listenSpeed") as? Double ?? 1.0 {
        didSet {
            UserDefaults.standard.set(speed, forKey: "hb.listenSpeed")
            if let player, player.rate > 0 { player.rate = Float(speed) }
        }
    }
    var sign: ((String) async -> URL?)?

    private let synth = AVSpeechSynthesizer()
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var next: (() -> Paragraph?)?
    private var session = 0                               // bumps on stop: late callbacks are ignored
    private var spoken: [ObjectIdentifier: (base: Int, session: Int, listen: Bool)] = [:]
    private var urls: [String: URL] = [:]

    override init() {
        super.init()
        synth.delegate = self
    }

    static let voice: AVSpeechSynthesisVoice? = {
        let en = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        func best(_ q: AVSpeechSynthesisVoiceQuality) -> AVSpeechSynthesisVoice? {
            en.first { $0.quality == q && $0.language == "en-GB" } ?? en.first { $0.quality == q && $0.language == "en-US" }
                ?? en.first { $0.quality == q }
        }
        return best(.premium) ?? best(.enhanced) ?? AVSpeechSynthesisVoice(language: "en-GB")
    }()

    var hasNarration: Bool { !clips.isEmpty }

    private func activateAudio() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    // MARK: Read aloud (a selection, once)
    /// `paragraph` = the paragraph the selection is in (if it is inside one): uses the narrator's clip when there is one.
    func say(_ text: String, range: NSRange, slow: Bool = false, paragraph: Paragraph? = nil) {
        stop()
        activateAudio()
        if let p = paragraph, let clip = clips[p.n] {
            let local = NSRange(location: range.location - p.range.location - p.prefix, length: range.length)
            let inside = clip.words.filter { NSIntersectionRange(NSRange(location: $0[2], length: $0[3]), local).length > 0 }
            if let first = inside.first, let last = inside.last {
                let s = session
                Task {
                    guard let url = await url(for: clip.path), s == session else { return }
                    playClip(url, clip: clip, p: p, from: first[0], to: last[1], listen: false)
                }
                return
            }
        }
        utter(text, at: range.location, rate: slow ? 0.75 : 0.92, listen: false)
    }

    // MARK: Listen (paragraph after paragraph until stopped)
    func play(next: @escaping () -> Paragraph?) {
        stop()
        activateAudio()
        self.next = next
        isPlaying = true
        playedInSession = 0
        if case .minutes(let m) = sleep { sleepAt = Date().addingTimeInterval(Double(m) * 60) }
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, let at = self.sleepAt, Date() >= at else { return }
                self.fadeOutAndStop()
            }
        }
        advance()
    }

    /// Sleep timer: lower the voice over ~4 s, then stop.
    private func fadeOutAndStop() {
        guard !fading else { return }
        fading = true
        let s = session
        if let player {
            var step = 0
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
                MainActor.assumeIsolated {
                    guard let self, s == self.session else { t.invalidate(); return }
                    step += 1
                    player.volume = max(0, 1 - Float(step) / 40)
                    if step >= 40 { t.invalidate(); self.stop(); self.sleep = .off }
                }
            }
        } else {
            synth.stopSpeaking(at: .word)
            stop()
            sleep = .off
        }
    }

    func stop() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        fading = false
        player?.volume = 1
        session += 1
        next = nil
        isPlaying = false
        synth.stopSpeaking(at: .immediate)
        spoken.removeAll()
        teardownPlayer()
        word = nil
    }

    private func advance() {
        guard isPlaying else { return }
        guard let p = next?() else { stop(); return }          // end of the book
        if sleep == .chapter, playedInSession > 0, isChapterStart?(p.n) == true {
            stop(); sleep = .off; return                       // sleep timer: this chapter is done
        }
        playedInSession += 1
        currentN = p.n
        if isChapterStart?(p.n) == true { currentChapterKey = p.n }
        let from = p.startAt > 0 ? clips[p.n]?.words.first { $0[2] >= p.startAt - p.prefix }?[0] : nil
        if let clip = clips[p.n] {
            let s = session
            Task {
                let url = await url(for: clip.path)
                guard s == session, isPlaying else { return }
                if let url { playClip(url, clip: clip, p: p, from: from, to: nil, listen: true) }
                else { utterFrom(p) }
            }
        } else {
            utterFrom(p)
        }
    }

    private func utterFrom(_ p: Paragraph) {
        let start = min(max(0, p.startAt), (p.text as NSString).length)
        utter((p.text as NSString).substring(from: start), at: p.range.location + start, listen: true)
    }

    private func url(for path: String) async -> URL? {
        if let u = urls[path] { return u }
        let u = await sign?(path)
        if let u { urls[path] = u }
        return u
    }

    // MARK: narrator clip
    private func playClip(_ url: URL, clip: NarrationClip, p: Paragraph, from: Int?, to: Int?, listen: Bool) {
        teardownPlayer()
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .spectral          // faster/slower without chipmunk voice
        let player = AVPlayer(playerItem: item)
        self.player = player
        let s = session
        let base = p.range.location + p.prefix
        let starts = clip.words.map { $0[0] }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            let ms = Int(t.seconds * 1000)
            MainActor.assumeIsolated {
                guard let self, s == self.session else { return }
                if let to, ms >= to + 60 { self.finishedClip(listen: listen, session: s); return }
                // last word that has started
                var lo = 0, hi = starts.count - 1, hit = -1
                while lo <= hi { let mid = (lo + hi) / 2; if starts[mid] <= ms { hit = mid; lo = mid + 1 } else { hi = mid - 1 } }
                if hit >= 0 {
                    let w = clip.words[hit]
                    let r = NSRange(location: base + w[2], length: w[3])
                    if self.word != r { self.word = r }
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishedClip(listen: listen, session: s) }
        }
        if let from { player.seek(to: CMTime(value: CMTimeValue(max(0, from - 40)), timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero) }
        player.playImmediately(atRate: Float(listen ? speed : 1))
    }

    private func finishedClip(listen: Bool, session s: Int) {
        guard s == session else { return }
        teardownPlayer()
        if listen { advance() } else { word = nil }
    }

    private func teardownPlayer() {
        if let o = timeObserver { player?.removeTimeObserver(o) }
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        timeObserver = nil
        endObserver = nil
        player?.pause()
        player = nil
    }

    // MARK: Apple voice (fallback)
    private func utter(_ text: String, at location: Int, rate: Float = 0.92, listen: Bool) {
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.voice
        u.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                     AVSpeechUtteranceDefaultSpeechRate * rate * Float(listen ? speed : 1))
        u.postUtteranceDelay = 0.15
        spoken[ObjectIdentifier(u)] = (location, session, listen)
        synth.speak(u)
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in
            guard let info = self.spoken[id], info.session == self.session else { return }
            self.word = NSRange(location: info.base + r.location, length: r.length)
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in
            guard let info = self.spoken.removeValue(forKey: id), info.session == self.session else { return }
            if info.listen { self.advance() } else { self.word = nil }
        }
    }
}
