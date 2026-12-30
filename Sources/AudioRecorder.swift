import AVFoundation
import Foundation

struct RecordedAudio {
    let samples: [Float]
    let wavURL: URL?
    let duration: TimeInterval
    let hadSpeech: Bool
}

final class AudioRecorder: NSObject {
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var startTime: Date?

    private let bufferLock = NSLock()
    private var recordedSamples: [Float] = []
    private var peakAmplitude: Float = 0.0
    private var recordingFlag = false

    var onLevelUpdate: ((Float) -> Void)?
    var onPCMChunk: (([Float]) -> Void)?

    var isRecording: Bool {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return recordingFlag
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

        let eng = AVAudioEngine()
        let inputNode = eng.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "OmniType.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active microphone input format available."])
        }

        guard let targetFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000.0, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inputFormat, to: targetFmt) else {
            throw NSError(domain: "OmniType.Audio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not configure 16 kHz audio converter."])
        }

        bufferLock.lock()
        recordedSamples.removeAll(keepingCapacity: true)
        recordedSamples.reserveCapacity(16000 * 15)
        peakAmplitude = 0.0
        recordingFlag = true
        bufferLock.unlock()

        self.engine = eng
        self.targetFormat = targetFmt
        self.converter = conv
        self.startTime = Date()

        // ~100 ms tap buffer at hardware sample rate for smooth HUD levels & low-latency streaming.
        let tapFrames = AVAudioFrameCount(max(1024, Int(inputFormat.sampleRate * 0.1)))
        inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
            self?.handleInputBuffer(buffer, inputFormat: inputFormat, targetFormat: targetFmt, converter: conv)
        }

        eng.prepare()
        do {
            try eng.start()
        } catch {
            stopAndDiscard()
            throw error
        }
    }

    private func handleInputBuffer(
        _ buffer: AVAudioPCMBuffer,
        inputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter
    ) {
        guard buffer.frameLength > 0 else { return }

        let samples: [Float]
        if abs(inputFormat.sampleRate - 16000.0) < 0.5 && inputFormat.channelCount == 1 {
            guard let ptr = buffer.floatChannelData?[0] else { return }
            samples = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
        } else {
            let ratio = 16000.0 / inputFormat.sampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var didSupply = false
            var convErr: NSError?
            let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if didSupply {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didSupply = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, let ptr = outBuf.floatChannelData?[0], outBuf.frameLength > 0 else { return }
            samples = Array(UnsafeBufferPointer(start: ptr, count: Int(outBuf.frameLength)))
        }

        var sumSq: Float = 0.0
        var localPeak: Float = 0.0
        for s in samples {
            let a = abs(s)
            if a > localPeak { localPeak = a }
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(max(1, samples.count)))
        let db = 20.0 * log10(max(rms, 1e-6))
        let normalized = max(0.0, min(1.0, (db + 55.0) / 48.0))

        var stillRecording = false
        bufferLock.lock()
        stillRecording = recordingFlag
        if stillRecording {
            if localPeak > peakAmplitude {
                peakAmplitude = localPeak
            }
            // Cap raw PCM retention at 10 minutes (~38 MB Float32) to stay lean on 8 GB Macs.
            if recordedSamples.count < 16000 * 600 {
                recordedSamples.append(contentsOf: samples)
            }
        }
        bufferLock.unlock()

        guard stillRecording else { return }

        onPCMChunk?(samples)
        DispatchQueue.main.async { [weak self] in
            self?.onLevelUpdate?(normalized)
        }
    }

    func stopRecording(writeWAVFile: Bool) -> RecordedAudio? {
        bufferLock.lock()
        let wasRecording = recordingFlag
        recordingFlag = false
        bufferLock.unlock()

        guard wasRecording else { return nil }

        let duration = elapsedDuration
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        engine = nil
        converter = nil
        targetFormat = nil
        startTime = nil

        bufferLock.lock()
        let samples = recordedSamples
        let peak = peakAmplitude
        recordedSamples.removeAll(keepingCapacity: false)
        peakAmplitude = 0.0
        bufferLock.unlock()

        let peakDb = 20.0 * log10(max(peak, 1e-6))
        let hadSpeech = peakDb > -52.0 && samples.count >= 3200

        var wavURL: URL? = nil
        if writeWAVFile && hadSpeech {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("omnitype-\(UUID().uuidString).wav")
            if Self.writePCM16WAV(samples: samples, sampleRate: 16000, to: tempURL) {
                wavURL = tempURL
            }
        }

        return RecordedAudio(samples: samples, wavURL: wavURL, duration: duration, hadSpeech: hadSpeech)
    }

    func stopAndDiscard() {
        bufferLock.lock()
        recordingFlag = false
        recordedSamples.removeAll(keepingCapacity: false)
        peakAmplitude = 0.0
        bufferLock.unlock()

        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        engine = nil
        converter = nil
        targetFormat = nil
        startTime = nil
    }

    static func writePCM16WAV(samples: [Float], sampleRate: UInt32, to url: URL) -> Bool {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append("RIFF".data(using: .ascii)!)
        appendLE(chunkSize)
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append("data".data(using: .ascii)!)
        appendLE(dataSize)

        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let int16 = Int16(clamped * 32767.0)
            appendLE(int16)
        }

        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("OmniType: failed to write WAV file: \(error.localizedDescription)")
            return false
        }
    }
}
