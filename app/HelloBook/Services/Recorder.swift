import AVFoundation

/// Records 16-bit PCM WAV, 16 kHz mono (what DeepSeek ASR accepts), only while a finger is held down.
@MainActor
final class Recorder: NSObject, ObservableObject {
    @Published var level: Float = 0          // 0…1 for the "Listening…" wave
    private var recorder: AVAudioRecorder?
    private var meter: Timer?
    private var started = Date()
    let maxSeconds: TimeInterval = 115       // DeepSeek ASR limit is 120 s

    static func requestPermission() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #else
        return await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    func start() -> Bool {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setActive(true)
        #endif
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("question.wav")
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        guard let r = try? AVAudioRecorder(url: url, settings: settings) else { return false }
        r.isMeteringEnabled = true
        guard r.record(forDuration: maxSeconds) else { return false }
        recorder = r
        started = Date()
        meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let r = self.recorder else { return }
                r.updateMeters()
                self.level = max(0, min(1, (r.averagePower(forChannel: 0) + 50) / 50))
            }
        }
        return true
    }

    /// Stops and returns the audio, or nil if the hold was too short to contain speech.
    func stop() -> Data? {
        meter?.invalidate(); meter = nil
        guard let r = recorder else { return nil }
        let url = r.url
        r.stop(); recorder = nil; level = 0
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        guard Date().timeIntervalSince(started) > 0.4, let data = try? Data(contentsOf: url), data.count > 8_000 else { return nil }
        return data
    }
}
