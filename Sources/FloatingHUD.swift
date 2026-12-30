import Cocoa

final class WaveformView: NSView {
    private let barCount = 7
    private var levels: [CGFloat] = Array(repeating: 0.22, count: 7)
    var barColor: NSColor = NSColor(srgbRed: 1.0, green: 0.29, blue: 0.29, alpha: 1.0)

    override var isOpaque: Bool { false }

    func pushLevel(_ normalized: Float) {
        let clamped = max(0.16, min(1.0, CGFloat(normalized)))
        let weights: [CGFloat] = [0.45, 0.72, 0.92, 1.0, 0.88, 0.68, 0.42]
        for i in 0..<barCount {
            let jitter = CGFloat.random(in: 0.82...1.18)
            let target = max(0.16, min(1.0, clamped * weights[i] * jitter))
            levels[i] = levels[i] * 0.32 + target * 0.68
        }
        needsDisplay = true
    }

    func setPulse(_ phase: CGFloat) {
        for i in 0..<barCount {
            let v = 0.28 + 0.42 * (0.5 + 0.5 * sin(phase + CGFloat(i) * 0.65))
            levels[i] = v
        }
        needsDisplay = true
    }

    func setFullSolid() {
        levels = [0.46, 0.66, 0.84, 0.94, 0.84, 0.66, 0.46]
        needsDisplay = true
    }

    func reset() {
        levels = Array(repeating: 0.22, count: 7)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let barWidth: CGFloat = 3.0
        let gap: CGFloat = 3.0
        let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * gap
        let startX = (bounds.width - totalWidth) / 2.0
        let maxHeight = bounds.height - 2.0

        barColor.setFill()
        for i in 0..<barCount {
            let h = max(3.5, maxHeight * levels[i])
            let x = startX + CGFloat(i) * (barWidth + gap)
            let y = (bounds.height - h) / 2.0
            let path = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barWidth, height: h), xRadius: 1.5, yRadius: 1.5)
            path.fill()
        }
    }
}

/// Pure vector-drawn capsule with a capsule-contoured shadow and zero rectangular window/backdrop box.
private final class CapsuleCanvasView: NSView {
    let shadowMargin: CGFloat = 14.0
    var borderColor: NSColor = NSColor(srgbRed: 1.0, green: 0.29, blue: 0.29, alpha: 0.50) {
        didSet { needsDisplay = true }
    }
    var dotColor: NSColor = NSColor(srgbRed: 1.0, green: 0.29, blue: 0.29, alpha: 1.0) {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    var pillRect: NSRect {
        bounds.insetBy(dx: shadowMargin, dy: shadowMargin)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        let rect = pillRect
        guard rect.width > 4, rect.height > 4 else { return }
        let radius = rect.height / 2.0
        let capsulePath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        // 1. Soft capsule-shaped drop shadow + rich dark obsidian fill
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.42)
        shadow.shadowBlurRadius = 9.0
        shadow.shadowOffset = NSSize(width: 0, height: -2.5)
        shadow.set()

        NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.94).setFill()
        capsulePath.fill()
        NSGraphicsContext.restoreGraphicsState()

        // 2. Crisp 1pt inner hairline border following exact capsule curve
        let borderRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: borderRect.height / 2.0, yRadius: borderRect.height / 2.0)
        borderPath.lineWidth = 1.0
        borderColor.setStroke()
        borderPath.stroke()

        // 3. Crisp glowing status dot inside left side of capsule
        let dotSize: CGFloat = 9.5
        let dotRect = NSRect(
            x: rect.minX + 14.0,
            y: rect.midY - dotSize / 2.0,
            width: dotSize,
            height: dotSize
        )
        NSGraphicsContext.saveGraphicsState()
        let dotGlow = NSShadow()
        dotGlow.shadowColor = dotColor.withAlphaComponent(0.65)
        dotGlow.shadowBlurRadius = 4.0
        dotGlow.shadowOffset = .zero
        dotGlow.set()
        dotColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class FloatingHUD {
    private var panel: NSPanel?
    private let canvas = CapsuleCanvasView()
    private let waveform = WaveformView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var hideWorkItem: DispatchWorkItem?
    private var pulseTimer: Timer?
    private var pulsePhase: CGFloat = 0

    // Pure capsule dimensions (excluding transparent shadow margin)
    private let minimalPillWidth: CGFloat = 84
    private let toastPillWidth: CGFloat = 270
    private let expandedPillWidth: CGFloat = 460
    private let pillHeight: CGFloat = 34
    private var currentPillWidth: CGFloat = 84

    private let redAccent = NSColor(srgbRed: 1.0, green: 0.29, blue: 0.29, alpha: 1.0)
    private let greenAccent = NSColor(srgbRed: 0.19, green: 0.86, blue: 0.44, alpha: 1.0)
    private let orangeAccent = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.16, alpha: 1.0)

    init() {
        setupPanel()
    }

    private func windowSize(forPillWidth w: CGFloat) -> NSSize {
        let m = canvas.shadowMargin * 2.0
        return NSSize(width: w + m, height: pillHeight + m)
    }

    private func setupPanel() {
        let winSize = windowSize(forPillWidth: minimalPillWidth)
        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: winSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        // Critical: disable WindowServer's rectangular window shadow; CapsuleCanvasView draws a true capsule shadow.
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.hidesOnDeactivate = false

        canvas.frame = NSRect(origin: .zero, size: winSize)
        canvas.wantsLayer = false

        let m = canvas.shadowMargin
        waveform.frame = NSRect(x: m + 30, y: m + (pillHeight - 18) / 2.0, width: 42, height: 18)
        canvas.addSubview(waveform)

        statusLabel.frame = NSRect(x: m + 78, y: m + (pillHeight - 18) / 2.0, width: toastPillWidth - 92, height: 18)
        statusLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        statusLabel.backgroundColor = .clear
        statusLabel.drawsBackground = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.isHidden = true
        canvas.addSubview(statusLabel)

        p.contentView = canvas
        self.panel = p
    }

    private func setLayout(pillWidth: CGFloat, showText: Bool, accent: NSColor) {
        guard let panel = panel else { return }
        if abs(currentPillWidth - pillWidth) > 0.5 {
            currentPillWidth = pillWidth
            let newSize = windowSize(forPillWidth: pillWidth)
            var frame = panel.frame
            let centerX = frame.midX
            frame.size = newSize
            frame.origin.x = centerX - newSize.width / 2.0
            panel.setFrame(frame, display: true)
            canvas.frame = NSRect(origin: .zero, size: newSize)

            let m = canvas.shadowMargin
            waveform.frame = NSRect(x: m + 30, y: m + (pillHeight - 18) / 2.0, width: 42, height: 18)
            statusLabel.frame = NSRect(x: m + 78, y: m + (pillHeight - 18) / 2.0, width: max(0, pillWidth - 92), height: 18)
        }
        statusLabel.isHidden = !showText
        canvas.dotColor = accent
        canvas.borderColor = accent.withAlphaComponent(0.45)
        canvas.needsDisplay = true
    }

    private func positionOnActiveScreen() {
        guard let panel = panel else { return }
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        let x = visible.midX - panel.frame.width / 2.0
        let y = visible.minY + 26.0
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// Minimal Red capsule while speaking (no text clutter, zero rectangular box).
    func showListeningMinimal() {
        stopTimers()
        setLayout(pillWidth: minimalPillWidth, showText: false, accent: redAccent)
        waveform.barColor = redAccent
        waveform.reset()
        statusLabel.stringValue = ""
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()
    }

    func showListening(text: String) {
        if text.isEmpty {
            showListeningMinimal()
            return
        }
        stopTimers()
        setLayout(pillWidth: toastPillWidth, showText: true, accent: redAccent)
        statusLabel.lineBreakMode = .byTruncatingTail
        waveform.barColor = redAccent
        waveform.reset()
        statusLabel.stringValue = text
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()
    }

    func updateLiveTranscript(_ text: String, language: String) {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return }
        setLayout(pillWidth: expandedPillWidth, showText: true, accent: redAccent)
        positionOnActiveScreen()
        statusLabel.lineBreakMode = .byTruncatingHead
        let prefix = "[\(language.uppercased())] "
        let snippet = singleLine.count > 56 ? "..." + String(singleLine.suffix(53)) : singleLine
        statusLabel.stringValue = prefix + snippet
    }

    func updateAudioLevel(_ level: Float) {
        waveform.pushLevel(level)
    }

    /// Minimal pulsing Green capsule while finalizing & preparing to paste.
    func showFinalizingMinimal() {
        stopTimers()
        setLayout(pillWidth: minimalPillWidth, showText: false, accent: greenAccent)
        waveform.barColor = greenAccent
        statusLabel.stringValue = ""
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()

        pulsePhase = 0
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.045, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.pulsePhase += 0.30
            self.waveform.setPulse(self.pulsePhase)
        }
    }

    /// Brief solid Green confirmation right as text pastes, then hides automatically.
    func showPastedMinimal() {
        stopTimers()
        setLayout(pillWidth: minimalPillWidth, showText: false, accent: greenAccent)
        waveform.barColor = greenAccent
        waveform.setFullSolid()
        statusLabel.stringValue = ""
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()
        scheduleHide(after: 0.55)
    }

    /// Text status pill used only for explicit operations (e.g. downloading models, checking updates).
    func showTranscribing(text: String) {
        if text.isEmpty {
            showFinalizingMinimal()
            return
        }
        stopTimers()
        setLayout(pillWidth: toastPillWidth, showText: true, accent: greenAccent)
        statusLabel.lineBreakMode = .byTruncatingTail
        waveform.barColor = greenAccent
        statusLabel.stringValue = text
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()

        pulsePhase = 0
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.pulsePhase += 0.25
            self.waveform.setPulse(self.pulsePhase)
        }
    }

    func showSuccess(text: String) {
        stopTimers()
        setLayout(pillWidth: toastPillWidth, showText: true, accent: greenAccent)
        statusLabel.lineBreakMode = .byTruncatingTail
        waveform.barColor = greenAccent
        waveform.setFullSolid()
        statusLabel.stringValue = text
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()
        scheduleHide(after: 0.9)
    }

    func showWarning(text: String) {
        stopTimers()
        setLayout(pillWidth: max(toastPillWidth, 300), showText: true, accent: orangeAccent)
        statusLabel.lineBreakMode = .byTruncatingTail
        waveform.barColor = orangeAccent
        waveform.reset()
        statusLabel.stringValue = text
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()
        scheduleHide(after: 2.2)
    }

    func hideImmediately() {
        stopTimers()
        panel?.orderOut(nil)
    }

    private func scheduleHide(after delay: TimeInterval) {
        let item = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func stopTimers() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        pulseTimer?.invalidate()
        pulseTimer = nil
    }
}
