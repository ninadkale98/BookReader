import AVFoundation
import Foundation

/// Listen / Read aloud with Apple's best installed English voice (storyteller voices: later, docs/READER_V2.md).
/// Reports the word being spoken as a range in the book's text, so the reader can highlight and follow it.
@MainActor
final class Narrator: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isPlaying = false        // Listen (continuous) is running
    @Published private(set) var word: NSRange?            // spoken word, in book-text coordinates

    private let synth = AVSpeechSynthesizer()
    private var base: [ObjectIdentifier: Int] = [:]       // utterance → location of its text in the book
    private var next: (() -> (text: String, range: NSRange)?)?
    private var queued = 0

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

    private func activateAudio() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    private func utter(_ text: String, at location: Int, rate: Float = 0.92) {
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.voice
        u.rate = AVSpeechUtteranceDefaultSpeechRate * rate
        u.postUtteranceDelay = 0.15
        base[ObjectIdentifier(u)] = location
        queued += 1
        synth.speak(u)
    }

    /// Selected text, once (a word is read a little slower).
    func say(_ text: String, range: NSRange, slow: Bool = false) {
        stop()
        activateAudio()
        utter(text, at: range.location, rate: slow ? 0.75 : 0.92)
    }

    /// Listen: paragraph after paragraph until stopped. `next()` returns the following paragraph.
    func play(next: @escaping () -> (text: String, range: NSRange)?) {
        stop()
        activateAudio()
        self.next = next
        isPlaying = true
        feed()
        feed()                               // keep one paragraph queued so there is no gap
    }

    private func feed() {
        guard let p = next?() else { return }
        utter(p.text, at: p.range.location)
    }

    func stop() {
        next = nil
        isPlaying = false
        synth.stopSpeaking(at: .immediate)
        base.removeAll()
        queued = 0
        word = nil
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in
            guard let loc = self.base[id] else { return }
            self.word = NSRange(location: loc + r.location, length: r.length)
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in
            guard self.base.removeValue(forKey: id) != nil else { return }
            self.queued -= 1
            if self.isPlaying {
                self.feed()
                if self.queued <= 0 { self.stop() }        // end of the book
            } else if self.queued <= 0 {
                self.word = nil
            }
        }
    }
}
