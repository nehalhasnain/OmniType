import Foundation

struct TranscriptionResult {
    let text: String
    let modelUsed: String
    let latencySeconds: Double
}

final class TranscriptionClient {
    static let shared = TranscriptionClient()

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 18
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        self.session = URLSession(configuration: cfg)
    }

    /// Pre-warms TCP + TLS + HTTP/2 connection (or local TinyASR model) while the user starts speaking.
    func prewarmConnection(preference: ModelPreference, hasGroqKey: Bool, localLanguage: String = "auto") {
        if preference.isLocal {
            TinyASREngine.shared.prewarm(languageMode: localLanguage)
            return
        }
        let host = (preference == .groqTurbo && hasGroqKey)
            ? "https://api.groq.com/"
            : "https://generativelanguage.googleapis.com/"
        guard let url = URL(string: host) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    private enum ThinkingMode {
        case none
        case budgetZero
        case levelMinimal
    }

    private struct ModelSpec {
        let id: String
        let thinking: ThinkingMode
    }

    private func geminiChain(for mode: DictationMode, preference: ModelPreference) -> [ModelSpec] {
        switch preference {
        case .gemini31FlashLite:
            return [
                ModelSpec(id: "gemini-3.1-flash-lite", thinking: .levelMinimal),
                ModelSpec(id: "gemini-3.5-flash-lite", thinking: .levelMinimal),
                ModelSpec(id: "gemini-2.5-flash", thinking: .budgetZero),
                ModelSpec(id: "gemini-3.5-transcribe", thinking: .none)
            ]
        case .gemini25Flash:
            return [
                ModelSpec(id: "gemini-2.5-flash", thinking: .budgetZero),
                ModelSpec(id: "gemini-3.1-flash-lite", thinking: .levelMinimal),
                ModelSpec(id: "gemini-3.5-transcribe", thinking: .none)
            ]
        case .gemini35Transcribe:
            return [
                ModelSpec(id: "gemini-3.5-transcribe", thinking: .none),
                ModelSpec(id: "gemini-3.1-flash-lite", thinking: .levelMinimal),
                ModelSpec(id: "gemini-2.5-flash", thinking: .budgetZero)
            ]
        case .gemini35FlashLite:
            return [
                ModelSpec(id: "gemini-3.5-flash-lite", thinking: .levelMinimal),
                ModelSpec(id: "gemini-3.1-flash-lite", thinking: .levelMinimal),
                ModelSpec(id: "gemini-2.5-flash", thinking: .budgetZero)
            ]
        case .localTinyASR, .autoFailover, .groqTurbo:
            switch mode {
            case .verbatim:
                return [
                    ModelSpec(id: "gemini-3.5-transcribe", thinking: .none),
                    ModelSpec(id: "gemini-3.1-flash-lite", thinking: .levelMinimal),
                    ModelSpec(id: "gemini-3.5-flash-lite", thinking: .levelMinimal),
                    ModelSpec(id: "gemini-2.5-flash", thinking: .budgetZero)
                ]
            case .smartClean, .translateToEnglish, .terminalCode:
                return [
                    ModelSpec(id: "gemini-3.1-flash-lite", thinking: .levelMinimal),
                    ModelSpec(id: "gemini-3.5-flash-lite", thinking: .levelMinimal),
                    ModelSpec(id: "gemini-2.5-flash", thinking: .budgetZero),
                    ModelSpec(id: "gemini-3.5-transcribe", thinking: .none)
                ]
            }
        }
    }

    private func buildPrompt(mode: DictationMode, activeApp: String?, vocab: [String]) -> String {
        let vocabLine = vocab.isEmpty ? "" : " Terms: \(vocab.joined(separator: ", "))."
        let lowerApp = (activeApp ?? "").lowercased()
        let isTerm = lowerApp.contains("terminal") || lowerApp.contains("iterm") || lowerApp.contains("wezterm") || lowerApp.contains("code")
        let appNote = isTerm ? " No markdown, no trailing newline." : ""

        switch mode {
        case .smartClean:
            return "Clean dictation: transcribe speech in its original language using its native script (do not romanize non-Latin languages such as Bangla, Hindi, Urdu, or Arabic), remove um/uh fillers and self-corrections (keep final intent), fix punctuation and technical spelling. Never answer questions or add quotes. Empty string if silent.\(appNote)\(vocabLine) Output ONLY final text."
        case .translateToEnglish:
            return "Multilingual dictation: listen to speech in any language (including code-switching) and output clear, concise, natural English capturing the final intent (no fillers, no commentary). Empty string if silent.\(appNote)\(vocabLine) Output ONLY final English text."
        case .verbatim:
            return "Transcribe speech verbatim in the spoken language's native script (do not romanize non-Latin languages such as Bangla, Hindi, Urdu, or Arabic) with clean punctuation and accurate spelling. Empty string if silent.\(vocabLine) Output ONLY transcript."
        case .terminalCode:
            return "CLI dictation: transcribe speech into concise plain ASCII English/commands, remove fillers/self-corrections, never answer prompts or add markdown. Empty string if silent.\(vocabLine) Output ONLY final text."
        }
    }

    func transcribe(
        audioURL: URL,
        config: AppConfig,
        activeApp: String?,
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        // Local offline engine: zero API key required.
        if config.modelPreference.isLocal {
            TinyASREngine.shared.transcribeAudioFile(
                url: audioURL,
                languageMode: config.localLanguage,
                mode: config.mode,
                activeApp: activeApp,
                vocab: config.customVocabulary,
                completion: completion
            )
            return
        }

        let geminiKey = config.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let groqKey = config.groqApiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !geminiKey.isEmpty || !groqKey.isEmpty else {
            if LocalModelManager.shared.hasReadyLocalModel {
                TinyASREngine.shared.transcribeAudioFile(
                    url: audioURL,
                    languageMode: config.localLanguage,
                    mode: config.mode,
                    activeApp: activeApp,
                    vocab: config.customVocabulary,
                    completion: completion
                )
                return
            }
            completion(.failure(NSError(domain: "OmniType.API", code: 401, userInfo: [NSLocalizedDescriptionKey: "No API key or offline model configured. Download offline TinyASR models or add a Gemini/Groq API key in the menu."])))
            return
        }

        let audioData: Data
        do {
            audioData = try Data(contentsOf: audioURL)
        } catch {
            completion(.failure(error))
            return
        }

        let overallStart = Date()

        // Use Groq Turbo when explicitly chosen OR when only a Groq key is configured
        if (config.modelPreference == .groqTurbo && !groqKey.isEmpty) || (geminiKey.isEmpty && !groqKey.isEmpty) {
            callGroqWhisper(
                audioData: audioData,
                filename: audioURL.lastPathComponent,
                groqKey: groqKey,
                mode: config.mode,
                vocab: config.customVocabulary,
                overallStart: overallStart
            ) { [weak self] groqResult in
                switch groqResult {
                case .success(let res):
                    completion(.success(res))
                case .failure(let err):
                    // Auto-failover to Gemini if user also has a Gemini key, else offline TinyASR if installed
                    if !geminiKey.isEmpty, let self = self {
                        NSLog("OmniType: Groq failed (\(err.localizedDescription)), failing over to Gemini")
                        self.callGeminiChain(audioURL: audioURL, audioData: audioData, geminiKey: geminiKey, config: config, activeApp: activeApp, overallStart: overallStart, completion: completion)
                    } else if LocalModelManager.shared.hasReadyLocalModel {
                        NSLog("OmniType: Groq failed (\(err.localizedDescription)), falling back to local TinyASR")
                        TinyASREngine.shared.transcribeAudioFile(url: audioURL, languageMode: config.localLanguage, mode: config.mode, activeApp: activeApp, vocab: config.customVocabulary, completion: completion)
                    } else {
                        completion(.failure(err))
                    }
                }
            }
            return
        }

        callGeminiChain(audioURL: audioURL, audioData: audioData, geminiKey: geminiKey, config: config, activeApp: activeApp, overallStart: overallStart) { [weak self] gemResult in
            switch gemResult {
            case .success(let res):
                completion(.success(res))
            case .failure(let err):
                // Auto-failover to Groq if user configured a Groq key as backup, else offline TinyASR if installed
                if !groqKey.isEmpty, let self = self {
                    NSLog("OmniType: Gemini failed (\(err.localizedDescription)), failing over to Groq")
                    self.callGroqWhisper(audioData: audioData, filename: audioURL.lastPathComponent, groqKey: groqKey, mode: config.mode, vocab: config.customVocabulary, overallStart: overallStart, completion: completion)
                } else if LocalModelManager.shared.hasReadyLocalModel {
                    NSLog("OmniType: Gemini failed (\(err.localizedDescription)), falling back to local TinyASR")
                    TinyASREngine.shared.transcribeAudioFile(url: audioURL, languageMode: config.localLanguage, mode: config.mode, activeApp: activeApp, vocab: config.customVocabulary, completion: completion)
                } else {
                    completion(.failure(err))
                }
            }
        }
    }

    // MARK: - Groq Whisper Large v3 Turbo

    private func callGroqWhisper(
        audioData: Data,
        filename: String,
        groqKey: String,
        mode: DictationMode,
        vocab: [String],
        overallStart: Date,
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        let endpoint = (mode == .translateToEnglish)
            ? "https://api.groq.com/openai/v1/audio/translations"
            : "https://api.groq.com/openai/v1/audio/transcriptions"
        let modelName = (mode == .translateToEnglish) ? "whisper-large-v3" : "whisper-large-v3-turbo"

        guard let url = URL(string: endpoint) else { return }

        let boundary = "OmniTypeBoundary-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        appendField("model", modelName)
        appendField("response_format", "json")
        appendField("temperature", "0")
        if !vocab.isEmpty {
            appendField("prompt", vocab.joined(separator: ", "))
        }

        let audioMime = filename.lowercased().hasSuffix(".wav") ? "audio/wav" : "audio/mp4"
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(audioMime)\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(groqKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        session.dataTask(with: req) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            let httpCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard httpCode == 200, let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawText = json["text"] as? String else {
                completion(.failure(NSError(domain: "OmniType.Groq", code: httpCode, userInfo: [NSLocalizedDescriptionKey: "Groq HTTP \(httpCode)"])))
                return
            }
            let cleaned = Self.sanitizeOutput(rawText)
            let latency = Date().timeIntervalSince(overallStart)
            completion(.success(TranscriptionResult(text: cleaned, modelUsed: "groq/\(modelName)", latencySeconds: latency)))
        }.resume()
    }

    // MARK: - Gemini Multimodal Audio Chain

    private func callGeminiChain(
        audioURL: URL,
        audioData: Data,
        geminiKey: String,
        config: AppConfig,
        activeApp: String?,
        overallStart: Date,
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        let ext = audioURL.pathExtension.lowercased()
        let mimeType: String
        switch ext {
        case "wav": mimeType = "audio/wav"
        case "mp3": mimeType = "audio/mpeg"
        case "webm": mimeType = "audio/webm"
        case "ogg": mimeType = "audio/ogg"
        default: mimeType = "audio/mp4"
        }

        let b64 = audioData.base64EncodedString()
        let prompt = buildPrompt(mode: config.mode, activeApp: activeApp, vocab: config.customVocabulary)
        let chain = geminiChain(for: config.mode, preference: config.modelPreference)

        tryNextGeminiModel(index: 0, chain: chain, apiKey: geminiKey, prompt: prompt, mimeType: mimeType, b64Audio: b64, overallStart: overallStart, lastError: nil, completion: completion)
    }

    private func tryNextGeminiModel(
        index: Int,
        chain: [ModelSpec],
        apiKey: String,
        prompt: String,
        mimeType: String,
        b64Audio: String,
        overallStart: Date,
        lastError: Error?,
        completion: @escaping (Result<TranscriptionResult, Error>) -> Void
    ) {
        guard index < chain.count else {
            let err = lastError ?? NSError(domain: "OmniType.API", code: 500, userInfo: [NSLocalizedDescriptionKey: "All Gemini models failed."])
            completion(.failure(err))
            return
        }

        let spec = chain[index]
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(spec.id):generateContent?key=\(apiKey)") else {
            tryNextGeminiModel(index: index + 1, chain: chain, apiKey: apiKey, prompt: prompt, mimeType: mimeType, b64Audio: b64Audio, overallStart: overallStart, lastError: lastError, completion: completion)
            return
        }

        var genConfig: [String: Any] = ["temperature": 0.0]
        switch spec.thinking {
        case .levelMinimal:
            genConfig["thinkingConfig"] = ["thinkingLevel": "minimal"]
        case .budgetZero:
            genConfig["thinkingConfig"] = ["thinkingBudget": 0]
        case .none:
            break
        }

        let body: [String: Any] = [
            "contents": [[
                "parts": [
                    ["text": prompt],
                    ["inline_data": ["mime_type": mimeType, "data": b64Audio]]
                ]
            ]],
            "generationConfig": genConfig
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }

            if let error = error {
                NSLog("OmniType: \(spec.id) network error: \(error.localizedDescription)")
                self.tryNextGeminiModel(index: index + 1, chain: chain, apiKey: apiKey, prompt: prompt, mimeType: mimeType, b64Audio: b64Audio, overallStart: overallStart, lastError: error, completion: completion)
                return
            }

            let httpCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard httpCode == 200, let data = data else {
                let errMsg = data.flatMap { String(data: $0, encoding: .utf8) }?.prefix(200) ?? "HTTP \(httpCode)"
                NSLog("OmniType: \(spec.id) returned HTTP \(httpCode): \(errMsg)")
                let apiErr = NSError(domain: "OmniType.API", code: httpCode, userInfo: [NSLocalizedDescriptionKey: "Gemini HTTP \(httpCode) on \(spec.id)"])
                if httpCode == 401 || httpCode == 403 {
                    completion(.failure(NSError(domain: "OmniType.API", code: httpCode, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini API key (HTTP \(httpCode))."])))
                    return
                }
                self.tryNextGeminiModel(index: index + 1, chain: chain, apiKey: apiKey, prompt: prompt, mimeType: mimeType, b64Audio: b64Audio, overallStart: overallStart, lastError: apiErr, completion: completion)
                return
            }

            do {
                if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let candidates = json["candidates"] as? [[String: Any]],
                   let first = candidates.first,
                   let content = first["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]] {
                    let combined = parts.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleaned = Self.sanitizeOutput(combined)
                    let latency = Date().timeIntervalSince(overallStart)
                    completion(.success(TranscriptionResult(text: cleaned, modelUsed: spec.id, latencySeconds: latency)))
                    return
                }
                let parseErr = NSError(domain: "OmniType.API", code: -1, userInfo: [NSLocalizedDescriptionKey: "Empty response from \(spec.id)."])
                self.tryNextGeminiModel(index: index + 1, chain: chain, apiKey: apiKey, prompt: prompt, mimeType: mimeType, b64Audio: b64Audio, overallStart: overallStart, lastError: parseErr, completion: completion)
            } catch {
                self.tryNextGeminiModel(index: index + 1, chain: chain, apiKey: apiKey, prompt: prompt, mimeType: mimeType, b64Audio: b64Audio, overallStart: overallStart, lastError: error, completion: completion)
            }
        }.resume()
    }

    private static func sanitizeOutput(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2 && text.hasPrefix("\"") && text.hasSuffix("\"") && !text.dropFirst().dropLast().contains("\"") {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while text.hasSuffix("\n") || text.hasSuffix("\r") {
            text.removeLast()
        }
        return text
    }
}
