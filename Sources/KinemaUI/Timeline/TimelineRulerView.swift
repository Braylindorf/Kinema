// OWNER: Timeline workstream. The time ruler: timecode ticks that adapt to zoom (`RulerScale`), the In–Out
// range, markers; click or drag to move the playhead (`.scrub` while dragging, `.exact` on release),
// snapping to edits and markers.
import AppKit
import KinemaCore
import KinemaMedia

@MainActor
final class TimelineRulerView: NSView {
    weak var panel: TimelinePanelView?
    private var dragging = false
    private var labelCache: [String: NSAttributedString] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Time ruler")
    }

    convenience init() { self.init(frame: .zero) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("ruler draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
        guard let panel, let timeline = panel.drawnTimeline else { return }
        let layout = panel.layoutModel
        let rate = timeline.frameRate

        // In–Out range.
        if timeline.inPoint != nil || timeline.outPoint != nil {
            let x0 = max(layout.x(for: timeline.inPoint ?? .zero), -2)
            let x1 = min(layout.x(for: timeline.outPoint ?? timeline.duration), bounds.width + 2)
            if x1 > x0 {
                Theme.NS.inOutShade.withAlphaComponent(0.22).setFill()
                NSRect(x: x0, y: bounds.height - 10, width: x1 - x0, height: 10).fill()
                Theme.NS.inOutShade.setFill()
                if let inPoint = timeline.inPoint { NSRect(x: layout.x(for: inPoint), y: bounds.height - 10, width: 2, height: 10).fill() }
                if let outPoint = timeline.outPoint { NSRect(x: layout.x(for: outPoint) - 2, y: bounds.height - 10, width: 2, height: 10).fill() }
            }
        }

        let first = max(rate.frameIndex(at: layout.time(atX: dirtyRect.minX - 80)), 0)
        let last = max(rate.frameIndex(at: layout.time(atX: dirtyRect.maxX + 4)), first)
        let ticks = RulerScale.ticks(frames: first...last, pointsPerSecond: layout.pointsPerSecond, rate: rate)
        let scale = window?.backingScaleFactor ?? 2
        Theme.NS.muted.withAlphaComponent(0.7).setFill()
        for tick in ticks {
            let x = (layout.x(for: rate.time(ofFrame: tick.frame)) * scale).rounded() / scale
            let height: CGFloat = tick.isMajor ? 12 : 5
            NSRect(x: x, y: bounds.height - height, width: 1 / scale, height: height).fill()
        }
        for tick in ticks where tick.isMajor {
            guard let label = tick.label else { continue }
            let text = labelCache[label] ?? NSAttributedString(string: label, attributes: [.font: Theme.nsDataFont, .foregroundColor: Theme.NS.muted])
            if labelCache.count > 400 { labelCache.removeAll() }
            labelCache[label] = text
            let x = layout.x(for: rate.time(ofFrame: tick.frame))
            text.draw(at: NSPoint(x: x + 3, y: 4))
        }

        // Markers: a small flag at the top of the ruler.
        for marker in timeline.markers {
            let x = layout.x(for: marker.time)
            guard x >= -8, x <= bounds.width + 8 else { continue }
            Theme.NS.label(marker.color).setFill()
            let flag = NSBezierPath()
            flag.move(to: NSPoint(x: x - 4, y: bounds.height - 20))
            flag.line(to: NSPoint(x: x + 4, y: bounds.height - 20))
            flag.line(to: NSPoint(x: x + 4, y: bounds.height - 14))
            flag.line(to: NSPoint(x: x, y: bounds.height - 10))
            flag.line(to: NSPoint(x: x - 4, y: bounds.height - 14))
            flag.close()
            flag.fill()
            if marker.duration.ticks > 0 {
                NSRect(x: x, y: bounds.height - 14, width: layout.width(of: marker.duration), height: 3).fill()
            }
        }
        Theme.NS.line.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        labelCache.removeAll()
        needsDisplay = true
    }

    // MARK: Playhead

    override func mouseDown(with event: NSEvent) {
        dragging = true
        seek(event, access: .scrub)
    }

    override func mouseDragged(with event: NSEvent) { seek(event, access: .scrub) }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        seek(event, access: .exact)
    }

    private func seek(_ event: NSEvent, access: FrameAccess) {
        guard let panel, let timeline = panel.timeline else { return }
        let x = convert(event.locationInWindow, from: nil).x
        panel.seekFromRuler(toX: x, in: timeline, access: access)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        panel?.rulerMenu(atX: convert(event.locationInWindow, from: nil).x)
    }
}

extension TimelinePanelView {
    /// Moves the playhead to the frame at clip-area `x`, snapping (Core's `snap`) to edits, markers,
    /// In/Out and the selected clips' keyframes within the snap distance when snapping is on.
    func seekFromRuler(toX x: CGFloat, in timeline: Timeline, access: FrameAccess) {
        let time = snapped(timeline.frameRate.floor(max(layoutModel.time(atX: x), .zero)), in: timeline, playhead: false)
        session.program.seek(to: time, access: access)
        // The engine reports the new time on its own thread; show it now so the playhead follows the hand.
        updatePlayhead()
        headerCorner.showTime(session.program.currentTime)
    }
}
