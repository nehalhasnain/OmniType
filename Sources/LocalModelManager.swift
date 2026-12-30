import Foundation

struct LocalLanguagePack: Identifiable, Hashable {
    let id: String
    let displayName: String
    let fileName: String
    let downloadSizeMB: Double
    /// Languages routed to this pack in Auto-detect mode by default.
    let primaryLanguages: [String]
    /// All language codes contained inside the .tzf model.
    let allLanguages: [String]

    var remoteURL: URL {
        URL(string: "\(LocalModelManager.baseModelURL)/\(fileName).gz")!
    }
}

final class LocalModelManager {
    static let shared = LocalModelManager()

    static let baseModelURL = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

    static let vadFileName = "silero_vad.onnx"
    static let lidFileName = "tinylid.bin"
    static let paraFileName = "tinypar.tpar"

    static let coreFiles: [(fileName: String, label: String)] = [
        (vadFileName, "Silero VAD"),
        (lidFileName, "TinyLID Language Detector"),
        (paraFileName, "TinyPar Paragrapher")
    ]

    /// Extensible catalog of Telegram TinyASR INT4 models (Apache-2.0).
    /// English + Core are bundled inside OmniType.app; additional languages download on demand (~30–37 MB each).
    static let catalog: [LocalLanguagePack] = [
        LocalLanguagePack(
            id: "en",
            displayName: "English (EN)",
            fileName: "en-ru-uk.tzf",
            downloadSizeMB: 31.9,
            primaryLanguages: ["en"],
            allLanguages: ["en", "ru", "uk"]
        ),
        LocalLanguagePack(
            id: "bn",
            displayName: "Bangla / Bengali (BN + English CS)",
            fileName: "bn.tzf",
            downloadSizeMB: 34.2,
            primaryLanguages: ["bn"],
            allLanguages: ["bn"]
        ),
        LocalLanguagePack(
            id: "hi-ur-mr",
            displayName: "Hindi / Urdu / Marathi (HI, UR, MR)",
            fileName: "hi-mr-ur.tzf",
            downloadSizeMB: 30.4,
            primaryLanguages: ["hi", "ur", "mr"],
            allLanguages: ["hi", "mr", "ur"]
        ),
        LocalLanguagePack(
            id: "ar",
            displayName: "Arabic (AR)",
            fileName: "ar.tzf",
            downloadSizeMB: 29.8,
            primaryLanguages: ["ar"],
            allLanguages: ["ar"]
        ),
        LocalLanguagePack(
            id: "es-it-pt",
            displayName: "Spanish / Italian / Portuguese (ES, IT, PT)",
            fileName: "en-es-it-pt.tzf",
            downloadSizeMB: 30.7,
            primaryLanguages: ["es", "it", "pt"],
            allLanguages: ["es", "it", "pt"]
        ),
        LocalLanguagePack(
            id: "fr-de",
            displayName: "French / German (FR, DE)",
            fileName: "fr-de.tzf",
            downloadSizeMB: 30.8,
            primaryLanguages: ["fr", "de"],
            allLanguages: ["fr", "de"]
        ),
        LocalLanguagePack(
            id: "zh",
            displayName: "Chinese (ZH)",
            fileName: "zh.tzf",
            downloadSizeMB: 35.5,
            primaryLanguages: ["zh"],
            allLanguages: ["zh"]
        ),
        LocalLanguagePack(
            id: "ja",
            displayName: "Japanese (JA)",
            fileName: "ja.tzf",
            downloadSizeMB: 37.0,
            primaryLanguages: ["ja"],
            allLanguages: ["ja"]
        ),
        LocalLanguagePack(
            id: "ko",
            displayName: "Korean (KO)",
            fileName: "ko.tzf",
            downloadSizeMB: 36.0,
            primaryLanguages: ["ko"],
            allLanguages: ["ko"]
        ),
        LocalLanguagePack(
            id: "id-ms",
            displayName: "Indonesian / Malay (ID, MS)",
            fileName: "id-ms.tzf",
            downloadSizeMB: 29.9,
            primaryLanguages: ["id", "ms"],
            allLanguages: ["id", "ms"]
        ),
        LocalLanguagePack(
            id: "tr-az",
            displayName: "Turkish / Azerbaijani (TR, AZ)",
            fileName: "tr-az.tzf",
            downloadSizeMB: 29.9,
            primaryLanguages: ["tr", "az"],
            allLanguages: ["tr", "az"]
        ),
        LocalLanguagePack(
            id: "vi",
            displayName: "Vietnamese (VI)",
            fileName: "vi.tzf",
            downloadSizeMB: 35.1,
            primaryLanguages: ["vi"],
            allLanguages: ["vi"]
        )
    ]

    static let languageDisplayNames: [String: String] = [
        "en": "English",
        "bn": "Bangla",
        "hi": "Hindi",
        "ur": "Urdu",
        "mr": "Marathi",
        "ar": "Arabic",
        "es": "Spanish",
        "it": "Italian",
        "pt": "Portuguese",
        "fr": "French",
        "de": "German",
        "zh": "Chinese",
        "ja": "Japanese",
        "ko": "Korean",
        "id": "Indonesian",
        "ms": "Malay",
        "tr": "Turkish",
        "az": "Azerbaijani",
        "vi": "Vietnamese",
        "ru": "Russian",
        "uk": "Ukrainian"
    ]

    /// User-downloaded models directory (persists across app updates, never alters app code signature).
    let modelsDirectory: URL
    /// Optional built-in models directory shipped inside OmniType.app/Contents/Resources/models/.
    let bundledModelsDirectory: URL?

    private let downloadQueue = DispatchQueue(label: "com.nehalhasnain.omnitype.modeldownload", qos: .utility)
    private let session: URLSession
    private(set) var isDownloading = false

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        self.modelsDirectory = appSupport
            .appendingPathComponent("OmniType", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
        self.bundledModelsDirectory = Bundle.main.resourceURL?.appendingPathComponent("models", isDirectory: true)

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: cfg)
    }

    private func isValidFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 1024
    }

    func userFileURL(for fileName: String) -> URL {
        modelsDirectory.appendingPathComponent(fileName)
    }

    func bundledFileURL(for fileName: String) -> URL? {
        bundledModelsDirectory?.appendingPathComponent(fileName)
    }

    /// Resolves a model file, checking user-downloaded models first, then built-in app bundle models.
    func fileURL(for fileName: String) -> URL {
        let userURL = userFileURL(for: fileName)
        if isValidFile(at: userURL) {
            return userURL
        }
        if let bundled = bundledFileURL(for: fileName), isValidFile(at: bundled) {
            return bundled
        }
        return userURL
    }

    func isFilePresent(_ fileName: String) -> Bool {
        if isValidFile(at: userFileURL(for: fileName)) {
            return true
        }
        if let bundled = bundledFileURL(for: fileName), isValidFile(at: bundled) {
            return true
        }
        return false
    }

    func isFileBundled(_ fileName: String) -> Bool {
        guard let bundled = bundledFileURL(for: fileName) else { return false }
        return isValidFile(at: bundled)
    }

    func isPackBundled(_ pack: LocalLanguagePack) -> Bool {
        isFileBundled(pack.fileName)
    }

    var isCoreInstalled: Bool {
        isFilePresent(Self.vadFileName) && isFilePresent(Self.lidFileName)
    }

    var isParaInstalled: Bool {
        isFilePresent(Self.paraFileName)
    }

    func isPackInstalled(_ pack: LocalLanguagePack) -> Bool {
        isFilePresent(pack.fileName)
    }

    var installedPacks: [LocalLanguagePack] {
        Self.catalog.filter { isPackInstalled($0) }
    }

    /// Primary languages currently available offline (e.g. ["en"] out of the box, or ["en", "bn"] after adding Bangla).
    var installedLanguages: [String] {
        var result: [String] = []
        for pack in installedPacks {
            for lang in pack.primaryLanguages where !result.contains(lang) {
                result.append(lang)
            }
        }
        return result
    }

    var hasReadyLocalModel: Bool {
        isCoreInstalled && !installedPacks.isEmpty
    }

    func pack(forLanguage code: String) -> LocalLanguagePack? {
        let normalized = code.lowercased()
        if let primary = installedPacks.first(where: { $0.primaryLanguages.contains(normalized) }) {
            return primary
        }
        return installedPacks.first(where: { $0.allLanguages.contains(normalized) })
    }

    func displayName(forLanguage code: String) -> String {
        Self.languageDisplayNames[code.lowercased()] ?? code.uppercased()
    }

    /// Total storage used by active models (counting each model once without double-counting bundled + user duplicates).
    func installedDiskUsageMB() -> Double {
        var seen: Set<String> = []
        var total: Int64 = 0

        func addFile(_ fileName: String) {
            guard !seen.contains(fileName), isFilePresent(fileName) else { return }
            seen.insert(fileName)
            let url = fileURL(for: fileName)
            if let vals = try? url.resourceValues(forKeys: [.fileSizeKey]), let sz = vals.fileSize {
                total += Int64(sz)
            }
        }

        for core in Self.coreFiles {
            addFile(core.fileName)
        }
        for pack in installedPacks {
            addFile(pack.fileName)
        }
        return Double(total) / (1024.0 * 1024.0)
    }

    func deletePack(_ pack: LocalLanguagePack) throws {
        let url = userFileURL(for: pack.fileName)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func downloadStarterPacks(
        onProgress: @escaping (String) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let starter = Self.catalog.filter { $0.id == "en" || $0.id == "bn" }
        downloadPacks(starter, onProgress: onProgress, completion: completion)
    }

    func downloadPack(
        _ pack: LocalLanguagePack,
        onProgress: @escaping (String) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        downloadPacks([pack], onProgress: onProgress, completion: completion)
    }

    func downloadPacks(
        _ packs: [LocalLanguagePack],
        onProgress: @escaping (String) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard !isDownloading else {
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "OmniType.Models", code: 409, userInfo: [NSLocalizedDescriptionKey: "Another model download is already running."])))
            }
            return
        }
        isDownloading = true

        downloadQueue.async { [weak self] in
            guard let self = self else { return }
            defer {
                DispatchQueue.main.async { self.isDownloading = false }
            }

            do {
                try FileManager.default.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)

                var queue: [(fileName: String, label: String)] = []
                for core in Self.coreFiles where !self.isFilePresent(core.fileName) {
                    queue.append(core)
                }
                for pack in packs where !self.isPackInstalled(pack) {
                    queue.append((pack.fileName, pack.displayName))
                }

                for (idx, item) in queue.enumerated() {
                    let prefix = "(\(idx + 1)/\(queue.count))"
                    DispatchQueue.main.async { onProgress("Downloading \(item.label) \(prefix)...") }
                    try self.downloadAndUnpackSync(fileName: item.fileName)
                }

                DispatchQueue.main.async {
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private func downloadAndUnpackSync(fileName: String) throws {
        guard let url = URL(string: "\(Self.baseModelURL)/\(fileName).gz") else {
            throw NSError(domain: "OmniType.Models", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL for \(fileName)"])
        }

        let sem = DispatchSemaphore(value: 0)
        var downloadedTemp: URL?
        var downloadError: Error?
        var httpStatus = 0

        let task = session.downloadTask(with: url) { tempURL, response, error in
            httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error = error {
                downloadError = error
            } else if httpStatus != 200 {
                downloadError = NSError(domain: "OmniType.Models", code: httpStatus, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpStatus) downloading \(fileName).gz"])
            } else if let tempURL = tempURL {
                let stagedGz = self.modelsDirectory.appendingPathComponent("\(fileName).gz.part")
                try? FileManager.default.removeItem(at: stagedGz)
                do {
                    try FileManager.default.moveItem(at: tempURL, to: stagedGz)
                    downloadedTemp = stagedGz
                } catch {
                    downloadError = error
                }
            }
            sem.signal()
        }
        task.resume()
        sem.wait()

        if let err = downloadError {
            throw err
        }
        guard let gzURL = downloadedTemp else {
            throw NSError(domain: "OmniType.Models", code: -2, userInfo: [NSLocalizedDescriptionKey: "Download failed for \(fileName).gz"])
        }
        defer { try? FileManager.default.removeItem(at: gzURL) }

        let unpackedTmp = modelsDirectory.appendingPathComponent("\(fileName).tmp")
        let finalURL = userFileURL(for: fileName)
        try? FileManager.default.removeItem(at: unpackedTmp)

        let rc = gzURL.path.withCString { srcPtr in
            unpackedTmp.path.withCString { dstPtr in
                omnitype_gunzip_file(srcPtr, dstPtr)
            }
        }
        guard rc == 0 else {
            try? FileManager.default.removeItem(at: unpackedTmp)
            throw NSError(domain: "OmniType.Models", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "Failed to unpack \(fileName).gz (code \(rc))"])
        }

        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: unpackedTmp, to: finalURL)
    }
}
