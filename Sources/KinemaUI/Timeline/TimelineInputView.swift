// OWNER: Timeline workstream. The transparent layer over the Metal clip area that takes the mouse, the
// trackpad, the keyboard and drops, and hands them to the panel (which owns the gesture state). It also
// sets the cursor for what is under the pointer and the current tool.
import AppKit
import KinemaCore

@MainActor
final class TimelineInputView: NSView {
    weak var panel: TimelinePanelView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL] + KinemaPasteboard.allTypes)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Sequence tracks")
    }

    convenience init() { self.init(frame: .zero) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseDown(with event: NSEvent) { panel?.inputMouseDown(at: point(event), event: event) }
    override func mouseDragged(with event: NSEvent) { panel?.inputMouseDragged(to: point(event), event: event) }
    override func mouseUp(with event: NSEvent) { panel?.inputMouseUp(at: point(event), event: event) }

    override func mouseMoved(with event: NSEvent) {
        let p = point(event)
        panel?.inputMouseMoved(to: p, event: event)
        updateCursor(at: p)
    }

    override func mouseExited(with event: NSEvent) { panel?.inputMouseExited() }
    override func cursorUpdate(with event: NSEvent) { updateCursor(at: point(event)) }
    override func scrollWheel(with event: NSEvent) { panel?.inputScroll(event, at: point(event)) }
    override func magnify(with event: NSEvent) { panel?.inputMagnify(event, at: point(event)) }
    override func keyDown(with event: NSEvent) { if panel?.handleKey(event) != true { super.keyDown(with: event) } }
    override func cancelOperation(_ sender: Any?) { panel?.cancelGesture() }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let panel else { return nil }
        return panel.contextMenu(at: point(event))
    }

    func updateCursor(at point: CGPoint) {
        guard let panel, panel.gesture == nil else { return }
        cursor(at: point, panel: panel).set()
    }

    private func cursor(at point: CGPoint, panel: TimelinePanelView) -> NSCursor {
        switch panel.session.tool {
        case .hand: return .openHand
        case .zoom: return NSEvent.modifierFlags.contains(.option) ? .zoomOut : .zoomIn
        case .razor, .pen: return .crosshair
        case .slip, .slide: return .resizeLeftRight
        case .rippleEdit, .rollingEdit: return .columnResize
        default: break
        }
        switch panel.hitTester()?.hit(point) {
        case .clip(_, _, .head)?: return .columnResize(directions: .right)
        case .clip(_, _, .tail)?: return .columnResize(directions: .left)
        case .clip(_, _, .fadeIn)?, .clip(_, _, .fadeOut)?: return .pointingHand
        case .clip(_, _, .rubberBand(let keyframe))?: return keyframe != nil ? .pointingHand : .arrow
        case .transition(_, _, .head)?, .transition(_, _, .tail)?: return .columnResize
        case .divider?: return .rowResize
        default: return .arrow
        }
    }

    // MARK: Drops

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let panel else { return [] }
        return panel.dropUpdated(sender.draggingPasteboard, at: convert(sender.draggingLocation, from: nil),
                                 modifiers: NSEvent.modifierFlags)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { panel?.dropEnded() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let panel else { return false }
        return panel.performDrop(sender.draggingPasteboard, at: convert(sender.draggingLocation, from: nil), modifiers: NSEvent.modifierFlags)
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { panel?.dropEnded() }
}

/// The small readout near the pointer while trimming, slipping, sliding or moving: the change and the
/// new duration, in timecode. Drawn inside the timeline's own Metal frame (`TimelineSceneBuilder.drawHUD`),
/// which redraws on every mouse move of a gesture anyway: a separate view would add a layer to re-render
/// and a text layout per move. This holds what it shows.
@MainActor
final class TimelineHUD {
    /// What the frame draws: the text and the box, in clip-area points.
    struct Shown: Equatable {
        var text: String
        var frame: CGRect
    }

    var text = "" { didSet { if text != oldValue { onChange() } } }
    /// In the panel's coordinates.
    var frame: CGRect = .zero { didSet { if frame != oldValue { onChange() } } }
    var isHidden = true { didSet { if isHidden != oldValue { onChange() } } }
    var onChange: () -> Void = {}

    /// Sizes by the text's shape: the digits are monospaced, so "+00:00:01:12" and "+00:00:02:05" measure the
    /// same and a drag measures text only when its shape changes, not on every mouse move.
    private var measured: [String: NSSize] = [:]

    var fittingSize: NSSize {
        let shape = String(text.map { $0.isNumber ? "0" : $0 })
        if let size = measured[shape] { return size }
        let size = (text as NSString).size(withAttributes: [.font: Theme.nsDataFont])
        let fitted = NSSize(width: ceil(size.width) + Theme.space2 * 2, height: ceil(size.height) + Theme.space1 * 2)
        if measured.count > 64 { measured.removeAll() }
        measured[shape] = fitted
        return fitted
    }
}
