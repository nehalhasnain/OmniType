import Cocoa
import Foundation

// Optional CLI self-test: OmniType --test-audio /path/to/file.m4a [mode]
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--test-audio"), idx + 1 < args.count {
    let audioPath = args[idx + 1]
    let modeArg = (idx + 2 < args.count) ? args[idx + 2] : "smart_clean"
    var cfg = ConfigStore.shared.config
    cfg.mode = DictationMode(rawValue: modeArg) ?? .smartClean
    let sem = DispatchSemaphore(value: 0)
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
        sem.signal()
    }
    sem.wait()
    exit(exitCode)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
