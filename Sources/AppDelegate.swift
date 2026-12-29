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

        // Friendly first-run onboarding: API key first, then check macOS Globe/Fn key conflicts
        if !ConfigStore.shared.config.hasAnyKey {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.promptForAPIKeys(isFirstRun: true)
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
        button.toolTip = "OmniType — \(ConfigStore.shared.config.mode.title) (\(ConfigStore.shared.config.triggerKey.shortName))"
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
                let key = ConfigStore.shared.config.triggerKey.shortName
                hud.showListening(text: "Hands-free (\(key) to stop)")
            }
            return
        }

        let cfg = ConfigStore.shared.config
        guard cfg.hasAnyKey else {
            hud.showWarning(text: "Add API key in OmniType menu")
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
            TranscriptionClient.shared.prewarmConnection(
                preference: cfg.modelPreference,
                hasGroqKey: !cfg.groqApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
            do {
                try self.recorder.startRecording()
                self.updateStatusIcon(state: .recording)
                if cfg.playSounds {
                    NSSound(named: "Tink")?.play()
                }
                let badge = cfg.mode.shortBadge
                if kind == .handsFree {
                    let key = cfg.triggerKey.shortName
                    self.hud.showListening(text: "Hands-free (\(key) to stop)")
                } else {
                    self.hud.showListening(text: "Listening • \(badge)")
                }
            } catch {
                self.hud.showWarning(text: "Mic error")
                self.hotkeys.notifyRecordingEndedExternally()
            }
        }
    }

    private func cancelRecording() {
        recorder.stopAndDiscard()
        hud.hideImmediately()
        updateStatusIcon(state: .idle)
    }

    private func finishRecordingAndTranscribe() {
        guard let result = recorder.stopRecording() else {
            hud.hideImmediately()
            updateStatusIcon(state: .idle)
            return
        }

        guard result.duration >= 0.25, result.hadSpeech else {
            try? FileManager.default.removeItem(at: result.url)
            hud.hideImmediately()
            updateStatusIcon(state: .idle)
            return
        }

        isProcessing = true
        updateStatusIcon(state: .transcribing)
        hud.showTranscribing(text: "Transcribing...")

        let cfg = ConfigStore.shared.config
        let targetApp = activeAppAtRecordStart

        TranscriptionClient.shared.transcribe(
            audioURL: result.url,
            config: cfg,
            activeApp: targetApp
        ) { [weak self] apiResult in
            try? FileManager.default.removeItem(at: result.url)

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
                        self.hud.showSuccess(text: String(format: "Pasted (%.1fs)", res.latencySeconds))
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(res.text, forType: .string)
                        self.hud.showWarning(text: "Copied! Grant Accessibility to auto-paste")
                    }

                case .failure(let error):
                    NSLog("OmniType error: \(error.localizedDescription)")
                    self.hud.showWarning(text: "API error — check menu")
                }
            }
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

        let header = NSMenuItem(title: "OmniType • Hold \(cfg.triggerKey.shortName) or Double-Tap \(cfg.triggerKey.shortName)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let hookInfo = NSMenuItem(title: "Keyboard Hook: \(hotkeys.hookStatus.rawValue)", action: nil, keyEquivalent: "")
        hookInfo.isEnabled = false
        menu.addItem(hookInfo)

        let manualTitle = recorder.isRecording ? "Stop Recording & Paste" : "Start Dictation Now (Manual)"
        let manualItem = NSMenuItem(title: manualTitle, action: #selector(toggleManualDictation), keyEquivalent: "")
        manualItem.target = self
        menu.addItem(manualItem)

        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let axOK = AXIsProcessTrusted()
        let keyOK = cfg.hasAnyKey
        let fnUsage = AppleFnUsage.current()
        let fnConflict = (cfg.triggerKey == .fnGlobe) && fnUsage.isConflicting
        let pendingUpdate = UpdateManager.shared.availableUpdate

        if !micOK || !axOK || !keyOK || fnConflict || pendingUpdate != nil {
            menu.addItem(NSMenuItem.separator())
            if let update = pendingUpdate {
                let item = NSMenuItem(title: "Update Available: v\(update.version) (Install & Relaunch...)", action: #selector(promptAvailableUpdate), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            if !keyOK {
                let item = NSMenuItem(title: "! Set Free Gemini / Groq API Key...", action: #selector(openAPIKeyDialog), keyEquivalent: "")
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
                let label = "\(preview)  [\(String(format: "%.1fs", entry.latency))]"
                let item = NSMenuItem(title: label, action: #selector(copyHistoryItem(_:)), keyEquivalent: "")
                item.target = self
                item.tag = idx
                histMenu.addItem(item)
            }
        }
        histItem.submenu = histMenu
        menu.addItem(histItem)

        menu.addItem(NSMenuItem.separator())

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

        let keyMenuItem = NSMenuItem(title: "Set API Keys (Gemini / Groq)...", action: #selector(openAPIKeyDialog), keyEquivalent: "")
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
        alert.messageText = isFirstRun ? "Welcome to OmniType — Add Your Free API Key" : "Configure OmniType API Keys"
        alert.informativeText = "OmniType uses your own API key (saved locally with chmod 600 at ~/.config/omnitype/config.json). Add a free Gemini key (aistudio.google.com/apikey) and/or an optional Groq key (console.groq.com) for automatic failover."
        alert.addButton(withTitle: "Save Keys")
        alert.addButton(withTitle: "Get Free Gemini Key")
        alert.addButton(withTitle: "Cancel")

        let stack = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 84))

        let gemLabel = NSTextField(labelWithString: "Gemini API Key (recommended):")
        gemLabel.frame = NSRect(x: 0, y: 64, width: 380, height: 18)
        gemLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        stack.addSubview(gemLabel)

        let gemInput = NSSecureTextField(frame: NSRect(x: 0, y: 38, width: 380, height: 22))
        gemInput.placeholderString = ConfigStore.shared.config.geminiApiKey.isEmpty ? "AIza... (paste Gemini key)" : "Saved (leave blank to keep existing)"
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
