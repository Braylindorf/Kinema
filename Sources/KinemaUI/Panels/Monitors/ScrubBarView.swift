// OWNER: App workstream (W7). A monitor's scrub bar: the span of the sequence (or source), its In-to-Out
// range, markers, and the playhead. AppKit: the playhead is a layer moved per frame without redrawing the
// bar; the bar redraws only when the marks, markers or length change.
import AppKit
import KinemaCore

@MainActor
final class ScrubBarView: NSView {
    struct Content: Equatable {
        var duration: MediaTime = .zero
        var rate: FrameRate = .fps30
        var inPoint: MediaTime?
        var outPoint: MediaTime?
        var markers: [Marker] = []
    }

    var content = Content() { didSet { if content != oldValue { needsDisplay = true; placePlayhead() } } }
    var time: MediaTime = .zero { didSet { if time != oldValue { placePlayhead() } } }
    var showsPlayhead = true { didSet { playhead.isHidden = !showsPlayhead } }
    /// Seeks (`.scrub` while dragging, `.exact` on release).
    var onSeek: ((MediaTime, Bool) -> Void)?

    private let playhead = CALayer()
    private let inset: CGFloat = Theme.space3

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        playhead.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
        playhead.cornerRadius = 1
        layer?.addSublayer(playhead)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Playhead position")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ScrubBarView is created in code") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private var span: CGFloat { max(bounds.width - inset * 2, 1) }

    func x(for time: MediaTime) -> CGFloat {
        guard content.duration.ticks > 0 else { return inset }
        return inset + CGFloat(Double(time.ticks) / Double(content.duration.ticks)) * span
    }

    func time(forX x: CGFloat) -> MediaTime {
        guard content.duration.ticks > 0 else { return .zero }
        let fraction = min(max((x - inset) / span, 0), 1)
        let raw = MediaTime(ticks: Int64(Double(content.duration.ticks) * Double(fraction)))
        return content.rate.floor(raw)
    }

    override func layout() { BenchProbe.measure("scrub bar layout") { layoutContents() } }

    private func layoutContents() {
        super.layout()
        placePlayhead()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        placePlayhead()
    }

    private func placePlayhead() {
        playhead.backgroundColor = Theme.NS.playhead.cgColor(in: effectiveAppearance)
        playhead.frame = CGRect(x: (x(for: time) - 1).rounded(), y: 3, width: 2, height: bounds.height - 6)
        setAccessibilityValue(Timecode.string(for: time, rate: content.rate))
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("scrub bar draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        let mid = bounds.midY
        let track = CGRect(x: inset, y: mid - 2, width: span, height: 4)
        Theme.MonitorNS.track.setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        // In to Out.
        let a = content.inPoint ?? .zero
        let b = content.outPoint ?? content.duration
        if content.inPoint != nil || content.outPoint != nil, b > a {
            let range = CGRect(x: x(for: a), y: mid - 4, width: max(x(for: b) - x(for: a), 1), height: 8)
            Theme.MonitorNS.markedRange.setFill()
            NSBezierPath(roundedRect: range, xRadius: 2, yRadius: 2).fill()
            Theme.NS.fg.withAlphaComponent(0.7).setFill()
            if content.inPoint != nil { CGRect(x: range.minX, y: mid - 6, width: 1.5, height: 12).fill() }
            if content.outPoint != nil { CGRect(x: range.maxX - 1.5, y: mid - 6, width: 1.5, height: 12).fill() }
        }
        // Markers: small flags above the track in their label colours.
        for marker in content.markers {
            let mx = x(for: marker.time)
            Theme.NS.label(marker.color).setFill()
            let path = NSBezierPath()
            path.move(to: CGPoint(x: mx - 4, y: 2))
            path.line(to: CGPoint(x: mx + 4, y: 2))
            path.line(to: CGPoint(x: mx + 4, y: 7))
            path.line(to: CGPoint(x: mx, y: 10))
            path.line(to: CGPoint(x: mx - 4, y: 7))
            path.close()
            path.fill()
        }
    }

    // MARK: Input

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // A click on a marker goes to it exactly.
        if let marker = content.markers.first(where: { abs(x(for: $0.time) - point.x) <= 5 && point.y < 12 }) {
            onSeek?(marker.time, false)
            return
        }
        onSeek?(time(forX: point.x), true)
    }

    override func mouseDragged(with event: NSEvent) {
        onSeek?(time(forX: convert(event.locationInWindow, from: nil).x), true)
    }

    override func mouseUp(with event: NSEvent) {
        onSeek?(time(forX: convert(event.locationInWindow, from: nil).x), false)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}
