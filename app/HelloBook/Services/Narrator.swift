import AVFoundation
import Foundation

/// Listen / Read aloud — ONLY the book's narrator (VoiceStudio clips, backend/scripts/narrate.py) with exact word
/// timings. No built-in device voice anywhere (user, 2026-11-29): a part that isn't narrated yet says so on screen.
/// `word` is the word being spoken, as a range in the book's text, so the reader can highlight and follow it.
@MainActor
final class Narrator: NSObject, ObservableObject {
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
            if let player, player.rate > 0 { player.rate = Float(speed) }
        }
    }
    var sign: ((String) async -> URL?)?

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var next: (() -> Paragraph?)?
    private var session = 0                               // bumps on stop: late callbacks are ignored
    private var urls: [String: URL] = [:]
    private var missesInARow = 0

    var hasNarration: Bool { !clips.isEmpty }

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
        tell("This part isn’t narrated yet.")
    }

    // MARK: Listen (paragraph after paragraph until stopped)
    func play(next: @escaping () -> Paragraph?) {
        stop()
        activateAudio()
        self.next = next
        isPlaying = true
        playedInSession = 0
        missesInARow = 0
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
        teardownPlayer()
        word = nil
    }

    private func advance() {
        guard isPlaying else { return }
        guard let p = next?() else { stop(); return }          // end of the book
        if sleep == .chapter, playedInSession > 0, isChapterStart?(p.n) == true {
            stop(); sleep = .off; return                       // sleep timer: this chapter is done
        }
        guard let clip = clips[p.n] else {
            // not narrated (title pages, or a book still being narrated): skip a few quietly, then say so and stop
            missesInARow += 1
            if missesInARow > 3 { stop(); tell("This part isn’t narrated yet."); return }
            advance()
            return
        }
        missesInARow = 0
        playedInSession += 1
        currentN = p.n
        if isChapterStart?(p.n) == true { currentChapterKey = p.n }
        let from = p.startAt > 0 ? clip.words.first { $0[2] >= p.startAt - p.prefix }?[0] : nil
        onParagraph?(p.n, Double(from ?? 0) / 1000)
        let s = session
        Task {
            let url = await url(for: clip.path)
            guard s == session, isPlaying else { return }
            if let url { playClip(url, clip: clip, p: p, from: from, to: nil, listen: true) }
            else { stop(); tell("Couldn’t load the narration. Check your connection.") }
        }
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
}
