import AVFoundation
import Foundation

final class AudioRecorder: NSObject {
    private var recorder: AVAudioRecorder?
    private var meterTimer: Timer?
    private var currentURL: URL?
    private var startTime: Date?
    private var peakLevel: Float = -160.0

    var onLevelUpdate: ((Float) -> Void)?

    var isRecording: Bool {
        recorder?.isRecording == true
    }

    var elapsedDuration: TimeInterval {
        guard let start = startTime else { return 0 }
        return Date().timeIntervalSince(start)
    }

    static func checkMicrophonePermission(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    func startRecording() throws {
        stopAndDiscard()

        let tempDir = FileManager.default.temporaryDirectory
        let filename = "omnitype-\(UUID().uuidString).m4a"
        let fileURL = tempDir.appendingPathComponent(filename)

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 24000,
            AVEncoderAudioQualityKey: AVAudioQuality.low.rawValue
        ]

        let rec = try AVAudioRecorder(url: fileURL, settings: settings)
        rec.isMeteringEnabled = true
        rec.prepareToRecord()

        guard rec.record() else {
            throw NSError(domain: "OmniType.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not start microphone recording."])
        }

        self.recorder = rec
        self.currentURL = fileURL
        self.startTime = Date()
        self.peakLevel = -160.0

        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self = self, let r = self.recorder, r.isRecording else { return }
            r.updateMeters()
            let avg = r.averagePower(forChannel: 0)
            let peak = r.peakPower(forChannel: 0)
            if peak > self.peakLevel {
                self.peakLevel = peak
            }
            let normalized = max(0.0, min(1.0, (avg + 55.0) / 50.0))
            self.onLevelUpdate?(normalized)
        }
    }

    func stopRecording() -> (url: URL, duration: TimeInterval, hadSpeech: Bool)? {
        meterTimer?.invalidate()
        meterTimer = nil

        guard let rec = recorder, let url = currentURL else {
            return nil
        }
        let duration = elapsedDuration
        let peak = peakLevel
        rec.stop()
        self.recorder = nil
        self.currentURL = nil
        self.startTime = nil

        let hadSpeech = peak > -52.0
        return (url, duration, hadSpeech)
    }

    func stopAndDiscard() {
        meterTimer?.invalidate()
        meterTimer = nil
        recorder?.stop()
        if let url = currentURL {
            try? FileManager.default.removeItem(at: url)
        }
        recorder = nil
        currentURL = nil
        startTime = nil
        peakLevel = -160.0
    }
}
