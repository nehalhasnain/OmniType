import Cocoa

final class WaveformView: NSView {
    private let barCount = 7
    private var levels: [CGFloat] = Array(repeating: 0.18, count: 7)
    var barColor: NSColor = NSColor(calibratedRed: 0.98, green: 0.36, blue: 0.36, alpha: 1.0)

    func pushLevel(_ normalized: Float) {
        let clamped = max(0.14, min(1.0, CGFloat(normalized)))
        let weights: [CGFloat] = [0.45, 0.72, 0.92, 1.0, 0.88, 0.68, 0.42]
        for i in 0..<barCount {
            let jitter = CGFloat.random(in: 0.82...1.18)
            let target = max(0.14, min(1.0, clamped * weights[i] * jitter))
            levels[i] = levels[i] * 0.35 + target * 0.65
        }
        needsDisplay = true
    }

    func setPulse(_ phase: CGFloat) {
        for i in 0..<barCount {
            let v = 0.25 + 0.35 * (0.5 + 0.5 * sin(phase + CGFloat(i) * 0.65))
            levels[i] = v
        }
        needsDisplay = true
    }

    func reset() {
        levels = Array(repeating: 0.18, count: barCount)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let barWidth: CGFloat = 3.0
        let gap: CGFloat = 3.0
        let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * gap
        let startX = (bounds.width - totalWidth) / 2.0
        let maxHeight = bounds.height - 4.0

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

final class FloatingHUD {
    private var panel: NSPanel?
    private let waveform = WaveformView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let dotView = NSView()
    private var hideWorkItem: DispatchWorkItem?
    private var pulseTimer: Timer?
    private var pulsePhase: CGFloat = 0

    init() {
        setupPanel()
    }

    private func setupPanel() {
        let width: CGFloat = 250
        let height: CGFloat = 40

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .statusBar
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.hidesOnDeactivate = false

        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.material = .hudWindow
        container.blendingMode = .behindWindow
        container.state = .active
        container.appearance = NSAppearance(named: .darkAqua)
        container.wantsLayer = true
        container.layer?.cornerRadius = height / 2.0
        container.layer?.masksToBounds = true
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        container.layer?.borderWidth = 1.0

        dotView.frame = NSRect(x: 15, y: 15, width: 10, height: 10)
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 5.0
        dotView.layer?.backgroundColor = NSColor.systemRed.cgColor
        container.addSubview(dotView)

        waveform.frame = NSRect(x: 32, y: 9, width: 42, height: 22)
        container.addSubview(waveform)

        statusLabel.frame = NSRect(x: 80, y: 10, width: width - 92, height: 20)
        statusLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        statusLabel.lineBreakMode = .byTruncatingTail
        container.addSubview(statusLabel)

        p.contentView = container
        self.panel = p
    }

    private func positionOnActiveScreen() {
        guard let panel = panel else { return }
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        let x = visible.midX - panel.frame.width / 2.0
        let y = visible.minY + 34.0
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func showListening(text: String) {
        stopTimers()
        dotView.layer?.backgroundColor = NSColor.systemRed.cgColor
        waveform.barColor = NSColor(calibratedRed: 1.0, green: 0.38, blue: 0.38, alpha: 1.0)
        waveform.reset()
        statusLabel.stringValue = text
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()
    }

    func updateAudioLevel(_ level: Float) {
        waveform.pushLevel(level)
    }

    func showTranscribing(text: String = "Transcribing...") {
        stopTimers()
        dotView.layer?.backgroundColor = NSColor.systemBlue.cgColor
        waveform.barColor = NSColor(calibratedRed: 0.42, green: 0.72, blue: 1.0, alpha: 1.0)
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
        dotView.layer?.backgroundColor = NSColor.systemGreen.cgColor
        waveform.barColor = NSColor.systemGreen
        waveform.reset()
        statusLabel.stringValue = text
        positionOnActiveScreen()
        panel?.alphaValue = 1.0
        panel?.orderFrontRegardless()
        scheduleHide(after: 0.85)
    }

    func showWarning(text: String) {
        stopTimers()
        dotView.layer?.backgroundColor = NSColor.systemOrange.cgColor
        waveform.barColor = NSColor.systemOrange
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
