import Cocoa
import Carbon.HIToolbox

enum AppleFnUsage: Equatable {
    case doNothing
    case changeInputSource
    case showEmojiAndSymbols
    case startDictation
    case systemDefaultUnset
    case other(Int)

    static func current() -> AppleFnUsage {
        let domain = "com.apple.HIToolbox" as CFString
        let key = "AppleFnUsageType" as CFString
        CFPreferencesAppSynchronize(domain)
        guard let raw = CFPreferencesCopyAppValue(key, domain) as? NSNumber else {
            return .systemDefaultUnset
        }
        switch raw.intValue {
        case 0: return .doNothing
        case 1: return .changeInputSource
        case 2: return .showEmojiAndSymbols
        case 3: return .startDictation
        default: return .other(raw.intValue)
        }
    }

    var isConflicting: Bool {
        self != .doNothing
    }

    var shortLabel: String {
        switch self {
        case .doNothing: return "Do Nothing"
        case .changeInputSource: return "Change Input Source"
        case .showEmojiAndSymbols: return "Show Emoji & Symbols"
        case .startDictation: return "Start Dictation"
        case .systemDefaultUnset: return "macOS Default (Emoji / Input)"
        case .other(let code): return "System Action (\(code))"
        }
    }

    var conflictDescription: String {
        switch self {
        case .changeInputSource:
            return "Your Mac's \"Press 🌐/Fn key to\" setting is currently \"Change Input Source\". Using Fn for dictation can switch keyboard layouts or pop up the input switcher at the same time."
        case .showEmojiAndSymbols:
            return "Your Mac's \"Press 🌐/Fn key to\" setting is currently \"Show Emoji & Symbols\". Tapping or releasing Fn can open the Emoji picker over your text field."
        case .startDictation:
            return "Your Mac's \"Press 🌐/Fn key to\" setting is currently \"Start Dictation\" (press Fn twice), which clashes directly with OmniType's double-tap Fn hands-free mode."
        case .systemDefaultUnset:
            return "Your Mac's \"Press 🌐/Fn key to\" setting is still on the macOS default (usually Emoji & Symbols or Change Input Source), which can trigger alongside OmniType when you tap or hold Fn."
        case .other:
            return "Your Mac has a system action assigned to the Globe/Fn key, which can trigger alongside OmniType."
        case .doNothing:
            return ""
        }
    }
}

final class HotkeyManager {
    enum RecordingKind {
        case pushToTalk
        case handsFree
    }

    enum HookStatus: String {
        case eventTap = "CGEventTap Active"
        case fallbackMonitor = "Fallback Monitor (Need Accessibility)"
        case inactive = "Inactive (Need Accessibility)"
    }

    var triggerKey: TriggerKey = .fnGlobe

    var onStartRecording: ((RecordingKind) -> Void)?
    var onStopRecording: (() -> Void)?
    var onCancelRecording: (() -> Void)?

    private(set) var hookStatus: HookStatus = .inactive

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var fallbackFlagsMonitor: Any?
    private var fallbackKeyMonitor: Any?
    private var localFlagsMonitor: Any?

    private var isTriggerDown = false
    private var triggerDownAt: Date?
    private var lastQuickTapAt: Date?
    private var activeRecordingKind: RecordingKind?
    private var otherKeyPressedDuringHold = false

    private let doubleTapWindow: TimeInterval = 0.40
    private let minHoldDuration: TimeInterval = 0.25

    deinit {
        stop()
    }

    @discardableResult
    func start() -> Bool {
        stop()
        // Always register local monitor so hotkeys work even if OmniType owns focus
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self = self else { return event }
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            self.handleFlagsChanged(keyCode: Int(event.keyCode), cgFlags: flags)
            return event
        }

        // Require Accessibility + .defaultTap on macOS Sequoia.
        // Do NOT fall back to .listenOnly: without Input Monitoring, macOS returns a non-nil
        // silent tap that drops all key events while falsely reporting an active hook.
        if AXIsProcessTrusted(), startCGEventTap(options: .defaultTap) {
            hookStatus = .eventTap
            NSLog("OmniType: HotkeyManager started with CGEventTap (.defaultTap)")
            return true
        }

        if AXIsProcessTrusted() {
            startFallbackMonitors()
            hookStatus = .fallbackMonitor
            NSLog("OmniType: HotkeyManager running with fallback NSEvent monitor (AX=true)")
        } else {
            hookStatus = .inactive
            NSLog("OmniType: Waiting for Accessibility permission to start CGEventTap (.defaultTap)")
        }
        return false
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil

        if let m = fallbackFlagsMonitor {
            NSEvent.removeMonitor(m)
            fallbackFlagsMonitor = nil
        }
        if let m = fallbackKeyMonitor {
            NSEvent.removeMonitor(m)
            fallbackKeyMonitor = nil
        }
        if let m = localFlagsMonitor {
            NSEvent.removeMonitor(m)
            localFlagsMonitor = nil
        }
        hookStatus = .inactive
        resetState()
    }

    func notifyRecordingEndedExternally() {
        activeRecordingKind = nil
        otherKeyPressedDuringHold = false
    }

    private func resetState() {
        isTriggerDown = false
        triggerDownAt = nil
        lastQuickTapAt = nil
        activeRecordingKind = nil
        otherKeyPressedDuringHold = false
    }

    private func startCGEventTap(options: CGEventTapOptions) -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = manager.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags

            if type == .flagsChanged {
                DispatchQueue.main.async {
                    manager.handleFlagsChanged(keyCode: keyCode, cgFlags: flags)
                }
            } else if type == .keyDown {
                DispatchQueue.main.async {
                    manager.handleKeyDown(keyCode: keyCode)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    private func startFallbackMonitors() {
        fallbackFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self = self else { return }
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            self.handleFlagsChanged(keyCode: Int(event.keyCode), cgFlags: flags)
        }
        fallbackKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(keyCode: Int(event.keyCode))
        }
    }

    private func isTriggerEvent(keyCode: Int, cgFlags: CGEventFlags) -> (matched: Bool, isDown: Bool, hasOtherModifiers: Bool) {
        let otherModsMask: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        switch triggerKey {
        case .fnGlobe:
            let fnFlag = cgFlags.contains(.maskSecondaryFn)
            let hasOther = !cgFlags.intersection(otherModsMask).isEmpty
            // Detect any transition of the Fn/Globe modifier flag regardless of Mac keyboard model/keyCode
            if fnFlag != isTriggerDown {
                return (true, fnFlag, hasOther)
            }
            return (false, false, hasOther)

        case .rightOption:
            let optFlag = cgFlags.contains(.maskAlternate)
            let isRightOpt = (keyCode == Int(kVK_RightOption))
            let others: CGEventFlags = [.maskShift, .maskControl, .maskCommand]
            let hasOther = !cgFlags.intersection(others).isEmpty
            if (isRightOpt && optFlag != isTriggerDown) || (isTriggerDown && !optFlag) {
                return (true, optFlag, hasOther)
            }
            return (false, false, hasOther)

        case .rightCommand:
            let cmdFlag = cgFlags.contains(.maskCommand)
            let isRightCmd = (keyCode == Int(kVK_RightCommand))
            let others: CGEventFlags = [.maskShift, .maskControl, .maskAlternate]
            let hasOther = !cgFlags.intersection(others).isEmpty
            if (isRightCmd && cmdFlag != isTriggerDown) || (isTriggerDown && !cmdFlag) {
                return (true, cmdFlag, hasOther)
            }
            return (false, false, hasOther)
        }
    }

    private func handleKeyDown(keyCode: Int) {
        if keyCode == Int(kVK_Escape), activeRecordingKind != nil {
            activeRecordingKind = nil
            otherKeyPressedDuringHold = true
            onCancelRecording?()
            return
        }

        if isTriggerDown {
            otherKeyPressedDuringHold = true
            if activeRecordingKind == .pushToTalk {
                activeRecordingKind = nil
                onCancelRecording?()
            }
        }
    }

    private func handleFlagsChanged(keyCode: Int, cgFlags: CGEventFlags) {
        let info = isTriggerEvent(keyCode: keyCode, cgFlags: cgFlags)

        if !info.matched {
            if isTriggerDown && info.hasOtherModifiers {
                otherKeyPressedDuringHold = true
                if activeRecordingKind == .pushToTalk {
                    activeRecordingKind = nil
                    onCancelRecording?()
                }
            }
            return
        }

        if info.isDown && !isTriggerDown {
            guard !info.hasOtherModifiers else { return }
            isTriggerDown = true
            triggerDownAt = Date()
            otherKeyPressedDuringHold = false

            if activeRecordingKind == .handsFree {
                activeRecordingKind = nil
                lastQuickTapAt = nil
                onStopRecording?()
                return
            }

            if let lastTap = lastQuickTapAt, Date().timeIntervalSince(lastTap) <= doubleTapWindow {
                lastQuickTapAt = nil
                activeRecordingKind = .handsFree
                onStartRecording?(.handsFree)
                return
            }

            activeRecordingKind = .pushToTalk
            onStartRecording?(.pushToTalk)

        } else if !info.isDown && isTriggerDown {
            isTriggerDown = false
            let holdTime = triggerDownAt.map { Date().timeIntervalSince($0) } ?? 0
            triggerDownAt = nil

            if otherKeyPressedDuringHold {
                otherKeyPressedDuringHold = false
                return
            }

            if activeRecordingKind == .handsFree {
                return
            }

            if activeRecordingKind == .pushToTalk {
                activeRecordingKind = nil
                if holdTime < minHoldDuration {
                    lastQuickTapAt = Date()
                    onCancelRecording?()
                } else {
                    lastQuickTapAt = nil
                    onStopRecording?()
                }
            }
        }
    }
}
