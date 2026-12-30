import Cocoa
import Foundation

// Optional CLI self-tests:
//   OmniType --test-local /path/to/file.wav [auto|en|bn] [verbatim|smart_clean|terminal_code]
//   OmniType --test-warm-batch /path/to/file1.wav [/path/to/file2.wav ...] (fast-finish Auto-LID mode)
//   OmniType --test-stream /path/to/file1.wav [/path/to/file2.wav ...]     (live HUD streaming mode)
//   OmniType --test-audio /path/to/file.m4a [mode]
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--test-fast-pipeline"), idx + 1 < args.count {
    let files = Array(args[(idx + 1)...])
    let cfg = ConfigStore.shared.config
    TinyASREngine.shared.prewarm(languageMode: "auto")
    let warmupEnd = Date().addingTimeInterval(1.2)
    while Date() < warmupEnd {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }

    for path in files {
        guard let samples = try? TinyASREngine.decodeAudioFileTo16kMonoFloat(url: URL(fileURLWithPath: path)) else {
            fputs("ERROR: failed to decode \(path)\n", stderr)
            exit(1)
        }
        var done = false
        var finalRes: TranscriptionResult?
        var finalErr: Error?

        TinyASREngine.shared.startFastPipeline(languageMode: "auto", vocab: cfg.customVocabulary)
        // Push in 100 ms chunks, allowing realistic incremental background decoding as audio arrives.
        let chunkSize = 1600
        var off = 0
        while off < samples.count {
            let end = min(samples.count, off + chunkSize)
            TinyASREngine.shared.pushFastPipelineAudio(Array(samples[off..<end]))
            off = end
        }
        // Let background pushes finish before simulating key-release timing.
        let drainEnd = Date().addingTimeInterval(0.3)
        while Date() < drainEnd {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        TinyASREngine.shared.finishFastPipeline(mode: .verbatim, activeApp: "Terminal", vocab: cfg.customVocabulary) { res in
            switch res {
            case .success(let r): finalRes = r
            case .failure(let e): finalErr = e
            }
            done = true
        }
        while !done {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        if let err = finalErr {
            fputs("ERROR: \(err.localizedDescription)\n", stderr)
            exit(1)
        }
        if let r = finalRes {
            let dur = Double(samples.count) / 16000.0
            print("FILE: \(URL(fileURLWithPath: path).lastPathComponent) (audio=\(String(format: "%.1fs", dur)))")
            print("MODEL: \(r.modelUsed)")
            print(String(format: "RELEASE_LATENCY: %.3fs", r.latencySeconds))
            print("OUTPUT: \(r.text)")
            print("---")
        }
    }
    TinyASREngine.shared.unloadAllModels()
    exit(0)
}

if let idx = args.firstIndex(of: "--test-warm-batch"), idx + 1 < args.count {
    let files = Array(args[(idx + 1)...])
    let cfg = ConfigStore.shared.config
    TinyASREngine.shared.prewarm(languageMode: "auto")
    let warmupEnd = Date().addingTimeInterval(0.6)
    while Date() < warmupEnd {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }

    for path in files {
        guard let samples = try? TinyASREngine.decodeAudioFileTo16kMonoFloat(url: URL(fileURLWithPath: path)) else {
            fputs("ERROR: failed to decode \(path)\n", stderr)
            exit(1)
        }
        var done = false
        var finalRes: TranscriptionResult?
        var finalErr: Error?

        TinyASREngine.shared.transcribePCMBuffer(
            samples: samples,
            languageMode: "auto",
            mode: .verbatim,
            activeApp: "Terminal",
            vocab: cfg.customVocabulary
        ) { res in
            switch res {
            case .success(let r): finalRes = r
            case .failure(let e): finalErr = e
            }
            done = true
        }
        while !done {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        if let err = finalErr {
            fputs("ERROR: \(err.localizedDescription)\n", stderr)
            exit(1)
        }
        if let r = finalRes {
            let dur = Double(samples.count) / 16000.0
            print("FILE: \(URL(fileURLWithPath: path).lastPathComponent) (audio=\(String(format: "%.1fs", dur)))")
            print("MODEL: \(r.modelUsed)")
            print(String(format: "WARM_LATENCY: %.3fs (%.1fx realtime)", r.latencySeconds, dur / max(r.latencySeconds, 0.001)))
            print("OUTPUT: \(r.text)")
            print("---")
        }
    }
    TinyASREngine.shared.unloadAllModels()
    exit(0)
}

if let idx = args.firstIndex(of: "--test-stream"), idx + 1 < args.count {
    let files = Array(args[(idx + 1)...])
    let cfg = ConfigStore.shared.config
    TinyASREngine.shared.prewarm(languageMode: "auto")
    // Allow prewarm to finish before timing simulated live dictation
    let warmupEnd = Date().addingTimeInterval(0.6)
    while Date() < warmupEnd {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }

    for path in files {
        guard let samples = try? TinyASREngine.decodeAudioFileTo16kMonoFloat(url: URL(fileURLWithPath: path)) else {
            fputs("ERROR: failed to decode \(path)\n", stderr)
            exit(1)
        }
        var partials = 0
        var lastPartialLang = ""
        var done = false
        var finalRes: TranscriptionResult?
        var finalErr: Error?

        TinyASREngine.shared.startLiveSession(languageMode: "auto", vocab: cfg.customVocabulary) { text, lang in
            if !text.isEmpty {
                partials += 1
                lastPartialLang = lang
            }
        }
        let chunkSize = 1600 // 100 ms chunks
        var off = 0
        while off < samples.count {
            let end = min(samples.count, off + chunkSize)
            TinyASREngine.shared.pushLiveAudio(Array(samples[off..<end]))
            off = end
        }
        TinyASREngine.shared.finishLiveSession(mode: .verbatim, activeApp: "Terminal", vocab: cfg.customVocabulary) { res in
            switch res {
            case .success(let r): finalRes = r
            case .failure(let e): finalErr = e
            }
            done = true
        }
        while !done {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        if let err = finalErr {
            fputs("ERROR: \(err.localizedDescription)\n", stderr)
            exit(1)
        }
        if let r = finalRes {
            print("FILE: \(URL(fileURLWithPath: path).lastPathComponent)")
            print("MODEL: \(r.modelUsed) (partials=\(partials), last_partial_lang=\(lastPartialLang))")
            print(String(format: "FINISH_LATENCY: %.3fs", r.latencySeconds))
            print("OUTPUT: \(r.text)")
            print("---")
        }
    }
    TinyASREngine.shared.unloadAllModels()
    exit(0)
}

if let idx = args.firstIndex(of: "--test-local"), idx + 1 < args.count {
    let audioPath = args[idx + 1]
    let langArg = (idx + 2 < args.count) ? args[idx + 2] : "auto"
    let modeArg = (idx + 3 < args.count) ? args[idx + 3] : "verbatim"
    let cfg = ConfigStore.shared.config
    let mode = DictationMode(rawValue: modeArg) ?? .verbatim

    var done = false
    var exitCode: Int32 = 0

    TinyASREngine.shared.transcribeAudioFile(
        url: URL(fileURLWithPath: audioPath),
        languageMode: langArg,
        mode: mode,
        activeApp: "Terminal",
        vocab: cfg.customVocabulary
    ) { result in
        switch result {
        case .success(let res):
            print("MODEL: \(res.modelUsed)")
            print(String(format: "LATENCY: %.3fs", res.latencySeconds))
            print("OUTPUT: \(res.text)")
        case .failure(let err):
            fputs("ERROR: \(err.localizedDescription)\n", stderr)
            exitCode = 1
        }
        done = true
    }

    while !done {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }
    TinyASREngine.shared.unloadAllModels()
    exit(exitCode)
}

if let idx = args.firstIndex(of: "--test-audio"), idx + 1 < args.count {
    let audioPath = args[idx + 1]
    let modeArg = (idx + 2 < args.count) ? args[idx + 2] : "smart_clean"
    var cfg = ConfigStore.shared.config
    cfg.mode = DictationMode(rawValue: modeArg) ?? .smartClean
    var done = false
    var exitCode: Int32 = 0

    TranscriptionClient.shared.transcribe(
        audioURL: URL(fileURLWithPath: audioPath),
        config: cfg,
        activeApp: "Terminal"
    ) { result in
        switch result {
        case .success(let res):
            print("MODEL: \(res.modelUsed)")
            print(String(format: "LATENCY: %.2fs", res.latencySeconds))
            print("OUTPUT: \(res.text)")
        case .failure(let err):
            fputs("ERROR: \(err.localizedDescription)\n", stderr)
            exitCode = 1
        }
        done = true
    }

    while !done {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }
    exit(exitCode)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
