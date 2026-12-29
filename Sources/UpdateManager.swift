import Cocoa
import CryptoKit
import Foundation

struct UpdateReleaseInfo {
    let version: String
    let tag: String
    let dmgURL: URL
    let sha256: String?
    let releaseURL: URL
    let notes: String?
}

private struct UpdateManifest: Codable {
    let version: String
    let tag: String?
    let dmg_url: String
    let sha256: String?
    let release_url: String?
    let notes: String?
}

final class UpdateManager: NSObject {
    static let shared = UpdateManager()

    private static let repoOwner = "nehalhasnain"
    private static let repoName = "OmniType"
    private static let manifestURL = URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest/download/update.json")!
    private static let latestReleasePageURL = URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest")!

    private let session: URLSession
    private(set) var availableUpdate: UpdateReleaseInfo?
    private(set) var isChecking = false
    private(set) var isInstalling = false

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    private override init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 180
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
        super.init()
    }

    // MARK: - Semver Comparison

    static func normalizeVersion(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
    }

    static func isVersion(_ remote: String, newerThan local: String) -> Bool {
        let rParts = normalizeVersion(remote).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let lParts = normalizeVersion(local).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let count = max(rParts.count, lParts.count)
        guard count > 0 else { return false }
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let lv = i < lParts.count ? lParts[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    static func isAllowedGitHubURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            return false
        }
        if host == "github.com" {
            return url.path.lowercased().hasPrefix("/\(repoOwner.lowercased())/\(repoName.lowercased())/releases/")
        }
        return host == "objects.githubusercontent.com" || host == "release-assets.githubusercontent.com"
    }

    // MARK: - Check for Updates (Rate-Limit Free)

    enum CheckOutcome {
        case updateAvailable(UpdateReleaseInfo)
        case upToDate(current: String)
        case failed(String)
    }

    func checkForUpdates(completion: @escaping (CheckOutcome) -> Void) {
        guard !isChecking, !isInstalling else { return }
        isChecking = true

        // Primary: CDN-hosted update.json release asset (zero GitHub API rate limits, includes SHA-256)
        fetchManifest { [weak self] manifestResult in
            guard let self = self else { return }
            switch manifestResult {
            case .success(let info):
                self.finishCheck(info: info, completion: completion)
            case .failure:
                // Fallback: zero-rate-limit HEAD redirect on /releases/latest -> /releases/tag/vX.Y.Z
                self.fetchLatestViaRedirect { [weak self] redirectResult in
                    guard let self = self else { return }
                    switch redirectResult {
                    case .success(let info):
                        self.finishCheck(info: info, completion: completion)
                    case .failure(let err):
                        DispatchQueue.main.async {
                            self.isChecking = false
                            completion(.failed(err.localizedDescription))
                        }
                    }
                }
            }
        }
    }

    private func finishCheck(info: UpdateReleaseInfo, completion: @escaping (CheckOutcome) -> Void) {
        let current = currentVersion
        DispatchQueue.main.async {
            self.isChecking = false
            if Self.isVersion(info.version, newerThan: current) {
                self.availableUpdate = info
                completion(.updateAvailable(info))
            } else {
                self.availableUpdate = nil
                completion(.upToDate(current: current))
            }
        }
    }

    private func fetchManifest(completion: @escaping (Result<UpdateReleaseInfo, Error>) -> Void) {
        var req = URLRequest(url: Self.manifestURL)
        req.setValue("OmniType/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData

        session.dataTask(with: req) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let data = data else {
                completion(.failure(NSError(domain: "OmniType.Updater", code: status, userInfo: [NSLocalizedDescriptionKey: "Manifest HTTP \(status)"])))
                return
            }
            do {
                let m = try JSONDecoder().decode(UpdateManifest.self, from: data)
                let cleanVer = Self.normalizeVersion(m.version)
                let tag = m.tag ?? "v\(cleanVer)"
                guard let dmgURL = URL(string: m.dmg_url), Self.isAllowedGitHubURL(dmgURL) else {
                    throw NSError(domain: "OmniType.Updater", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid update download URL"])
                }
                let releaseURL = m.release_url.flatMap(URL.init(string:))
                    ?? URL(string: "https://github.com/\(Self.repoOwner)/\(Self.repoName)/releases/tag/\(tag)")!
                let info = UpdateReleaseInfo(
                    version: cleanVer,
                    tag: tag,
                    dmgURL: dmgURL,
                    sha256: m.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    releaseURL: releaseURL,
                    notes: m.notes
                )
                completion(.success(info))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    private func fetchLatestViaRedirect(completion: @escaping (Result<UpdateReleaseInfo, Error>) -> Void) {
        let probeDelegate = RedirectProbeDelegate()
        let probeCfg = URLSessionConfiguration.ephemeral
        probeCfg.timeoutIntervalForRequest = 12
        let probeSession = URLSession(configuration: probeCfg, delegate: probeDelegate, delegateQueue: nil)

        var req = URLRequest(url: Self.latestReleasePageURL)
        req.httpMethod = "HEAD"
        req.setValue("OmniType/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        probeSession.dataTask(with: req) { _, response, error in
            defer { probeSession.finishTasksAndInvalidate() }
            if let error = error {
                completion(.failure(error))
                return
            }
            let finalURL = probeDelegate.redirectedURL ?? response?.url
            guard let url = finalURL,
                  let range = url.path.range(of: "/releases/tag/") else {
                completion(.failure(NSError(domain: "OmniType.Updater", code: -3, userInfo: [NSLocalizedDescriptionKey: "Could not resolve latest release tag."])))
                return
            }
            let tag = String(url.path[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let cleanVer = Self.normalizeVersion(tag)
            guard !cleanVer.isEmpty,
                  let dmgURL = URL(string: "https://github.com/\(Self.repoOwner)/\(Self.repoName)/releases/download/\(tag)/OmniType-\(tag)-universal.dmg"),
                  let releaseURL = URL(string: "https://github.com/\(Self.repoOwner)/\(Self.repoName)/releases/tag/\(tag)") else {
                completion(.failure(NSError(domain: "OmniType.Updater", code: -4, userInfo: [NSLocalizedDescriptionKey: "Invalid tag format: \(tag)"])))
                return
            }
            let info = UpdateReleaseInfo(
                version: cleanVer,
                tag: tag,
                dmgURL: dmgURL,
                sha256: nil,
                releaseURL: releaseURL,
                notes: nil
            )
            completion(.success(info))
        }.resume()
    }

    // MARK: - Download, Verify & Atomic Install

    func downloadAndInstall(
        _ info: UpdateReleaseInfo,
        onStatus: @escaping (String) -> Void,
        onFailure: @escaping (String) -> Void
    ) {
        guard !isInstalling else { return }
        guard Self.isAllowedGitHubURL(info.dmgURL) else {
            onFailure("Blocked untrusted download URL.")
            return
        }

        isInstalling = true
        DispatchQueue.main.async { onStatus("Downloading v\(info.version)...") }

        var req = URLRequest(url: info.dmgURL)
        req.setValue("OmniType/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        session.downloadTask(with: req) { [weak self] tempFileURL, response, error in
            guard let self = self else { return }

            func fail(_ message: String) {
                NSLog("OmniType Updater error: \(message)")
                DispatchQueue.main.async {
                    self.isInstalling = false
                    onFailure(message)
                }
            }

            if let error = error {
                fail("Download failed: \(error.localizedDescription)")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let tempFileURL = tempFileURL else {
                fail("Download returned HTTP \(status).")
                return
            }

            let fm = FileManager.default
            let workDir = fm.temporaryDirectory.appendingPathComponent("omnitype-update-\(UUID().uuidString)", isDirectory: true)
            let dmgPath = workDir.appendingPathComponent("OmniType-\(info.tag)-universal.dmg")
            let mountDir = workDir.appendingPathComponent("mnt", isDirectory: true)
            let stageDir = workDir.appendingPathComponent("stage", isDirectory: true)

            do {
                try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
                try fm.moveItem(at: tempFileURL, to: dmgPath)
            } catch {
                try? fm.removeItem(at: workDir)
                fail("Could not stage download: \(error.localizedDescription)")
                return
            }

            // 1. Optional SHA-256 verification (always enforced when update.json supplies a digest)
            if let expectedHash = info.sha256, !expectedHash.isEmpty {
                DispatchQueue.main.async { onStatus("Verifying v\(info.version)...") }
                guard let actualHash = Self.sha256Hex(of: dmgPath) else {
                    try? fm.removeItem(at: workDir)
                    fail("Could not compute SHA-256 checksum.")
                    return
                }
                guard actualHash == expectedHash else {
                    try? fm.removeItem(at: workDir)
                    fail("Checksum mismatch — aborted update for safety.")
                    return
                }
            }

            // 2. Mount DMG silently, validate app bundle, and copy to staging dir
            DispatchQueue.main.async { onStatus("Installing v\(info.version)...") }
            let attachOK = Self.runCommand("/usr/bin/hdiutil", args: ["attach", dmgPath.path, "-nobrowse", "-readonly", "-mountpoint", mountDir.path])
            guard attachOK else {
                try? fm.removeItem(at: workDir)
                fail("Could not mount downloaded DMG.")
                return
            }

            defer {
                _ = Self.runCommand("/usr/bin/hdiutil", args: ["detach", mountDir.path, "-force"])
            }

            let sourceApp = mountDir.appendingPathComponent("OmniType.app")
            guard fm.fileExists(atPath: sourceApp.path) else {
                try? fm.removeItem(at: workDir)
                fail("OmniType.app not found inside DMG.")
                return
            }

            // Verify bundle ID + code signature before replacing the installed app
            let bundle = Bundle(url: sourceApp)
            guard bundle?.bundleIdentifier == "com.nehalhasnain.omnitype" else {
                try? fm.removeItem(at: workDir)
                fail("Bundle identifier mismatch in downloaded app.")
                return
            }
            guard Self.runCommand("/usr/bin/codesign", args: ["--verify", "--deep", "--strict", sourceApp.path]) else {
                try? fm.removeItem(at: workDir)
                fail("Code signature verification failed on downloaded app.")
                return
            }

            let stagedApp = stageDir.appendingPathComponent("OmniType.app")
            do {
                try fm.copyItem(at: sourceApp, to: stagedApp)
            } catch {
                try? fm.removeItem(at: workDir)
                fail("Failed to extract OmniType.app: \(error.localizedDescription)")
                return
            }
            // Clear any quarantine attributes so relaunch won't stall on Gatekeeper
            _ = Self.runCommand("/usr/bin/xattr", args: ["-cr", stagedApp.path])

            // 3. Determine writable install destination (current .app or /Applications/OmniType.app)
            let targetApp = Self.resolveTargetAppURL()
            let targetParent = targetApp.deletingLastPathComponent()
            guard fm.isWritableFile(atPath: targetParent.path) else {
                try? fm.removeItem(at: workDir)
                fail("No write permission for \(targetParent.path). Move OmniType to /Applications and retry.")
                return
            }

            // 4. Spawn detached swapper script so the running binary can exit cleanly before replacement
            let swapScript = workDir.appendingPathComponent("swap.sh")
            let currentPID = ProcessInfo.processInfo.processIdentifier
            let scriptBody = """
            #!/bin/sh
            trap '' HUP
            set -e
            PID="$1"
            SRC="$2"
            DST="$3"
            WORKDIR="$4"
            BACKUP="${DST}.backup-$$"

            # Wait up to 10s for running OmniType instance to exit cleanly
            i=0
            while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 50 ]; do
              sleep 0.2
              i=$((i + 1))
            done

            if [ -d "$DST" ]; then
              mv "$DST" "$BACKUP"
            fi

            if mv "$SRC" "$DST"; then
              rm -rf "$BACKUP"
            else
              if [ -d "$BACKUP" ]; then
                mv "$BACKUP" "$DST"
              fi
              rm -rf "$WORKDIR"
              exit 1
            fi

            /usr/bin/xattr -cr "$DST" 2>/dev/null || true
            /usr/bin/open "$DST"
            rm -rf "$WORKDIR"
            """

            do {
                try scriptBody.write(to: swapScript, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: swapScript.path)
            } catch {
                try? fm.removeItem(at: workDir)
                fail("Failed to prepare updater script: \(error.localizedDescription)")
                return
            }

            // Unmount before quitting so the DMG lock is released cleanly
            _ = Self.runCommand("/usr/bin/hdiutil", args: ["detach", mountDir.path, "-force"])

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [swapScript.path, "\(currentPID)", stagedApp.path, targetApp.path, workDir.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            do {
                try proc.run()
            } catch {
                try? fm.removeItem(at: workDir)
                fail("Failed to launch updater: \(error.localizedDescription)")
                return
            }

            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }.resume()
    }

    private static func resolveTargetAppURL() -> URL {
        let currentBundle = Bundle.main.bundleURL
        let path = currentBundle.path
        if path.hasSuffix(".app"), !path.hasPrefix("/Volumes/"), !path.contains("/AppTranslocation/") {
            return currentBundle
        }
        return URL(fileURLWithPath: "/Applications/OmniType.app")
    }

    private static func sha256Hex(of fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 65536)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private static func runCommand(_ executable: String, args: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }
}

private final class RedirectProbeDelegate: NSObject, URLSessionTaskDelegate {
    var redirectedURL: URL?

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url {
            redirectedURL = url
        }
        completionHandler(nil) // Stop after capturing the 302 Location target
    }
}
