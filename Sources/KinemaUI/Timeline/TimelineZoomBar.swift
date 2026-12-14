// OWNER: Timeline workstream. The zoom and scroll bar under the tracks: the whole sequence end to end, the
// visible part as a thumb. Drag the thumb to scroll, drag either end of it to zoom, double-click to fit.
import AppKit
import KinemaCore

@MainActor
final class TimelineZoomBar: NSView {
    weak var panel: TimelinePanelView?
    private enum Drag { case scroll(grab: CGFloat, start: MediaTime), head, tail }
    private var drag: Drag?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    convenience init() { self.init(frame: .zero) }

    /// The full span the bar represents: the sequence, or what is visible if that reaches further.
    private var span: (total: Double, start: Double, end: Double)? {
        guard let panel, panel.drawnTimeline != nil else { return nil }
        let visible = panel.layoutModel.visibleRange
        let total = max(panel.drawnTimeline?.duration.seconds ?? 0, visible.end.seconds, 1)
        return (total, visible.start.seconds, visible.end.seconds)
    }

    var thumbRect: CGRect {
        guard let span else { return .zero }
        let inset: CGFloat = 4
        let width = bounds.width - inset * 2
        let x0 = inset + CGFloat(span.start / span.total) * width
        let x1 = inset + CGFloat(span.end / span.total) * width
        return CGRect(x: x0, y: 4, width: max(x1 - x0, 12), height: bounds.height - 8)
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("zoom bar draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
        Theme.NS.line.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        guard span != nil else { return }
        let thumb = thumbRect
        Theme.NS.lineStrong.setFill()
        NSBezierPath(roundedRect: thumb, xRadius: thumb.height / 2, yRadius: thumb.height / 2).fill()
        Theme.NS.muted.setFill()
        for x in [thumb.minX + 4, thumb.maxX - 6] {
            NSBezierPath(roundedRect: NSRect(x: x, y: thumb.minY + 2, width: 2, height: thumb.height - 4), xRadius: 1, yRadius: 1).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel, let span else { return }
        let p = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 { panel.zoomToFit(); return }
        let thumb = thumbRect
        if abs(p.x - thumb.minX) <= 6 { drag = .head }
        else if abs(p.x - thumb.maxX) <= 6 { drag = .tail }
        else if thumb.contains(p) { drag = .scroll(grab: p.x, start: panel.startTime) }
        else {
            // Click outside the thumb: centre the view there.
            let fraction = Double((p.x - 4) / max(bounds.width - 8, 1))
            let visible = span.end - span.start
            panel.scroll(toStart: MediaTime(seconds: max(fraction * span.total - visible / 2, 0)))
            drag = .scroll(grab: p.x, start: panel.startTime)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panel, let span, let drag else { return }
        let p = convert(event.locationInWindow, from: nil)
        let secondsPerPoint = span.total / Double(max(bounds.width - 8, 1))
        let areaWidth = Double(panel.clipAreaFrame.width)
        switch drag {
        case .scroll(let grab, let start):
            panel.scroll(toStart: start + MediaTime(seconds: Double(p.x - grab) * secondsPerPoint))
        case .head:
            let newStart = max(Double(p.x - 4) * secondsPerPoint, 0)
            let visible = max(span.end - newStart, 0.01)
            panel.setZoom(pointsPerSecond: areaWidth / visible, start: MediaTime(seconds: newStart))
        case .tail:
            let newEnd = Double(p.x - 4) * secondsPerPoint
            let visible = max(newEnd - span.start, 0.01)
            panel.setZoom(pointsPerSecond: areaWidth / visible, start: MediaTime(seconds: span.start))
        }
    }

    override func mouseUp(with event: NSEvent) { drag = nil }
}

extension TimelinePanelView {
    /// Sets zoom and left edge together (the zoom bar's ends).
    func setZoom(pointsPerSecond newValue: Double, start: MediaTime) {
        let limit = TimelineLayout.maxPointsPerSecond(for: rate)
        zoom(to: min(max(newValue, TimelineLayout.minPointsPerSecond), limit), aboutX: 0)
        scroll(toStart: start)
    }
}
