import Foundation

enum DictationMode: String, CaseIterable, Codable {
    case smartClean = "smart_clean"
    case translateToEnglish = "translate_to_english"
    case verbatim = "verbatim"
    case terminalCode = "terminal_code"

    var title: String {
        switch self {
        case .smartClean: return "Smart Clean (Polish & Remove Fillers)"
        case .translateToEnglish: return "Any Language -> Clean English"
        case .verbatim: return "Fast Verbatim (Direct Speech)"
        case .terminalCode: return "Terminal / Code Concise"
        }
    }

    var shortBadge: String {
        switch self {
        case .smartClean: return "Smart"
        case .translateToEnglish: return "->EN"
        case .verbatim: return "Exact"
        case .terminalCode: return "CLI"
        }
    }
}

enum TriggerKey: String, CaseIterable, Codable {
    case fnGlobe = "fn"
    case rightOption = "right_option"
    case rightCommand = "right_command"

    var title: String {
        switch self {
        case .fnGlobe: return "Fn / Globe Key (Hold or Double-Tap)"
        case .rightOption: return "Right Option (Alt)"
        case .rightCommand: return "Right Command"
        }
    }

    var shortName: String {
        switch self {
        case .fnGlobe: return "Fn"
        case .rightOption: return "Right Option"
        case .rightCommand: return "Right Cmd"
        }
    }
}

enum ModelPreference: String, CaseIterable, Codable {
    case autoFailover = "auto"
    case groqTurbo = "groq-whisper-turbo"
    case gemini31FlashLite = "gemini-3.1-flash-lite"
    case gemini25Flash = "gemini-2.5-flash"
    case gemini35Transcribe = "gemini-3.5-transcribe"
    case gemini35FlashLite = "gemini-3.5-flash-lite"

    var title: String {
        switch self {
        case .autoFailover: return "Auto (Fastest Gemini + Auto-Failover)"
        case .groqTurbo: return "Groq Whisper Large v3 Turbo (Sub-Second)"
        case .gemini31FlashLite: return "Gemini 3.1 Flash-Lite (Best Cleanup)"
        case .gemini25Flash: return "Gemini 2.5 Flash (Fast Multimodal)"
        case .gemini35Transcribe: return "Gemini 3.5 Transcribe (Fastest Raw STT)"
        case .gemini35FlashLite: return "Gemini 3.5 Flash-Lite (Backup)"
        }
    }
}

struct AppConfig: Codable {
    var geminiApiKey: String
    var groqApiKey: String
    var mode: DictationMode
    var triggerKey: TriggerKey
    var modelPreference: ModelPreference
    var restoreClipboard: Bool
    var playSounds: Bool
    var customVocabulary: [String]
    var dismissedFnConflictWarning: Bool
    var autoCheckUpdates: Bool
    var lastSeenAppVersion: String

    static let defaultVocabulary: [String] = [
        "OmniType",
        "GitHub",
        "macOS",
        "API",
        "JSON",
        "CLI"
    ]

    static func defaultConfig() -> AppConfig {
        AppConfig(
            geminiApiKey: "",
            groqApiKey: "",
            mode: .smartClean,
            triggerKey: .fnGlobe,
            modelPreference: .autoFailover,
            restoreClipboard: true,
            playSounds: true,
            customVocabulary: defaultVocabulary,
            dismissedFnConflictWarning: false,
            autoCheckUpdates: true,
            lastSeenAppVersion: ""
        )
    }

    init(
        geminiApiKey: String,
        groqApiKey: String,
        mode: DictationMode,
        triggerKey: TriggerKey,
        modelPreference: ModelPreference,
        restoreClipboard: Bool,
        playSounds: Bool,
        customVocabulary: [String],
        dismissedFnConflictWarning: Bool = false,
        autoCheckUpdates: Bool = true,
        lastSeenAppVersion: String = ""
    ) {
        self.geminiApiKey = geminiApiKey
        self.groqApiKey = groqApiKey
        self.mode = mode
        self.triggerKey = triggerKey
        self.modelPreference = modelPreference
        self.restoreClipboard = restoreClipboard
        self.playSounds = playSounds
        self.customVocabulary = customVocabulary
        self.dismissedFnConflictWarning = dismissedFnConflictWarning
        self.autoCheckUpdates = autoCheckUpdates
        self.lastSeenAppVersion = lastSeenAppVersion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = AppConfig.defaultConfig()
        self.geminiApiKey = try c.decodeIfPresent(String.self, forKey: .geminiApiKey) ?? def.geminiApiKey
        self.groqApiKey = try c.decodeIfPresent(String.self, forKey: .groqApiKey) ?? def.groqApiKey
        self.mode = try c.decodeIfPresent(DictationMode.self, forKey: .mode) ?? def.mode
        self.triggerKey = try c.decodeIfPresent(TriggerKey.self, forKey: .triggerKey) ?? def.triggerKey
        self.modelPreference = try c.decodeIfPresent(ModelPreference.self, forKey: .modelPreference) ?? def.modelPreference
        self.restoreClipboard = try c.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? def.restoreClipboard
        self.playSounds = try c.decodeIfPresent(Bool.self, forKey: .playSounds) ?? def.playSounds
        self.customVocabulary = try c.decodeIfPresent([String].self, forKey: .customVocabulary) ?? def.customVocabulary
        self.dismissedFnConflictWarning = try c.decodeIfPresent(Bool.self, forKey: .dismissedFnConflictWarning) ?? def.dismissedFnConflictWarning
        self.autoCheckUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? def.autoCheckUpdates
        self.lastSeenAppVersion = try c.decodeIfPresent(String.self, forKey: .lastSeenAppVersion) ?? def.lastSeenAppVersion
    }

    var hasAnyKey: Bool {
        !geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        !groqApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

final class ConfigStore {
    static let shared = ConfigStore()

    let configDir: URL
    let configURL: URL
    private let launchAgentURL: URL

    var config: AppConfig

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDir = home.appendingPathComponent(".config/omnitype", isDirectory: true)
        self.configURL = configDir.appendingPathComponent("config.json")
        self.launchAgentURL = home.appendingPathComponent("Library/LaunchAgents/com.nehalhasnain.omnitype.plist")
        self.config = AppConfig.defaultConfig()
        load()
    }

    func load() {
        guard FileManager.default.fileExists(atPath: configURL.path) else { return }
        do {
            let data = try Data(contentsOf: configURL)
            self.config = try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            NSLog("OmniType: failed to decode config: \(error.localizedDescription)")
        }
    }

    func save() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: configURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        } catch {
            NSLog("OmniType: failed to save config: \(error.localizedDescription)")
        }
    }

    var isLaunchAtLoginEnabled: Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            let appExecutable = Bundle.main.executablePath ?? "/Applications/OmniType.app/Contents/MacOS/OmniType"
            let plist: [String: Any] = [
                "Label": "com.nehalhasnain.omnitype",
                "ProgramArguments": [appExecutable],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive"
            ]
            do {
                try fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: launchAgentURL, options: .atomic)
            } catch {
                NSLog("OmniType: failed to enable launch at login: \(error.localizedDescription)")
            }
        } else {
            try? fm.removeItem(at: launchAgentURL)
        }
    }
}
