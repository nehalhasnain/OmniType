import Cocoa
import AVFoundation

struct HistoryEntry {
    let text: String
    let model: String
    let latency: Double
    let date: Date
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let statusMenu = NSMenu()
    private let recorder = AudioRecorder()
    private let hotkeys = HotkeyManager()
    private let hud = FloatingHUD()

    private var recentHistory: [HistoryEntry] = []
    private var isProcessing = false
    private var activeRecordingIsLocal = false
    private var activeAppAtRecordStart: String?
    private var eventTapActive = false
    private var lastKnownAXTrusted = false
    private var permissionPollTimer: Timer?
    private var updateCheckTimer: Timer?
    private var promptedUpdateVersion: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.delegate = self
        statusItem.menu = statusMenu
        updateStatusIcon(state: .idle)

        setupRecorder()
        setupHotkeys()
        rebuildMenu()

        AudioRecorder.checkMicrophonePermission { [weak self] _ in
            self?.rebuildMenu()
        }

        lastKnownAXTrusted = AXIsProcessTrusted()
        eventTapActive = hotkeys.start()
        if !eventTapActive {
            startPermissionWatch()
        }
        rebuildMenu()

        let cfg = ConfigStore.shared.config
        if cfg.modelPreference.isLocal && LocalModelManager.shared.hasReadyLocalModel {
            TinyASREngine.shared.prewarm(languageMode: cfg.localLanguage)
        }

        // First-run onboarding: offer offline TinyASR (no API key) or optional Cloud API keys.
        if !cfg.isReadyToTranscribe {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.promptFirstRunSetup()
            }
        } else {
            handlePostUpdateCheck()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.checkFnKeyConflictIfNeeded()
            }
        }

        scheduleBackgroundUpdateChecks()
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionPollTimer?.invalidate()
        updateCheckTimer?.invalidate()
        hotkeys.stop()
        recorder.stopAndDiscard()
        TinyASREngine.shared.unloadAllModels()
    }

    private enum IconState {
        case idle
        case recording
        case transcribing
    }

    private func updateStatusIcon(state: IconState) {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        switch state {
        case .idle:
            symbolName = "waveform"
        case .recording:
            symbolName = "record.circle.fill"
        case .transcribing:
            symbolName = "ellipsis.circle.fill"
        }
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "OmniType") {
            image.isTemplate = (state == .idle)
            button.image = image
        } else {
            button.title = (state == .recording) ? "REC" : "OT"
        }
        let cfg = ConfigStore.shared.config
        let engineLabel = cfg.modelPreference.isLocal ? "Local \(localLanguageBadge(cfg.localLanguage))" : cfg.mode.shortBadge
        button.toolTip = "OmniType — \(engineLabel) (\(cfg.triggerKey.shortName))"
    }

    private func localLanguageBadge(_ lang: String) -> String {
        if lang == "auto" {
            let langs = LocalModelManager.shared.installedLanguages
            if langs.count > 1 {
                return "AUTO"
            }
            return (langs.first ?? "en").uppercased()
        }
        return lang.uppercased()
    }

    private func setupRecorder() {
        recorder.onLevelUpdate = { [weak self] level in
            self?.hud.updateAudioLevel(level)
        }
    }

    private func setupHotkeys() {
        hotkeys.triggerKey = ConfigStore.shared.config.triggerKey

        hotkeys.onStartRecording = { [weak self] kind in
            self?.beginRecording(kind: kind)
        }
        hotkeys.onStopRecording = { [weak self] in
            self?.finishRecordingAndTranscribe()
        }
        hotkeys.onCancelRecording = { [weak self] in
            self?.cancelRecording()
        }
    }

    private func startPermissionWatch() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self = self else { return }
            guard AXIsProcessTrusted(), self.hotkeys.hookStatus != .eventTap, !self.recorder.isRecording else {
                return
            }
            self.lastKnownAXTrusted = true
            self.eventTapActive = self.hotkeys.start()
            if self.eventTapActive {
                timer.invalidate()
                self.permissionPollTimer = nil
                self.hud.showSuccess(text: "Accessibility active! Ready")
            }
            self.rebuildMenu()
        }
    }

    private func beginRecording(kind: HotkeyManager.RecordingKind) {
        guard !isProcessing else { return }
        if recorder.isRecording {
            if kind == .handsFree {
                hud.showListeningMinimal()
            }
            return
        }

        let cfg = ConfigStore.shared.config
        let useLocal = cfg.modelPreference.isLocal || (!cfg.hasAnyKey && LocalModelManager.shared.hasReadyLocalModel)

        if useLocal {
            guard LocalModelManager.shared.hasReadyLocalModel else {
                hud.showWarning(text: "Download offline models in OmniType menu")
                hotkeys.notifyRecordingEndedExternally()
                return
            }
        } else if !cfg.hasAnyKey {
            hud.showWarning(text: "Download offline models or add API key")
            hotkeys.notifyRecordingEndedExternally()
            return
        }

        AudioRecorder.checkMicrophonePermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.hud.showWarning(text: "Enable Microphone permission")
                self.hotkeys.notifyRecordingEndedExternally()
                return
            }

            self.activeAppAtRecordStart = NSWorkspace.shared.frontmostApplication?.localizedName
            self.activeRecordingIsLocal = useLocal

            if useLocal {
                if cfg.livePreviewInHUD {
                    TinyASREngine.shared.startLiveSession(
                        languageMode: cfg.localLanguage,
                        vocab: cfg.customVocabulary
                    ) { [weak self] preview, lang in
                        guard let self = self, self.recorder.isRecording else { return }
                        self.hud.updateLiveTranscript(preview, language: lang)
                    }
                    self.recorder.onPCMChunk = { samples in
                        TinyASREngine.shared.pushLiveAudio(samples)
                    }
                } else {
                    TinyASREngine.shared.startFastPipeline(
                        languageMode: cfg.localLanguage,
                        vocab: cfg.customVocabulary
                    )
                    self.recorder.onPCMChunk = { samples in
                        TinyASREngine.shared.pushFastPipelineAudio(samples)
                    }
                }
            } else {
                self.recorder.onPCMChunk = nil
                TranscriptionClient.shared.prewarmConnection(
                    preference: cfg.modelPreference,
                    hasGroqKey: !cfg.groqApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    localLanguage: cfg.localLanguage
                )
            }

            do {
                try self.recorder.startRecording()
                self.updateStatusIcon(state: .recording)
                if cfg.playSounds {
                    NSSound(named: "Tink")?.play()
                }
                self.hud.showListeningMinimal()
            } catch {
                if useLocal {
                    TinyASREngine.shared.cancelLiveSession()
                }
                self.recorder.onPCMChunk = nil
                self.hud.showWarning(text: "Mic error")
                self.hotkeys.notifyRecordingEndedExternally()
            }
        }
    }

    private func cancelRecording() {
        recorder.onPCMChunk = nil
        recorder.stopAndDiscard()
        if activeRecordingIsLocal {
            TinyASREngine.shared.cancelLiveSession()
            activeRecordingIsLocal = false
        }
        hud.hideImmediately()
        updateStatusIcon(state: .idle)
    }

    private func finishRecordingAndTranscribe() {
        let wasLocal = activeRecordingIsLocal
        activeRecordingIsLocal = false
        recorder.onPCMChunk = nil

        guard let recorded = recorder.stopRecording(writeWAVFile: !wasLocal) else {
            if wasLocal { TinyASREngine.shared.cancelLiveSession() }
            hud.hideImmediately()
            updateStatusIcon(state: .idle)
            return
        }

        guard recorded.duration >= 0.25, recorded.hadSpeech else {
            if wasLocal { TinyASREngine.shared.cancelLiveSession() }
            if let url = recorded.wavURL {
                try? FileManager.default.removeItem(at: url)
            }
            hud.hideImmediately()
            updateStatusIcon(state: .idle)
            return
        }

        isProcessing = true
        updateStatusIcon(state: .transcribing)
        hud.showFinalizingMinimal()

        let cfg = ConfigStore.shared.config
        let targetApp = activeAppAtRecordStart

        let handleResult: (Result<TranscriptionResult, Error>) -> Void = { [weak self] apiResult in
            if let url = recorded.wavURL {
                try? FileManager.default.removeItem(at: url)
            }

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isProcessing = false
                self.updateStatusIcon(state: .idle)

                switch apiResult {
                case .success(let res):
                    if res.text.isEmpty {
                        self.hud.showWarning(text: "No speech detected")
                        return
                    }
                    self.recordHistory(HistoryEntry(text: res.text, model: res.modelUsed, latency: res.latencySeconds, date: Date()))

                    if AXIsProcessTrusted() {
                        PasteHelper.pasteText(res.text, restoreClipboard: cfg.restoreClipboard)
                        if cfg.playSounds {
                            NSSound(named: "Pop")?.play()
                        }
                        self.hud.showPastedMinimal()
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(res.text, forType: .string)
                        self.hud.showWarning(text: "Copied! Grant Accessibility to auto-paste")
                    }

                case .failure(let error):
                    NSLog("OmniType error: \(error.localizedDescription)")
                    self.hud.showWarning(text: wasLocal ? "Local ASR error — check menu" : "API error — check menu")
                }
            }
        }

        if wasLocal {
            if cfg.livePreviewInHUD {
                TinyASREngine.shared.finishLiveSession(
                    mode: cfg.mode,
                    activeApp: targetApp,
                    vocab: cfg.customVocabulary,
                    completion: handleResult
                )
            } else {
                TinyASREngine.shared.finishFastPipeline(
                    mode: cfg.mode,
                    activeApp: targetApp,
                    vocab: cfg.customVocabulary,
                    completion: handleResult
                )
            }
        } else if let wavURL = recorded.wavURL {
            TranscriptionClient.shared.transcribe(
                audioURL: wavURL,
                config: cfg,
                activeApp: targetApp,
                completion: handleResult
            )
        } else {
            handleResult(.failure(NSError(domain: "OmniType.Audio", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to save temporary WAV audio."])))
        }
    }

    private func recordHistory(_ entry: HistoryEntry) {
        recentHistory.insert(entry, at: 0)
        if recentHistory.count > 8 {
            recentHistory = Array(recentHistory.prefix(8))
        }
        rebuildMenu()
    }

    // MARK: - Menu Construction

    func menuWillOpen(_ menu: NSMenu) {
        if menu === statusMenu {
            if AXIsProcessTrusted(), hotkeys.hookStatus != .eventTap, !recorder.isRecording {
                lastKnownAXTrusted = true
                eventTapActive = hotkeys.start()
                if eventTapActive {
                    permissionPollTimer?.invalidate()
                    permissionPollTimer = nil
                }
            }
            populateMenu(menu)
        }
    }

    private func rebuildMenu() {
        populateMenu(statusMenu)
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let cfg = ConfigStore.shared.config
        let modelMgr = LocalModelManager.shared

        let header = NSMenuItem(title: "OmniType • Hold \(cfg.triggerKey.shortName) or Double-Tap \(cfg.triggerKey.shortName)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let engineSummary: String
        if cfg.modelPreference.isLocal {
            let langDesc = cfg.localLanguage == "auto"
                ? "Auto (\(modelMgr.installedLanguages.map { $0.uppercased() }.joined(separator: "+")))"
                : modelMgr.displayName(forLanguage: cfg.localLanguage)
            engineSummary = "Engine: Local Offline TinyASR • \(langDesc)"
        } else {
            engineSummary = "Engine: \(cfg.modelPreference.title)"
        }
        let engineInfo = NSMenuItem(title: engineSummary, action: nil, keyEquivalent: "")
        engineInfo.isEnabled = false
        menu.addItem(engineInfo)

        let hookInfo = NSMenuItem(title: "Keyboard Hook: \(hotkeys.hookStatus.rawValue)", action: nil, keyEquivalent: "")
        hookInfo.isEnabled = false
        menu.addItem(hookInfo)

        let manualTitle = recorder.isRecording ? "Stop Recording & Paste" : "Start Dictation Now (Manual)"
        let manualItem = NSMenuItem(title: manualTitle, action: #selector(toggleManualDictation), keyEquivalent: "")
        manualItem.target = self
        menu.addItem(manualItem)

        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let axOK = AXIsProcessTrusted()
        let localReady = modelMgr.hasReadyLocalModel
        let needsLocalModels = cfg.modelPreference.isLocal && !localReady
        let needsCloudKey = !cfg.modelPreference.isLocal && !cfg.hasAnyKey && !localReady
        let fnUsage = AppleFnUsage.current()
        let fnConflict = (cfg.triggerKey == .fnGlobe) && fnUsage.isConflicting
        let pendingUpdate = UpdateManager.shared.availableUpdate

        if !micOK || !axOK || needsLocalModels || needsCloudKey || fnConflict || pendingUpdate != nil {
            menu.addItem(NSMenuItem.separator())
            if let update = pendingUpdate {
                let item = NSMenuItem(title: "Update Available: v\(update.version) (Install & Relaunch...)", action: #selector(promptAvailableUpdate), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            if needsLocalModels {
                let title = modelMgr.isDownloading ? "Downloading Offline Models..." : "! Download Offline English + Bangla Models (~72 MB)"
                let item = NSMenuItem(title: title, action: #selector(downloadStarterModelsAction), keyEquivalent: "")
                item.target = self
                item.isEnabled = !modelMgr.isDownloading
                menu.addItem(item)
            }
            if needsCloudKey {
                let item = NSMenuItem(title: "! Set Cloud API Key (or Switch to Local Offline)...", action: #selector(openAPIKeyDialog), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            if !micOK {
                let item = NSMenuItem(title: "! Grant Microphone Access (Open Settings)", action: #selector(openMicSettings), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            if !axOK {
                let item = NSMenuItem(title: "! Grant Accessibility (Upgrading? Remove & Re-add App)", action: #selector(openAccessibilitySettings), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            if fnConflict {
                let item = NSMenuItem(title: "! Fn Key Clash: \(fnUsage.shortLabel) (Fix...)", action: #selector(openFnConflictPrompt), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
        }

        menu.addItem(NSMenuItem.separator())

        // Local Language Picker (Bangla / English / Auto / Any Installed Pack)
        let installedLangs = modelMgr.installedLanguages
        let currentLangLabel: String
        if cfg.localLanguage == "auto" {
            let suffix = installedLangs.isEmpty ? "No Models" : installedLangs.map { $0.uppercased() }.joined(separator: " + ")
            currentLangLabel = "Auto (\(suffix))"
        } else {
            currentLangLabel = modelMgr.displayName(forLanguage: cfg.localLanguage)
        }
        let localLangItem = NSMenuItem(title: "Local Language: \(currentLangLabel)", action: nil, keyEquivalent: "")
        let localLangMenu = NSMenu()
        let autoTitle = installedLangs.count > 1
            ? "Auto-Detect (\(installedLangs.map { modelMgr.displayName(forLanguage: $0) }.joined(separator: " / ")))"
            : "Auto-Detect (Default Installed)"
        let autoLangItem = NSMenuItem(title: autoTitle, action: #selector(selectLocalLanguage(_:)), keyEquivalent: "")
        autoLangItem.target = self
        autoLangItem.representedObject = "auto"
        autoLangItem.state = (cfg.localLanguage == "auto") ? .on : .off
        localLangMenu.addItem(autoLangItem)

        if !installedLangs.isEmpty {
            localLangMenu.addItem(NSMenuItem.separator())
            for code in installedLangs {
                let item = NSMenuItem(
                    title: "\(modelMgr.displayName(forLanguage: code)) (\(code.uppercased()))",
                    action: #selector(selectLocalLanguage(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = code
                item.state = (cfg.localLanguage.lowercased() == code.lowercased()) ? .on : .off
                localLangMenu.addItem(item)
            }
        }
        localLangItem.submenu = localLangMenu
        menu.addItem(localLangItem)

        // Offline Models Manager (Extensible to all TinyASR languages)
        let modelsTitle = modelMgr.isDownloading
            ? "Offline Models (Downloading...)"
            : "Offline Models (\(installedLangs.isEmpty ? "None" : installedLangs.map { $0.uppercased() }.joined(separator: ", ")))"
        let modelsItem = NSMenuItem(title: modelsTitle, action: nil, keyEquivalent: "")
        let modelsMenu = NSMenu()

        let usageMB = modelMgr.installedDiskUsageMB()
        let usageHeader = NSMenuItem(
            title: usageMB > 0.1
                ? String(format: "Active Offline Models: %.1f MB (Extra packs saved in Application Support)", usageMB)
                : "No offline models installed yet",
            action: nil,
            keyEquivalent: ""
        )
        usageHeader.isEnabled = false
        modelsMenu.addItem(usageHeader)

        let hasEN = modelMgr.installedPacks.contains { $0.id == "en" }
        if !hasEN || !modelMgr.isCoreInstalled {
            let starterItem = NSMenuItem(title: "Download English + Core Offline Pack (~38 MB)", action: #selector(downloadStarterModelsAction), keyEquivalent: "")
            starterItem.target = self
            starterItem.isEnabled = !modelMgr.isDownloading
            modelsMenu.addItem(starterItem)
        }

        modelsMenu.addItem(NSMenuItem.separator())
        for pack in LocalModelManager.catalog {
            let bundled = modelMgr.isPackBundled(pack)
            let installed = modelMgr.isPackInstalled(pack)
            let label: String
            if bundled {
                label = "\(pack.displayName) — Built-in"
            } else if installed {
                label = "\(pack.displayName) — Installed (Click to Remove)"
            } else {
                label = "Download \(pack.displayName) (~\(String(format: "%.0f", pack.downloadSizeMB)) MB)"
            }
            let item = NSMenuItem(title: label, action: #selector(toggleLanguagePack(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pack.id
            item.state = installed ? .on : .off
            item.isEnabled = !modelMgr.isDownloading && !bundled
            modelsMenu.addItem(item)
        }

        modelsMenu.addItem(NSMenuItem.separator())
        let openModelsItem = NSMenuItem(title: "Open Models Folder in Finder", action: #selector(openModelsFolder), keyEquivalent: "")
        openModelsItem.target = self
        modelsMenu.addItem(openModelsItem)

        let freeRAMItem = NSMenuItem(title: "Unload Cached Models (Free RAM)", action: #selector(unloadCachedModels), keyEquivalent: "")
        freeRAMItem.target = self
        modelsMenu.addItem(freeRAMItem)

        modelsItem.submenu = modelsMenu
        menu.addItem(modelsItem)

        menu.addItem(NSMenuItem.separator())

        let modeHeader = NSMenuItem(title: "Dictation Mode", action: nil, keyEquivalent: "")
        modeHeader.isEnabled = false
        menu.addItem(modeHeader)

        for mode in DictationMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (cfg.mode == mode) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        let triggerItem = NSMenuItem(title: "Trigger Key: \(cfg.triggerKey.shortName)", action: nil, keyEquivalent: "")
        let triggerMenu = NSMenu()
        for key in TriggerKey.allCases {
            let item = NSMenuItem(title: key.title, action: #selector(selectTriggerKey(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key.rawValue
            item.state = (cfg.triggerKey == key) ? .on : .off
            triggerMenu.addItem(item)
        }
        triggerItem.submenu = triggerMenu
        menu.addItem(triggerItem)

        let modelItem = NSMenuItem(title: "Transcription Engine", action: nil, keyEquivalent: "")
        let modelMenu = NSMenu()
        for pref in ModelPreference.allCases {
            let item = NSMenuItem(title: pref.title, action: #selector(selectModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pref.rawValue
            item.state = (cfg.modelPreference == pref) ? .on : .off
            modelMenu.addItem(item)
        }
        modelItem.submenu = modelMenu
        menu.addItem(modelItem)

        let histItem = NSMenuItem(title: "Recent Transcriptions (\(recentHistory.count))", action: nil, keyEquivalent: "")
        let histMenu = NSMenu()
        if recentHistory.isEmpty {
            let empty = NSMenuItem(title: "No recordings yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            histMenu.addItem(empty)
        } else {
            for (idx, entry) in recentHistory.enumerated() {
                let preview = entry.text.count > 55 ? String(entry.text.prefix(55)) + "..." : entry.text
                let label = "\(preview)  [\(String(format: "%.2fs", entry.latency))]"
                let item = NSMenuItem(title: label, action: #selector(copyHistoryItem(_:)), keyEquivalent: "")
                item.target = self
                item.tag = idx
                histMenu.addItem(item)
            }
        }
        histItem.submenu = histMenu
        menu.addItem(histItem)

        menu.addItem(NSMenuItem.separator())

        let liveHudItem = NSMenuItem(title: "Live Streaming Text in HUD (Local Mode)", action: #selector(toggleLivePreviewInHUD), keyEquivalent: "")
        liveHudItem.target = self
        liveHudItem.state = cfg.livePreviewInHUD ? .on : .off
        menu.addItem(liveHudItem)

        let clipItem = NSMenuItem(title: "Restore Clipboard After Auto-Paste", action: #selector(toggleRestoreClipboard), keyEquivalent: "")
        clipItem.target = self
        clipItem.state = cfg.restoreClipboard ? .on : .off
        menu.addItem(clipItem)

        let soundItem = NSMenuItem(title: "Subtle Start/Paste Sounds", action: #selector(toggleSounds), keyEquivalent: "")
        soundItem.target = self
        soundItem.state = cfg.playSounds ? .on : .off
        menu.addItem(soundItem)

        let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = ConfigStore.shared.isLaunchAtLoginEnabled ? .on : .off
        menu.addItem(loginItem)

        let autoUpdateItem = NSMenuItem(title: "Automatically Check for Updates", action: #selector(toggleAutoCheckUpdates), keyEquivalent: "")
        autoUpdateItem.target = self
        autoUpdateItem.state = cfg.autoCheckUpdates ? .on : .off
        menu.addItem(autoUpdateItem)

        menu.addItem(NSMenuItem.separator())

        let checkUpdateTitle = UpdateManager.shared.isInstalling
            ? "Installing Update..."
            : (UpdateManager.shared.isChecking ? "Checking for Updates..." : "Check for Updates... (v\(UpdateManager.shared.currentVersion))")
        let checkUpdateItem = NSMenuItem(title: checkUpdateTitle, action: #selector(checkForUpdatesManually), keyEquivalent: "")
        checkUpdateItem.target = self
        checkUpdateItem.isEnabled = !UpdateManager.shared.isChecking && !UpdateManager.shared.isInstalling
        menu.addItem(checkUpdateItem)

        let keyMenuItem = NSMenuItem(title: "Set Cloud API Keys (Optional Gemini / Groq)...", action: #selector(openAPIKeyDialog), keyEquivalent: "")
        keyMenuItem.target = self
        menu.addItem(keyMenuItem)

        let vocabItem = NSMenuItem(title: "Edit Custom Vocabulary / Config...", action: #selector(openConfigFile), keyEquivalent: "")
        vocabItem.target = self
        menu.addItem(vocabItem)

        let permItem = NSMenuItem(title: "Permissions (Mic: \(micOK ? "OK" : "Need") | AX: \(axOK ? "OK" : "Need"))", action: #selector(requestAccessibilityAndRefresh), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit OmniType", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = DictationMode(rawValue: raw) else { return }
        ConfigStore.shared.config.mode = mode
        ConfigStore.shared.save()
        if mode == .translateToEnglish && ConfigStore.shared.config.modelPreference.isLocal {
            hud.showWarning(text: "Local TinyASR transcribes directly (no translation)")
        }
        updateStatusIcon(state: .idle)
        rebuildMenu()
    }

    @objc private func selectTriggerKey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let key = TriggerKey(rawValue: raw) else { return }
        ConfigStore.shared.config.triggerKey = key
        ConfigStore.shared.save()
        hotkeys.triggerKey = key
        updateStatusIcon(state: .idle)
        rebuildMenu()

        if key == .fnGlobe {
            checkFnKeyConflictIfNeeded()
        }
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let pref = ModelPreference(rawValue: raw) else { return }
        ConfigStore.shared.config.modelPreference = pref
        ConfigStore.shared.save()
        if pref.isLocal {
            if LocalModelManager.shared.hasReadyLocalModel {
                TinyASREngine.shared.prewarm(languageMode: ConfigStore.shared.config.localLanguage)
                hud.showSuccess(text: "Switched to Local Offline TinyASR")
            } else {
                hud.showWarning(text: "Download offline models in Offline Models menu")
            }
        }
        updateStatusIcon(state: .idle)
        rebuildMenu()
    }

    @objc private func selectLocalLanguage(_ sender: NSMenuItem) {
        guard let lang = sender.representedObject as? String else { return }
        ConfigStore.shared.config.localLanguage = lang
        ConfigStore.shared.config.modelPreference = .localTinyASR
        ConfigStore.shared.save()
        if LocalModelManager.shared.hasReadyLocalModel {
            TinyASREngine.shared.prewarm(languageMode: lang)
        }
        let label = (lang == "auto") ? "Auto" : LocalModelManager.shared.displayName(forLanguage: lang)
        hud.showSuccess(text: "Local language: \(label)")
        updateStatusIcon(state: .idle)
        rebuildMenu()
    }

    @objc private func downloadStarterModelsAction() {
        hud.showTranscribing(text: "Downloading EN + BN models...")
        rebuildMenu()
        LocalModelManager.shared.downloadStarterPacks(
            onProgress: { [weak self] status in
                self?.hud.showTranscribing(text: status)
            },
            completion: { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success:
                    ConfigStore.shared.config.modelPreference = .localTinyASR
                    ConfigStore.shared.save()
                    TinyASREngine.shared.prewarm(languageMode: ConfigStore.shared.config.localLanguage)
                    self.hud.showSuccess(text: "Offline EN + BN models ready!")
                case .failure(let err):
                    self.hud.showWarning(text: "Download failed: \(err.localizedDescription)")
                }
                self.updateStatusIcon(state: .idle)
                self.rebuildMenu()
            }
        )
    }

    @objc private func toggleLanguagePack(_ sender: NSMenuItem) {
        guard let packId = sender.representedObject as? String,
              let pack = LocalModelManager.catalog.first(where: { $0.id == packId }) else { return }

        guard !LocalModelManager.shared.isPackBundled(pack) else { return }

        if LocalModelManager.shared.isPackInstalled(pack) {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Remove Offline Model Pack?"
            alert.informativeText = "Remove \(pack.displayName) (\(pack.fileName)) from your Mac? You can re-download it anytime."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Keep")
            if presentFloatingAlert(alert) == .alertFirstButtonReturn {
                TinyASREngine.shared.unloadAllModels()
                try? LocalModelManager.shared.deletePack(pack)
                hud.showSuccess(text: "Removed \(pack.displayName)")
                rebuildMenu()
            }
            return
        }

        hud.showTranscribing(text: "Downloading \(pack.displayName)...")
        rebuildMenu()
        LocalModelManager.shared.downloadPack(
            pack,
            onProgress: { [weak self] status in
                self?.hud.showTranscribing(text: status)
            },
            completion: { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success:
                    self.hud.showSuccess(text: "Installed \(pack.displayName)")
                case .failure(let err):
                    self.hud.showWarning(text: "Download failed: \(err.localizedDescription)")
                }
                self.rebuildMenu()
            }
        )
    }

    @objc private func openModelsFolder() {
        try? FileManager.default.createDirectory(at: LocalModelManager.shared.modelsDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(LocalModelManager.shared.modelsDirectory)
    }

    @objc private func unloadCachedModels() {
        TinyASREngine.shared.unloadAllModels()
        hud.showSuccess(text: "Freed cached model RAM")
    }

    @objc private func toggleLivePreviewInHUD() {
        ConfigStore.shared.config.livePreviewInHUD.toggle()
        ConfigStore.shared.save()
        rebuildMenu()
    }

    @objc private func copyHistoryItem(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0, idx < recentHistory.count else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(recentHistory[idx].text, forType: .string)
        hud.showSuccess(text: "Copied to clipboard")
    }

    @objc private func toggleRestoreClipboard() {
        ConfigStore.shared.config.restoreClipboard.toggle()
        ConfigStore.shared.save()
        rebuildMenu()
    }

    @objc private func toggleSounds() {
        ConfigStore.shared.config.playSounds.toggle()
        ConfigStore.shared.save()
        rebuildMenu()
    }

    @objc private func toggleLaunchAtLogin() {
        let next = !ConfigStore.shared.isLaunchAtLoginEnabled
        ConfigStore.shared.setLaunchAtLogin(next)
        rebuildMenu()
    }

    @objc private func toggleAutoCheckUpdates() {
        ConfigStore.shared.config.autoCheckUpdates.toggle()
        ConfigStore.shared.save()
        scheduleBackgroundUpdateChecks()
        rebuildMenu()
    }

    private func promptFirstRunSetup() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Welcome to OmniType — Choose Your Speech Engine"
        alert.informativeText = """
        • Local Offline (Recommended): Runs 100% on your Mac with TinyASR — free, private, zero API key needed (~72 MB download for English + Bangla + Auto-Detect).
        • Cloud API (Optional): Use your own free Gemini or Groq API key for cloud rewriting or translation.
        """
        alert.addButton(withTitle: "Download Offline EN + BN (~72 MB)")
        alert.addButton(withTitle: "Use Cloud API Key...")
        alert.addButton(withTitle: "Later")

        let resp = presentFloatingAlert(alert)
        if resp == .alertFirstButtonReturn {
            downloadStarterModelsAction()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.checkFnKeyConflictIfNeeded()
            }
        } else if resp == .alertSecondButtonReturn {
            promptForAPIKeys(isFirstRun: true)
        }
    }

    private func handlePostUpdateCheck() {
        let current = UpdateManager.shared.currentVersion
        let previous = ConfigStore.shared.config.lastSeenAppVersion
        if previous != current {
            ConfigStore.shared.config.lastSeenAppVersion = current
            ConfigStore.shared.save()

            if !previous.isEmpty && UpdateManager.isVersion(current, newerThan: previous) {
                if AXIsProcessTrusted() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                        self?.hud.showSuccess(text: "Updated to OmniType v\(current)")
                    }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                        self?.showPostUpdateAccessibilityAlert(version: current)
                    }
                }
            }
        }
    }

    private func showPostUpdateAccessibilityAlert(version: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Updated to OmniType v\(version)"
        alert.informativeText = """
        Because this open-source build is unsigned, macOS resets Accessibility trust whenever the app binary changes.

        In System Settings → Privacy & Security → Accessibility:
        1. Select OmniType and click "−" to remove the old entry
        2. Click "+" and re-add /Applications/OmniType.app

        OmniType will activate automatically as soon as you do—no restart needed.
        """
        alert.addButton(withTitle: "Open Accessibility Settings")
        alert.addButton(withTitle: "Later")

        if presentFloatingAlert(alert) == .alertFirstButtonReturn {
            openAccessibilitySettings()
        }
    }

    private func scheduleBackgroundUpdateChecks() {
        updateCheckTimer?.invalidate()
        updateCheckTimer = nil
        guard ConfigStore.shared.config.autoCheckUpdates else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) { [weak self] in
            self?.runBackgroundUpdateCheck()
        }
        updateCheckTimer = Timer.scheduledTimer(withTimeInterval: 12 * 60 * 60, repeats: true) { [weak self] _ in
            self?.runBackgroundUpdateCheck()
        }
    }

    private func runBackgroundUpdateCheck() {
        guard ConfigStore.shared.config.autoCheckUpdates else { return }
        UpdateManager.shared.checkForUpdates { [weak self] outcome in
            guard let self = self else { return }
            self.rebuildMenu()
            if case .updateAvailable(let info) = outcome, self.promptedUpdateVersion != info.version {
                self.promptedUpdateVersion = info.version
                self.hud.showSuccess(text: "OmniType v\(info.version) available in menu")
            }
        }
    }

    @objc private func checkForUpdatesManually() {
        hud.showTranscribing(text: "Checking updates...")
        rebuildMenu()
        UpdateManager.shared.checkForUpdates { [weak self] outcome in
            guard let self = self else { return }
            self.hud.hideImmediately()
            self.rebuildMenu()
            switch outcome {
            case .updateAvailable(let info):
                self.showUpdateAlert(info)
            case .upToDate(let current):
                self.hud.showSuccess(text: "Up to date (v\(current))")
            case .failed(let message):
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Update Check Failed"
                alert.informativeText = "\(message)\n\nYou can also check GitHub Releases directly."
                alert.addButton(withTitle: "Open GitHub Releases")
                alert.addButton(withTitle: "OK")
                if self.presentFloatingAlert(alert) == .alertFirstButtonReturn,
                   let url = URL(string: "https://github.com/nehalhasnain/OmniType/releases") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    @objc private func promptAvailableUpdate() {
        if let info = UpdateManager.shared.availableUpdate {
            showUpdateAlert(info)
        } else {
            checkForUpdatesManually()
        }
    }

    private func showUpdateAlert(_ info: UpdateReleaseInfo) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "OmniType v\(info.version) Is Available"
        let notesSnippet: String
        if let notes = info.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            notesSnippet = "\n\n\(notes)"
        } else {
            notesSnippet = ""
        }
        alert.informativeText = "You are running v\(UpdateManager.shared.currentVersion). Click Install & Relaunch to download, verify, and update automatically.\(notesSnippet)"
        alert.addButton(withTitle: "Install & Relaunch")
        alert.addButton(withTitle: "Release Notes")
        alert.addButton(withTitle: "Later")

        let response = presentFloatingAlert(alert)
        if response == .alertFirstButtonReturn {
            UpdateManager.shared.downloadAndInstall(
                info,
                onStatus: { [weak self] status in
                    self?.hud.showTranscribing(text: status)
                    self?.rebuildMenu()
                },
                onFailure: { [weak self] err in
                    guard let self = self else { return }
                    self.hud.hideImmediately()
                    self.rebuildMenu()
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = "Automatic Update Failed"
                    errAlert.informativeText = "\(err)\n\nYou can download v\(info.version) manually from GitHub."
                    errAlert.addButton(withTitle: "Open Release Page")
                    errAlert.addButton(withTitle: "OK")
                    if self.presentFloatingAlert(errAlert) == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(info.releaseURL)
                    }
                }
            )
        } else if response == .alertSecondButtonReturn {
            NSWorkspace.shared.open(info.releaseURL)
        }
    }

    @objc private func openAPIKeyDialog() {
        promptForAPIKeys(isFirstRun: false)
    }

    private func presentFloatingAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        alert.layout()
        alert.window.level = .floating
        alert.window.collectionBehavior.insert(.moveToActiveSpace)
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
        return alert.runModal()
    }

    private func promptForAPIKeys(isFirstRun: Bool) {
        let alert = NSAlert()
        alert.messageText = isFirstRun ? "Configure Optional Cloud API Keys" : "Configure Optional Cloud API Keys"
        alert.informativeText = "Not needed for Local Offline (TinyASR) mode! Add a free Gemini key (aistudio.google.com/apikey) and/or Groq key (console.groq.com) only if you want cloud modes or translation."
        alert.addButton(withTitle: "Save Keys")
        alert.addButton(withTitle: "Get Free Gemini Key")
        alert.addButton(withTitle: "Cancel")

        let stack = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 84))

        let gemLabel = NSTextField(labelWithString: "Gemini API Key (optional):")
        gemLabel.frame = NSRect(x: 0, y: 64, width: 380, height: 18)
        gemLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        stack.addSubview(gemLabel)

        let gemInput = NSSecureTextField(frame: NSRect(x: 0, y: 38, width: 380, height: 22))
        gemInput.placeholderString = ConfigStore.shared.config.geminiApiKey.isEmpty ? "AIza... (optional)" : "Saved (leave blank to keep existing)"
        stack.addSubview(gemInput)

        let groqLabel = NSTextField(labelWithString: "Groq API Key (optional sub-second Whisper backup):")
        groqLabel.frame = NSRect(x: 0, y: 20, width: 380, height: 18)
        groqLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        stack.addSubview(groqLabel)

        let groqInput = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 22))
        groqInput.placeholderString = ConfigStore.shared.config.groqApiKey.isEmpty ? "gsk_... (optional)" : "Saved (leave blank to keep existing)"
        stack.addSubview(groqInput)

        alert.accessoryView = stack

        let response = presentFloatingAlert(alert)
        if response == .alertFirstButtonReturn {
            let newGem = gemInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let newGroq = groqInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newGem.isEmpty {
                ConfigStore.shared.config.geminiApiKey = newGem
            }
            if !newGroq.isEmpty {
                ConfigStore.shared.config.groqApiKey = newGroq
            }
            if isFirstRun && ConfigStore.shared.config.hasAnyKey && !LocalModelManager.shared.hasReadyLocalModel {
                ConfigStore.shared.config.modelPreference = .autoFailover
            }
            ConfigStore.shared.save()
            hud.showSuccess(text: "API keys saved")
            rebuildMenu()
        } else if response == .alertSecondButtonReturn {
            if let url = URL(string: "https://aistudio.google.com/apikey") {
                NSWorkspace.shared.open(url)
            }
        }

        if isFirstRun && response != .alertSecondButtonReturn {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.checkFnKeyConflictIfNeeded()
            }
        }
    }

    private func checkFnKeyConflictIfNeeded() {
        let cfg = ConfigStore.shared.config
        guard cfg.triggerKey == .fnGlobe, !cfg.dismissedFnConflictWarning else { return }
        let fnUsage = AppleFnUsage.current()
        guard fnUsage.isConflicting else { return }
        showFnConflictAlert(usage: fnUsage)
    }

    @objc private func openFnConflictPrompt() {
        let fnUsage = AppleFnUsage.current()
        guard fnUsage.isConflicting else {
            hud.showSuccess(text: "Globe/Fn key is set to Do Nothing")
            rebuildMenu()
            return
        }
        showFnConflictAlert(usage: fnUsage)
    }

    private func showFnConflictAlert(usage: AppleFnUsage) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Globe / Fn Key Conflict Detected"
        alert.informativeText = """
        \(usage.conflictDescription)

        For the cleanest experience, either:
        • Open System Settings → Keyboard and set "Press 🌐/Fn key to" to "Do Nothing", or
        • Switch OmniType's trigger key to Right Option.
        """
        alert.addButton(withTitle: "Open Keyboard Settings")
        alert.addButton(withTitle: "Switch to Right Option")
        alert.addButton(withTitle: "Keep Fn Anyway")

        let response = presentFloatingAlert(alert)
        switch response {
        case .alertFirstButtonReturn:
            ConfigStore.shared.config.dismissedFnConflictWarning = true
            ConfigStore.shared.save()
            openKeyboardSettings()
        case .alertSecondButtonReturn:
            ConfigStore.shared.config.triggerKey = .rightOption
            ConfigStore.shared.save()
            hotkeys.triggerKey = .rightOption
            updateStatusIcon(state: .idle)
            hud.showSuccess(text: "Trigger switched to Right Option")
        default:
            ConfigStore.shared.config.dismissedFnConflictWarning = true
            ConfigStore.shared.save()
        }
        rebuildMenu()
    }

    private func openKeyboardSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.keyboard"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    @objc private func openConfigFile() {
        ConfigStore.shared.save()
        NSWorkspace.shared.open(ConfigStore.shared.configURL)
    }

    @objc private func openMicSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAccessibilitySettings() {
        let opts: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        AXIsProcessTrustedWithOptions(opts)
        if hotkeys.hookStatus != .eventTap {
            startPermissionWatch()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleManualDictation() {
        if recorder.isRecording {
            hotkeys.notifyRecordingEndedExternally()
            finishRecordingAndTranscribe()
        } else {
            beginRecording(kind: .handsFree)
        }
    }

    @objc private func requestAccessibilityAndRefresh() {
        let opts: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        let trusted = AXIsProcessTrustedWithOptions(opts)
        lastKnownAXTrusted = trusted
        if trusted {
            eventTapActive = hotkeys.start()
            if eventTapActive {
                permissionPollTimer?.invalidate()
                permissionPollTimer = nil
            }
            hud.showSuccess(text: "Permissions active!")
        } else {
            openAccessibilitySettings()
        }
        rebuildMenu()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
