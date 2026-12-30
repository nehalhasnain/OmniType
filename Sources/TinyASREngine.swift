import AVFoundation
import Foundation

final class TinyASREngine {
    static let shared = TinyASREngine()

    private struct WordToken: Decodable {
        let text: String
        let start: Double?
        let end: Double?
        let join: Bool?
    }

    private struct StreamEvent: Decodable {
        let type: String
        let words: [WordToken]?
        let open: [WordToken]?
        let tail: [WordToken]?
    }

    private struct ActiveLiveSession {
        var handle: OpaquePointer
        var language: String
        var languageMode: String
        var languageConfirmed: Bool
        var lidChecksDone: Int
        var vocab: [String]
        var committedWords: [WordToken]
        var lastPartialText: String
        var capturedSamples: [Float]
        var onPartial: ((_ text: String, _ lang: String) -> Void)?
    }

    /// Low-CPU incremental `tinyasr_file` pipeline: decodes completed sentences on pauses while you speak
    /// without running expensive mid-sentence re-decodes, cutting release-to-paste latency dramatically.
    private struct ActiveFastPipeline {
        var fileHandle: OpaquePointer?
        var language: String?
        var languageMode: String
        var vocab: [String]
        var bufferedSamples: [Float]
        var decodedWords: [WordToken]
        var midLidTried: Bool
    }

    private let queue = DispatchQueue(label: "com.nehalhasnain.omnitype.tinyasr", qos: .userInitiated)
    private let maxCachedModels = 2
    private let idleUnloadInterval: TimeInterval = 600 // 10 min

    private var loadedModels: [String: OpaquePointer] = [:]
    private var modelLRUOrder: [String] = []
    private var lidHandle: OpaquePointer?
    private var idleUnloadWorkItem: DispatchWorkItem?

    private var liveSession: ActiveLiveSession?
    private var fastPipeline: ActiveFastPipeline?
    private var lastDetectedLanguage: String = "en"

    private lazy var optimalThreads: UInt32 = {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return UInt32(max(1, min(4, Int(count))))
        }
        size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return UInt32(max(1, min(4, Int(count))))
        }
        return UInt32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
    }()

    private init() {}

    deinit {
        unloadAllModelsSync()
    }

    // MARK: - Public Lifecycle

    func unloadAllModels() {
        queue.async { [weak self] in
            self?.unloadAllModelsSync()
        }
    }

    /// Pre-warms TinyLID and up to 2 installed models (e.g. EN + BN) quietly so first dictation has zero cold load.
    func prewarm(languageMode: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelIdleUnload()
            guard LocalModelManager.shared.hasReadyLocalModel else { return }
            _ = try? self.ensureLIDLoaded()

            let installed = LocalModelManager.shared.installedLanguages
            if languageMode == "auto" {
                for lang in installed.prefix(self.maxCachedModels) {
                    _ = try? self.ensureASRModelLoaded(forLanguage: lang)
                }
            } else {
                let targetLang = self.resolveInitialLanguage(for: languageMode)
                _ = try? self.ensureASRModelLoaded(forLanguage: targetLang)
            }
            self.scheduleIdleUnload()
        }
    }

    // MARK: - Fast Incremental Background Pipeline (Default Low-Latency Mode)

    func startFastPipeline(languageMode: String, vocab: [String]) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelIdleUnload()
            self.cleanupLiveSessionSync()
            self.cleanupFastPipelineSync()

            guard LocalModelManager.shared.hasReadyLocalModel else { return }

            let installed = LocalModelManager.shared.installedLanguages
            let isAuto = (languageMode == "auto" && installed.count > 1)

            if isAuto {
                _ = try? self.ensureLIDLoaded()
                self.fastPipeline = ActiveFastPipeline(
                    fileHandle: nil,
                    language: nil,
                    languageMode: languageMode,
                    vocab: vocab,
                    bufferedSamples: [],
                    decodedWords: [],
                    midLidTried: false
                )
            } else {
                let lang = self.resolveInitialLanguage(for: languageMode)
                let handle = try? self.createFileHandle(language: lang, vocab: vocab)
                self.fastPipeline = ActiveFastPipeline(
                    fileHandle: handle,
                    language: lang,
                    languageMode: languageMode,
                    vocab: vocab,
                    bufferedSamples: [],
                    decodedWords: [],
                    midLidTried: true
                )
            }
        }
    }

    func pushFastPipelineAudio(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self = self, var pipe = self.fastPipeline else { return }

            if let fh = pipe.fileHandle {
                samples.withUnsafeBufferPointer { buf in
                    if let ptr = buf.baseAddress {
                        tinyasr_file_push(fh, ptr, buf.count)
                    }
                }
                self.drainFilePieces(fh, into: &pipe.decodedWords)
                self.fastPipeline = pipe
                return
            }

            // Still waiting to lock language in Auto mode: buffer audio up to 30s.
            let maxBuf = 16000 * 30
            if pipe.bufferedSamples.count < maxBuf {
                let rem = maxBuf - pipe.bufferedSamples.count
                if samples.count <= rem {
                    pipe.bufferedSamples.append(contentsOf: samples)
                } else {
                    pipe.bufferedSamples.append(contentsOf: samples.prefix(rem))
                }
            }

            // Once ~3.0s of audio is buffered, run high-confidence background LID (~70 ms) so long multi-sentence
            // dictations start incremental sentence-by-sentence decoding while the user is still speaking.
            if !pipe.midLidTried && pipe.bufferedSamples.count >= 48_000 {
                pipe.midLidTried = true
                if let detected = self.detectLanguageSync(samples: pipe.bufferedSamples),
                   detected.prob >= 0.70,
                   let fh = try? self.createFileHandle(language: detected.lang, vocab: pipe.vocab) {
                    self.lastDetectedLanguage = detected.lang
                    pipe.language = detected.lang
                    pipe.fileHandle = fh
                    pipe.bufferedSamples.withUnsafeBufferPointer { buf in
                        if let ptr = buf.baseAddress {
                            tinyasr_file_push(fh, ptr, buf.count)
                        }
                    }
                    pipe.bufferedSamples.removeAll(keepingCapacity: false)
                    self.drainFilePieces(fh, into: &pipe.decodedWords)
                }
            }

            self.fastPipeline = pipe
        }
    }

    func finishFastPipeline(
        mode: DictationMode,
        activeApp: String?,
        vocab: [String],
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        let finishStart = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            defer { self.scheduleIdleUnload() }

            guard var pipe = self.fastPipeline else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "OmniType.TinyASR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Local ASR pipeline not active."])))
                }
                return
            }
            self.fastPipeline = nil

            let finalLang: String
            let rawText: String

            if let fh = pipe.fileHandle, let lang = pipe.language {
                tinyasr_file_finish(fh)
                self.drainFilePieces(fh, into: &pipe.decodedWords)
                tinyasr_file_free(fh)
                finalLang = lang
                self.lastDetectedLanguage = lang
                rawText = Self.formatWords(pipe.decodedWords)
            } else {
                guard !pipe.bufferedSamples.isEmpty else {
                    DispatchQueue.main.async {
                        completion(.success(TranscriptionResult(text: "", modelUsed: "local/tinyasr", latencySeconds: Date().timeIntervalSince(finishStart))))
                    }
                    return
                }

                let detected = (pipe.languageMode == "auto" && LocalModelManager.shared.installedLanguages.count > 1)
                    ? self.detectLanguageSync(samples: pipe.bufferedSamples)
                    : nil
                let lang = (detected != nil && detected!.prob >= 0.10)
                    ? detected!.lang
                    : self.resolveInitialLanguage(for: pipe.languageMode)
                self.lastDetectedLanguage = lang
                finalLang = lang

                do {
                    rawText = try self.transcribePCMSync(samples: pipe.bufferedSamples, language: lang, vocab: vocab)
                } catch {
                    DispatchQueue.main.async { completion(.failure(error)) }
                    return
                }
            }

            let polished = Self.localPostProcess(rawText, mode: mode, activeApp: activeApp, vocab: vocab)
            let latency = Date().timeIntervalSince(finishStart)
            DispatchQueue.main.async {
                completion(.success(TranscriptionResult(
                    text: polished,
                    modelUsed: "local/tinyasr-\(finalLang)",
                    latencySeconds: latency
                )))
            }
        }
    }

    func cancelFastPipeline() {
        queue.async { [weak self] in
            self?.cleanupFastPipelineSync()
            self?.scheduleIdleUnload()
        }
    }

    // MARK: - Live Streaming Session (Optional Live HUD Text Mode)

    func startLiveSession(
        languageMode: String,
        vocab: [String],
        onPartial: @escaping (_ text: String, _ lang: String) -> Void
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelIdleUnload()
            self.cleanupLiveSessionSync()
            self.cleanupFastPipelineSync()

            guard LocalModelManager.shared.hasReadyLocalModel else { return }

            let installed = LocalModelManager.shared.installedLanguages
            let initialLang = self.resolveInitialLanguage(for: languageMode)
            let isAuto = (languageMode == "auto" && installed.count > 1)

            if isAuto {
                _ = try? self.ensureLIDLoaded()
            }

            do {
                let handle = try self.createSessionHandle(language: initialLang, vocab: vocab)
                self.liveSession = ActiveLiveSession(
                    handle: handle,
                    language: initialLang,
                    languageMode: languageMode,
                    languageConfirmed: !isAuto,
                    lidChecksDone: 0,
                    vocab: vocab,
                    committedWords: [],
                    lastPartialText: "",
                    capturedSamples: [],
                    onPartial: onPartial
                )
            } catch {
                NSLog("OmniType TinyASR: failed to start live session: \(error.localizedDescription)")
            }
        }
    }

    func pushLiveAudio(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self = self, var sess = self.liveSession else { return }

            let maxBufferSamples = 16000 * 30
            if sess.capturedSamples.count < maxBufferSamples {
                let remaining = maxBufferSamples - sess.capturedSamples.count
                if samples.count <= remaining {
                    sess.capturedSamples.append(contentsOf: samples)
                } else {
                    sess.capturedSamples.append(contentsOf: samples.prefix(remaining))
                }
            }

            if !sess.languageConfirmed && sess.languageMode == "auto" {
                let checkThreshold = (sess.lidChecksDone == 0) ? 35_200 : 64_000
                if sess.capturedSamples.count >= checkThreshold && sess.lidChecksDone < 2 {
                    sess.lidChecksDone += 1
                    if let detected = self.detectLanguageSync(samples: sess.capturedSamples) {
                        if detected.lang == sess.language && detected.prob >= 0.85 && sess.capturedSamples.count >= 56_000 {
                            sess.languageConfirmed = true
                            self.lastDetectedLanguage = detected.lang
                        } else if detected.lang != sess.language && detected.prob >= 0.55 {
                            NSLog("OmniType TinyASR: auto-switching live session \(sess.language) -> \(detected.lang) (p=\(String(format: "%.2f", detected.prob)))")
                            if let newHandle = try? self.createSessionHandle(language: detected.lang, vocab: sess.vocab) {
                                tinyasr_session_free(sess.handle)
                                sess.handle = newHandle
                                sess.language = detected.lang
                                sess.languageConfirmed = (detected.prob >= 0.85 && sess.capturedSamples.count >= 56_000)
                                sess.committedWords.removeAll()
                                sess.lastPartialText = ""
                                self.lastDetectedLanguage = detected.lang

                                self.feedSessionSync(&sess, samples: sess.capturedSamples)
                                self.liveSession = sess
                                return
                            }
                        }
                    }
                }
            }

            self.feedSessionSync(&sess, samples: samples)
            self.liveSession = sess
        }
    }

    func finishLiveSession(
        mode: DictationMode,
        activeApp: String?,
        vocab: [String],
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        let finishStart = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            defer { self.scheduleIdleUnload() }

            guard var sess = self.liveSession else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "OmniType.TinyASR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Local ASR session not active. Check Offline Models in menu."])))
                }
                return
            }
            self.liveSession = nil

            let finalLang: String
            var rawText: String = ""

            if !sess.languageConfirmed && sess.languageMode == "auto" && sess.capturedSamples.count >= 4800 {
                let detected = self.detectLanguageSync(samples: sess.capturedSamples)
                if let detected = detected,
                   detected.lang != sess.language && detected.prob >= 0.10 {
                    NSLog("OmniType TinyASR: final LID switched \(sess.language) -> \(detected.lang) (p=\(String(format: "%.2f", detected.prob)))")
                    tinyasr_session_free(sess.handle)
                    self.lastDetectedLanguage = detected.lang
                    finalLang = detected.lang
                    do {
                        rawText = try self.transcribePCMSync(samples: sess.capturedSamples, language: detected.lang, vocab: vocab)
                    } catch {
                        DispatchQueue.main.async { completion(.failure(error)) }
                        return
                    }
                } else {
                    if let detected = detected, detected.prob >= 0.10 {
                        self.lastDetectedLanguage = detected.lang
                    }
                    finalLang = sess.language
                    if let cstr = tinyasr_session_finish(sess.handle) {
                        self.applySessionEventsJSON(String(cString: cstr), session: &sess)
                    }
                    tinyasr_session_free(sess.handle)
                    rawText = Self.formatWords(sess.committedWords)
                }
            } else {
                finalLang = sess.language
                self.lastDetectedLanguage = finalLang
                if let cstr = tinyasr_session_finish(sess.handle) {
                    self.applySessionEventsJSON(String(cString: cstr), session: &sess)
                }
                tinyasr_session_free(sess.handle)
                rawText = Self.formatWords(sess.committedWords)
            }

            let polished = Self.localPostProcess(rawText, mode: mode, activeApp: activeApp, vocab: vocab)
            let latency = Date().timeIntervalSince(finishStart)
            let result = TranscriptionResult(
                text: polished,
                modelUsed: "local/tinyasr-\(finalLang)",
                latencySeconds: latency
            )
            DispatchQueue.main.async {
                completion(.success(result))
            }
        }
    }

    func cancelLiveSession() {
        queue.async { [weak self] in
            self?.cleanupLiveSessionSync()
            self?.cleanupFastPipelineSync()
            self?.scheduleIdleUnload()
        }
    }

    // MARK: - Batch PCM / Audio File Transcription (CLI Test + Cloud Fallback)

    func transcribeAudioFile(
        url: URL,
        languageMode: String,
        mode: DictationMode,
        activeApp: String?,
        vocab: [String],
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        let start = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelIdleUnload()
            defer { self.scheduleIdleUnload() }

            do {
                guard LocalModelManager.shared.hasReadyLocalModel else {
                    throw NSError(domain: "OmniType.TinyASR", code: 2, userInfo: [NSLocalizedDescriptionKey: "No offline TinyASR models installed."])
                }

                let samples = try Self.decodeAudioFileTo16kMonoFloat(url: url)
                guard !samples.isEmpty else {
                    DispatchQueue.main.async {
                        completion(.success(TranscriptionResult(text: "", modelUsed: "local/tinyasr", latencySeconds: Date().timeIntervalSince(start))))
                    }
                    return
                }

                let lang: String
                if languageMode == "auto" && LocalModelManager.shared.installedLanguages.count > 1 {
                    if let detected = self.detectLanguageSync(samples: samples), detected.prob >= 0.10 {
                        lang = detected.lang
                        self.lastDetectedLanguage = lang
                    } else {
                        lang = self.resolveInitialLanguage(for: languageMode)
                    }
                } else {
                    lang = self.resolveInitialLanguage(for: languageMode)
                }

                let rawText = try self.transcribePCMSync(samples: samples, language: lang, vocab: vocab)
                let polished = Self.localPostProcess(rawText, mode: mode, activeApp: activeApp, vocab: vocab)
                let latency = Date().timeIntervalSince(start)
                DispatchQueue.main.async {
                    completion(.success(TranscriptionResult(text: polished, modelUsed: "local/tinyasr-\(lang)", latencySeconds: latency)))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func transcribePCMBuffer(
        samples: [Float],
        languageMode: String,
        mode: DictationMode,
        activeApp: String?,
        vocab: [String],
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        let start = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelIdleUnload()
            defer { self.scheduleIdleUnload() }

            do {
                guard LocalModelManager.shared.hasReadyLocalModel else {
                    throw NSError(domain: "OmniType.TinyASR", code: 2, userInfo: [NSLocalizedDescriptionKey: "No offline TinyASR models installed."])
                }

                let lang: String
                if languageMode == "auto" && LocalModelManager.shared.installedLanguages.count > 1 {
                    if let detected = self.detectLanguageSync(samples: samples), detected.prob >= 0.10 {
                        lang = detected.lang
                        self.lastDetectedLanguage = lang
                    } else {
                        lang = self.resolveInitialLanguage(for: languageMode)
                    }
                } else {
                    lang = self.resolveInitialLanguage(for: languageMode)
                }

                let rawText = try self.transcribePCMSync(samples: samples, language: lang, vocab: vocab)
                let polished = Self.localPostProcess(rawText, mode: mode, activeApp: activeApp, vocab: vocab)
                let latency = Date().timeIntervalSince(start)
                DispatchQueue.main.async {
                    completion(.success(TranscriptionResult(text: polished, modelUsed: "local/tinyasr-\(lang)", latencySeconds: latency)))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: - Internal C-API Helpers (Run strictly on `queue`)

    private func resolveInitialLanguage(for mode: String) -> String {
        let installed = LocalModelManager.shared.installedLanguages
        guard !installed.isEmpty else { return "en" }
        if mode != "auto", installed.contains(mode.lowercased()) {
            return mode.lowercased()
        }
        if installed.contains(lastDetectedLanguage) {
            return lastDetectedLanguage
        }
        return installed.contains("en") ? "en" : installed[0]
    }

    private func ensureLIDLoaded() throws -> OpaquePointer {
        if let existing = lidHandle {
            return existing
        }
        let mgr = LocalModelManager.shared
        let lidData = try Data(contentsOf: mgr.fileURL(for: LocalModelManager.lidFileName))
        let vadData = try Data(contentsOf: mgr.fileURL(for: LocalModelManager.vadFileName))

        let handle: OpaquePointer? = lidData.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return tinylid_load(ptr, lidData.count)
        }
        guard let lid = handle else {
            throw NSError(domain: "OmniType.TinyLID", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to load tinylid.bin"])
        }

        _ = vadData.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return Int32(-1) }
            return tinylid_set_vad(lid, ptr, vadData.count)
        }
        // Native Rust spin-wait pool outperforms GCD by ~35% on macOS x86_64/arm64.
        tinylid_set_threads(lid, optimalThreads)
        self.lidHandle = lid
        return lid
    }

    private func ensureASRModelLoaded(forLanguage code: String) throws -> OpaquePointer {
        let mgr = LocalModelManager.shared
        guard let pack = mgr.pack(forLanguage: code) else {
            throw NSError(domain: "OmniType.TinyASR", code: 404, userInfo: [NSLocalizedDescriptionKey: "No offline model installed for language '\(code)'."])
        }

        if let existing = loadedModels[pack.fileName] {
            touchModelLRU(pack.fileName)
            return existing
        }

        while loadedModels.count >= maxCachedModels, let oldest = modelLRUOrder.first {
            if let live = liveSession, mgr.pack(forLanguage: live.language)?.fileName == oldest {
                break
            }
            if let pipe = fastPipeline, let plang = pipe.language, mgr.pack(forLanguage: plang)?.fileName == oldest {
                break
            }
            modelLRUOrder.removeFirst()
            if let h = loadedModels.removeValue(forKey: oldest) {
                tinyasr_free(h)
            }
        }

        let asrPath = mgr.fileURL(for: pack.fileName).path
        let vadPath = mgr.fileURL(for: LocalModelManager.vadFileName).path
        var errBuf = [CChar](repeating: 0, count: 512)

        let handle = asrPath.withCString { asrPtr in
            vadPath.withCString { vadPtr in
                tinyasr_load_file(asrPtr, vadPtr, &errBuf, errBuf.count)
            }
        }

        guard let model = handle else {
            let reason = String(cString: errBuf)
            throw NSError(domain: "OmniType.TinyASR", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to load \(pack.fileName): \(reason)"])
        }

        if mgr.isParaInstalled {
            let paraPath = mgr.fileURL(for: LocalModelManager.paraFileName).path
            var paraErr = [CChar](repeating: 0, count: 256)
            let ok = paraPath.withCString { pPtr in
                tinyasr_set_para_file(model, pPtr, &paraErr, paraErr.count)
            }
            if ok == 0 {
                NSLog("OmniType TinyASR: tinypar load warning: \(String(cString: paraErr))")
            }
        }

        // Native Rust spin-wait thread pool on physical performance cores (~35% faster than GCD on Intel Macs).
        tinyasr_set_threads(model, optimalThreads)
        loadedModels[pack.fileName] = model
        touchModelLRU(pack.fileName)
        return model
    }

    private func touchModelLRU(_ fileName: String) {
        modelLRUOrder.removeAll { $0 == fileName }
        modelLRUOrder.append(fileName)
    }

    private func createSessionHandle(language: String, vocab: [String]) throws -> OpaquePointer {
        let model = try ensureASRModelLoaded(forLanguage: language)
        var errBuf = [CChar](repeating: 0, count: 512)
        #if arch(x86_64)
        let lowCPU: Int32 = 1
        #else
        let lowCPU: Int32 = 0
        #endif
        let session = language.withCString { langPtr in
            tinyasr_session_new(model, langPtr, omnitype_monotonic_seconds, 0, lowCPU, &errBuf, errBuf.count)
        }
        guard let handle = session else {
            let reason = String(cString: errBuf)
            throw NSError(domain: "OmniType.TinyASR", code: -3, userInfo: [NSLocalizedDescriptionKey: "Failed to start session (\(language)): \(reason)"])
        }

        if !vocab.isEmpty {
            let contextStr = vocab.joined(separator: ", ")
            contextStr.withCString { ctxPtr in
                tinyasr_session_set_context(handle, ctxPtr, nil, nil, 1.5)
            }
        }
        return handle
    }

    private func createFileHandle(language: String, vocab: [String]) throws -> OpaquePointer {
        let model = try ensureASRModelLoaded(forLanguage: language)
        var errBuf = [CChar](repeating: 0, count: 512)
        let fileHandle = language.withCString { langPtr in
            tinyasr_file_new(model, langPtr, 0, &errBuf, errBuf.count)
        }
        guard let f = fileHandle else {
            throw NSError(domain: "OmniType.TinyASR", code: -4, userInfo: [NSLocalizedDescriptionKey: "tinyasr_file_new failed (\(language)): \(String(cString: errBuf))"])
        }

        if !vocab.isEmpty {
            let ctx = vocab.joined(separator: ", ")
            ctx.withCString { ctxPtr in
                tinyasr_file_set_context(f, ctxPtr, nil, nil, 1.5)
            }
        }
        return f
    }

    /// Runs TinyLID on up to the first 5 seconds of active speech (~80 ms instead of ~300–600 ms on long clips).
    private func detectLanguageSync(samples: [Float]) -> (lang: String, prob: Float)? {
        guard !samples.isEmpty else { return nil }
        let candidates = LocalModelManager.shared.installedLanguages.joined(separator: ",")
        guard !candidates.isEmpty else { return nil }
        guard let lid = try? ensureLIDLoaded() else { return nil }

        // Skip leading silence (< -46 dBFS) so the 5-second LID window contains actual speech.
        let threshold: Float = 0.005
        var startIdx = 0
        let strideStep = 160 // 10 ms steps
        while startIdx + strideStep < samples.count {
            var peak: Float = 0
            for j in startIdx..<(startIdx + strideStep) {
                let v = abs(samples[j])
                if v > peak { peak = v }
            }
            if peak >= threshold {
                startIdx = max(0, startIdx - 1600) // keep 100 ms pre-roll
                break
            }
            startIdx += strideStep
        }
        if startIdx + strideStep >= samples.count {
            startIdx = 0
        }

        let maxLidSamples = 16000 * 5 // 5 seconds max
        let endIdx = min(samples.count, startIdx + maxLidSamples)
        let sliceLen = endIdx - startIdx

        var langOut = [CChar](repeating: 0, count: 32)
        var prob: Float = 0

        let rc = samples.withUnsafeBufferPointer { pcmBuf -> Int32 in
            guard let base = pcmBuf.baseAddress else { return -1 }
            return candidates.withCString { candPtr in
                tinylid_detect(lid, base.advanced(by: startIdx), sliceLen, candPtr, &langOut, langOut.count, &prob)
            }
        }

        guard rc == 1 else { return nil }
        let detected = String(cString: langOut).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !detected.isEmpty else { return nil }
        return (detected, prob)
    }

    private func feedSessionSync(_ sess: inout ActiveLiveSession, samples: [Float]) {
        guard !samples.isEmpty else { return }
        let jsonStr: String? = samples.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return nil }
            guard let cstr = tinyasr_session_push(sess.handle, ptr, samples.count) else { return nil }
            return String(cString: cstr)
        }
        if let jsonStr = jsonStr {
            applySessionEventsJSON(jsonStr, session: &sess)
        }
    }

    private func applySessionEventsJSON(_ json: String, session: inout ActiveLiveSession) {
        guard let data = json.data(using: .utf8),
              let events = try? JSONDecoder().decode([StreamEvent].self, from: data) else {
            return
        }

        var partialWords: [WordToken] = []
        var sawUpdate = false

        for ev in events {
            switch ev.type {
            case "commit":
                if let ws = ev.words, !ws.isEmpty {
                    session.committedWords.append(contentsOf: ws)
                    sawUpdate = true
                }
            case "replace":
                if let ws = ev.words {
                    session.committedWords = ws
                    sawUpdate = true
                }
            case "partial":
                partialWords = (ev.open ?? []) + (ev.tail ?? [])
                sawUpdate = true
            default:
                break
            }
        }

        if sawUpdate {
            let preview = Self.formatWords(session.committedWords + partialWords)
            if preview != session.lastPartialText {
                session.lastPartialText = preview
                let lang = session.language
                let cb = session.onPartial
                DispatchQueue.main.async {
                    cb?(preview, lang)
                }
            }
        }
    }

    private func transcribePCMSync(samples: [Float], language: String, vocab: [String]) throws -> String {
        let f = try createFileHandle(language: language, vocab: vocab)
        defer { tinyasr_file_free(f) }

        let chunkSize = 16000 * 10
        var offset = 0
        var allWords: [WordToken] = []

        while offset < samples.count {
            let end = min(samples.count, offset + chunkSize)
            samples[offset..<end].withUnsafeBufferPointer { buf in
                if let ptr = buf.baseAddress {
                    tinyasr_file_push(f, ptr, buf.count)
                }
            }
            drainFilePieces(f, into: &allWords)
            offset = end
        }

        tinyasr_file_finish(f)
        drainFilePieces(f, into: &allWords)

        return Self.formatWords(allWords)
    }

    private func drainFilePieces(_ f: OpaquePointer, into words: inout [WordToken]) {
        let decoder = JSONDecoder()
        while let cstr = tinyasr_file_next(f) {
            let json = String(cString: cstr)
            if let data = json.data(using: .utf8),
               let piece = try? decoder.decode([WordToken].self, from: data) {
                words.append(contentsOf: piece)
            }
        }
    }

    private func cleanupLiveSessionSync() {
        if let sess = liveSession {
            tinyasr_session_free(sess.handle)
            liveSession = nil
        }
    }

    private func cleanupFastPipelineSync() {
        if let pipe = fastPipeline {
            if let fh = pipe.fileHandle {
                tinyasr_file_free(fh)
            }
            fastPipeline = nil
        }
    }

    private func unloadAllModelsSync() {
        cancelIdleUnload()
        cleanupLiveSessionSync()
        cleanupFastPipelineSync()
        for (_, h) in loadedModels {
            tinyasr_free(h)
        }
        loadedModels.removeAll()
        modelLRUOrder.removeAll()
        if let lid = lidHandle {
            tinylid_free(lid)
            lidHandle = nil
        }
    }

    private func cancelIdleUnload() {
        idleUnloadWorkItem?.cancel()
        idleUnloadWorkItem = nil
    }

    private func scheduleIdleUnload() {
        cancelIdleUnload()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.liveSession == nil, self.fastPipeline == nil else { return }
            NSLog("OmniType TinyASR: unloading idle ASR models to free RAM")
            for (_, h) in self.loadedModels {
                tinyasr_free(h)
            }
            self.loadedModels.removeAll()
            self.modelLRUOrder.removeAll()
        }
        idleUnloadWorkItem = item
        queue.asyncAfter(deadline: .now() + idleUnloadInterval, execute: item)
    }

    // MARK: - Formatting & Deterministic Local Post-Processing

    private static func formatWords(_ words: [WordToken]) -> String {
        var out = ""
        for w in words {
            if w.text.isEmpty { continue }
            let isNewline = w.text.hasPrefix("\n")
            let joinNoSpace = (w.join == true) || isNewline
            if !out.isEmpty && !joinNoSpace && !out.hasSuffix(" ") && !out.hasSuffix("\n") {
                out.append(" ")
            }
            out.append(w.text)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func localPostProcess(_ raw: String, mode: DictationMode, activeApp: String?, vocab: [String]) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        if text.hasSuffix("...") && text.count > 4 {
            text = String(text.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if mode == .smartClean || mode == .terminalCode {
            if let fillerRe = try? NSRegularExpression(pattern: "(?i)(?:^|\\s)(?:um+|uh+|er+|ah+)(?:,)?(?=\\s|[.!?]|$)") {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = fillerRe.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            }
            if let dupRe = try? NSRegularExpression(pattern: "(?i)\\b([a-z]{2,})\\s+\\1\\b") {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = dupRe.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
            }
            for term in vocab where term.count >= 2 {
                let escaped = NSRegularExpression.escapedPattern(for: term)
                if let re = try? NSRegularExpression(pattern: "(?i)(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])") {
                    let range = NSRange(text.startIndex..<text.endIndex, in: text)
                    text = re.stringByReplacingMatches(in: text, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: term))
                }
            }
            if let multiSpace = try? NSRegularExpression(pattern: "[ \\t]{2,}") {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = multiSpace.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            }
            if let spaceBeforePunct = try? NSRegularExpression(pattern: " ([,.!?;:])") {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = spaceBeforePunct.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let first = text.first, first.isASCII && first.isLowercase {
                text = first.uppercased() + text.dropFirst()
            }
        }

        let lowerApp = (activeApp ?? "").lowercased()
        let isTerm = lowerApp.contains("terminal") || lowerApp.contains("iterm") || lowerApp.contains("wezterm") || lowerApp.contains("code")
        if mode == .terminalCode {
            text = text.replacingOccurrences(of: "\n", with: " ")
            while text.contains("  ") {
                text = text.replacingOccurrences(of: "  ", with: " ")
            }
        }
        if isTerm || mode == .terminalCode {
            while text.hasSuffix("\n") || text.hasSuffix("\r") {
                text.removeLast()
            }
        }

        return text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Audio File Decoding Helper

    static func decodeAudioFileTo16kMonoFloat(url: URL) throws -> [Float] {
        let inputFile = try AVAudioFile(forReading: url)
        let inputFormat = inputFile.processingFormat
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000.0, channels: 1, interleaved: false) else {
            throw NSError(domain: "OmniType.Audio", code: -10, userInfo: [NSLocalizedDescriptionKey: "Failed to create 16 kHz target audio format."])
        }

        if abs(inputFormat.sampleRate - 16000.0) < 0.5 && inputFormat.channelCount == 1 {
            let totalFrames = AVAudioFrameCount(inputFile.length)
            guard let buf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: totalFrames) else { return [] }
            try inputFile.read(into: buf)
            guard let ptr = buf.floatChannelData?[0] else { return [] }
            return Array(UnsafeBufferPointer(start: ptr, count: Int(buf.frameLength)))
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(domain: "OmniType.Audio", code: -11, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize audio converter."])
        }

        var output: [Float] = []
        let readChunk: AVAudioFrameCount = 8192
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: readChunk) else { return [] }

        var eof = false
        while !eof {
            let outCapacity = AVAudioFrameCount(ceil(Double(readChunk) * (16000.0 / inputFormat.sampleRate))) + 256
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { break }

            var convErr: NSError?
            let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if eof {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try inputFile.read(into: inBuf, frameCount: readChunk)
                    if inBuf.frameLength == 0 {
                        eof = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inBuf
                } catch {
                    eof = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            if let ptr = outBuf.floatChannelData?[0], outBuf.frameLength > 0 {
                output.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outBuf.frameLength)))
            }
            if status == .endOfStream || status == .error {
                break
            }
        }
        return output
    }
}
