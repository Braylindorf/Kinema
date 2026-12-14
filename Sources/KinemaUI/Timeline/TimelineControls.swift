// OWNER: Timeline workstream. The small AppKit controls the panel's chrome is made of: an SF Symbol icon
// button (Aurora: tints on hover and when on, shrinks to 90% while pressed — not under reduced motion —
// shows the keyboard focus ring, and says what it does in its tooltip), the tools palette, and the corner
// above the track headers (playhead timecode, snapping, linked selection).
import AppKit
import KinemaCore

@MainActor
final class TimelineIconButton: NSButton {
    var isOn = false { didSet { if isOn != oldValue { updateAppearance() } } }
    /// The tint when on (accent by default; mute and solo use their own).
    var onColor: NSColor = Theme.NS.accent { didSet { updateAppearance() } }
    var symbolOn: String?
    var symbolOff: String
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(symbol: String, symbolOn: String? = nil, help: String, size: CGFloat = 22, pointSize: CGFloat = 12) {
        symbolOff = symbol
        self.symbolOn = symbolOn
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        isBordered = false
        bezelStyle = .shadowlessSquare
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        setButtonType(.momentaryChange)
        toolTip = help
        setAccessibilityLabel(help)
        focusRingType = .default
        wantsLayer = true
        layer?.cornerRadius = Theme.radiusSmall
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall).fill() }

    func updateAppearance() {
        let name = isOn ? (symbolOn ?? symbolOff) : symbolOff
        image = NSImage(systemSymbolName: name, accessibilityDescription: toolTip)
        contentTintColor = isEnabled ? (isOn ? onColor : Theme.NS.muted) : Theme.NS.muted.withAlphaComponent(0.5)
        let appearance = effectiveAppearance
        let fill: NSColor? = isOn ? onColor.withAlphaComponent(0.18) : hovering && isEnabled ? Theme.NS.fg.withAlphaComponent(0.06) : nil
        layer?.backgroundColor = fill?.cgColor(in: appearance)
        setAccessibilityValue(isOn ? "on" : "off")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; updateAppearance() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateAppearance() }

    override func mouseDown(with event: NSEvent) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduceMotion, isEnabled, let layer {
            layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer.position = CGPoint(x: frame.midX, y: frame.midY)
            layer.setAffineTransform(CGAffineTransform(scaleX: 0.9, y: 0.9))
        }
        super.mouseDown(with: event)
        layer?.setAffineTransform(.identity)
    }
}

// MARK: - Tools palette

@MainActor
final class TimelineToolsPalette: NSView {
    weak var panel: TimelinePanelView?
    let session: EditorSession
    private(set) var buttons: [EditTool: TimelineIconButton] = [:]

    static let tools: [(EditTool, String, String, String)] = [
        (.selection, "cursorarrow", "Selection Tool", "V"),
        (.trackSelectForward, "arrow.forward.to.line", "Track Select Forward Tool", "A"),
        (.rippleEdit, "arrow.right.to.line.compact", "Ripple Edit Tool", "B"),
        (.rollingEdit, "arrow.left.and.line.vertical.and.arrow.right", "Rolling Edit Tool", "N"),
        (.rateStretch, "speedometer", "Rate Stretch Tool", "R"),
        (.razor, "scissors", "Razor Tool", "C"),
        (.slip, "arrow.left.arrow.right.square", "Slip Tool", "Y"),
        (.slide, "arrow.left.and.right.righttriangle.left.righttriangle.right", "Slide Tool", "U"),
        (.pen, "pencil.tip", "Pen Tool", "P"),
        (.hand, "hand.raised", "Hand Tool", "H"),
        (.zoom, "magnifyingglass", "Zoom Tool", "Z"),
        (.text, "character.cursor.ibeam", "Type Tool", "T"),
    ]

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        for (tool, symbol, name, key) in Self.tools {
            let button = TimelineIconButton(symbol: symbol, help: "\(name) (\(key))", size: 28, pointSize: 13)
            button.target = self
            button.action = #selector(choose(_:))
            button.tag = EditTool.allCases.firstIndex(of: tool) ?? 0
            addSubview(button)
            buttons[tool] = button
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Timeline tools")
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        var y = Theme.Timeline.rulerHeight + Theme.space1
        for (tool, _, _, _) in Self.tools {
            buttons[tool]?.frame = CGRect(x: (bounds.width - 28) / 2, y: y, width: 28, height: 28)
            y += 28 + 2
        }
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("tools palette draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
        Theme.NS.line.setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    @objc private func choose(_ sender: NSButton) {
        session.tool = EditTool.allCases[sender.tag]
        panel?.toolDidChange()
    }

    func refresh() {
        for (tool, button) in buttons where button.isOn != (session.tool == tool) { button.isOn = session.tool == tool }
    }
}

// MARK: - Header corner

@MainActor
final class TimelineHeaderCorner: NSView {
    weak var panel: TimelinePanelView?
    let session: EditorSession
    private let readout = CATextLayer()
    let snapButton = TimelineIconButton(symbol: "arrow.right.and.line.vertical.and.arrow.left", help: "Snap in Timeline (S)")
    let linkButton = TimelineIconButton(symbol: "link", help: "Linked Selection")
    private var shownFrame: Int?

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        readout.contentsScale = 2
        readout.font = Theme.nsReadoutFont
        readout.fontSize = 15
        readout.alignmentMode = .left
        layer?.addSublayer(readout)
        snapButton.target = self
        snapButton.action = #selector(toggleSnap)
        linkButton.target = self
        linkButton.action = #selector(toggleLink)
        addSubview(snapButton)
        addSubview(linkButton)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        readout.frame = CGRect(x: Theme.space2, y: (bounds.height - 20) / 2, width: bounds.width - 70, height: 20)
        CATransaction.commit()
        linkButton.frame = CGRect(x: bounds.width - 26 - Theme.space1, y: (bounds.height - 22) / 2, width: 22, height: 22)
        snapButton.frame = CGRect(x: linkButton.frame.minX - 24, y: (bounds.height - 22) / 2, width: 22, height: 22)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        readout.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("timeline header corner draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
        Theme.NS.line.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        shownFrame = nil
        showTime(session.program.currentTime)
    }

    /// Shows the playhead's timecode. Called every frame during playback: only a layer's string changes.
    func showTime(_ time: MediaTime) {
        let rate = session.timeline?.frameRate ?? .fps30
        let frame = rate.frameIndex(at: time)
        guard frame != shownFrame else { return }
        shownFrame = frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        readout.foregroundColor = Theme.NS.accent.cgColor(in: effectiveAppearance)
        readout.string = session.timeline == nil ? "" : Timecode.string(forFrame: frame, rate: rate)
        CATransaction.commit()
        setAccessibilityValue(readout.string as? String)
    }

    func refresh() {
        if snapButton.isOn != session.isSnappingEnabled { snapButton.isOn = session.isSnappingEnabled }
        if linkButton.isOn != session.isLinkedSelectionEnabled { linkButton.isOn = session.isLinkedSelectionEnabled }
        // The readout redraws only when the frame it shows changes (`showTime` checks), or the rate does.
        let rate = panel?.drawnTimeline?.frameRate
        if rate != shownRate { shownRate = rate; shownFrame = nil }
        showTime(session.program.currentTime)
    }
    private var shownRate: FrameRate?

    @objc private func toggleSnap() { session.isSnappingEnabled.toggle(); refresh() }
    @objc private func toggleLink() { session.isLinkedSelectionEnabled.toggle(); refresh() }

    /// The readout's current text (tests, snapshots).
    var readoutText: String { readout.string as? String ?? "" }

    /// Draws the readout into a snapshot context (its layer isn't captured by `cacheDisplay`).
    func drawReadout(in context: CGContext, origin: CGPoint) {
        context.saveGState()
        context.translateBy(x: origin.x + readout.frame.minX, y: origin.y + readout.frame.minY)
        readout.render(in: context)
        context.restoreGState()
    }
}
