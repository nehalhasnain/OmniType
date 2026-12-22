import Cocoa
import Carbon.HIToolbox

final class HotkeyManager {
    enum RecordingKind {
        case pushToTalk
        case handsFree
    }

    var triggerKey: TriggerKey = .fnGlobe

    var onStartRecording: ((RecordingKind) -> Void)?
    var onStopRecording: (() -> Void)?
    var onCancelRecording: (() -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var fallbackFlagsMonitor: Any?
    private var fallbackKeyMonitor: Any?

    private var isTriggerDown = false
    private var triggerDownAt: Date?
    private var lastQuickTapAt: Date?
    private var activeRecordingKind: RecordingKind?
    private var otherKeyPressedDuringHold = false

    private let doubleTapWindow: TimeInterval = 0.40
    private let minHoldDuration: TimeInterval = 0.28

    deinit {
        stop()
    }

    func start() -> Bool {
        stop()
        if startCGEventTap() {
            return true
        }
        startFallbackMonitors()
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

    private func startCGEventTap() -> Bool {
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
            options: .listenOnly,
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
            let isFnKey = (keyCode == 63 || keyCode == 179)
            let hasOther = !cgFlags.intersection(otherModsMask).isEmpty
            if isFnKey || (isTriggerDown && !fnFlag) {
                return (true, fnFlag, hasOther)
            }
            return (false, false, hasOther)

        case .rightOption:
            let optFlag = cgFlags.contains(.maskAlternate)
            let isRightOpt = (keyCode == Int(kVK_RightOption))
            let others: CGEventFlags = [.maskShift, .maskControl, .maskCommand]
            let hasOther = !cgFlags.intersection(others).isEmpty
            if isRightOpt || (isTriggerDown && !optFlag) {
                return (true, optFlag, hasOther)
            }
            return (false, false, hasOther)

        case .rightCommand:
            let cmdFlag = cgFlags.contains(.maskCommand)
            let isRightCmd = (keyCode == Int(kVK_RightCommand))
            let others: CGEventFlags = [.maskShift, .maskControl, .maskAlternate]
            let hasOther = !cgFlags.intersection(others).isEmpty
            if isRightCmd || (isTriggerDown && !cmdFlag) {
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
