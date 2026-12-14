// OWNER: App workstream (W7). Drawn over a monitor's picture: safe margins, and in the program monitor the
// selected clip's bounding box with handles to move, scale (⇧ proportional), rotate (⇧ 15° steps) and move
// the anchor. Each drag previews through the session's interactive edit and records one undo step; values
// that are animated get a keyframe at the playhead (as Premiere does). Titles' text is edited in place
// (double-click, or click with the Type tool). In the source monitor, dragging the picture drags the clip.
import AppKit
import KinemaCore
import KinemaRender

@MainActor
final class MonitorOverlayView: NSView, NSTextViewDelegate, NSDraggingSource {
    let session: EditorSession
    let target: MonitorTarget
    let state: WorkspaceState
    weak var viewer: ViewerView?

    private var drag: (handle: ClipGeometry.Handle, start: CGPoint, pose: ClipPose, clipID: UUID, change: InteractiveChange)?
    private var editor: NSTextView?
    private var editing: (clipID: UUID, layerID: UUID)?
    private var sourceDragStart: CGPoint?

    init(session: EditorSession, target: MonitorTarget, state: WorkspaceState) {
        self.session = session
        self.target = target
        self.state = state
        super.init(frame: .zero)
        registerDrops()
    }

    /// True while something droppable hovers over the picture (draws an accent outline).
    var isDropTarget = false { didSet { if isDropTarget != oldValue { needsDisplay = true } } }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("MonitorOverlayView is created in code") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    private var frameSize: PixelSize {
        target == .program ? (session.timeline?.settings.size ?? .hd1080)
            : (session.sourceAssetID.flatMap { session.project.asset($0) }?.info.video?.displaySize ?? .hd1080)
    }

    /// The picture's rectangle in this view.
    private var pictureRect: CGRect {
        guard let viewer else { return .zero }
        return viewer.convert(viewer.pictureRect, to: self)
    }

    private func viewPoint(_ p: CGPoint) -> CGPoint {
        let rect = pictureRect, f = frameSize
        return CGPoint(x: rect.minX + p.x / Double(f.width) * rect.width, y: rect.minY + p.y / Double(f.height) * rect.height)
    }

    private func framePoint(_ v: CGPoint) -> CGPoint {
        let rect = pictureRect, f = frameSize
        guard rect.width > 0, rect.height > 0 else { return .zero }
        return CGPoint(x: (v.x - rect.minX) / rect.width * Double(f.width), y: (v.y - rect.minY) / rect.height * Double(f.height))
    }

    /// Frame pixels per view point.
    private var pixelsPerPoint: Double {
        let rect = pictureRect
        return rect.width > 0 ? Double(frameSize.width) / rect.width : 1
    }

    /// The selected video clip showing at the playhead, its pose there, and its source size.
    private func activeClip() -> (clip: Clip, pose: ClipPose, source: PixelSize)? {
        guard target == .program, let timeline = session.timeline, !session.selectedClipIDs.isEmpty else { return nil }
        let time = session.program.currentTime
        for track in timeline.videoTracks.reversed() {
            guard let clip = track.clip(at: time), session.selectedClipIDs.contains(clip.id) else { continue }
            if case .adjustment = clip.content { continue }
            let source = SessionCommands(session).pictureSize(of: clip, frame: timeline.settings.size)
            return (clip, ClipPose(clip, sourceTime: clip.sourceTime(at: time)), source)
        }
        return nil
    }

    // MARK: Drawing

    /// What the overlay draws, in frame pixels: computed outside drawing (AppKit redraws a view whenever an
    /// `@Observable` value read in `draw(_:)` changes, and the session changes on every drag or scrub
    /// preview), and compared, so a preview that leaves the box where it was draws nothing.
    struct DrawnFacts: Equatable {
        var frame: PixelSize
        var safeMargins: Bool
        /// The selected clip's outline corners, handle centres and anchor (nil when no box shows).
        var corners: [CGPoint]?
        var handles: [CGPoint] = []
        var anchor: CGPoint = .zero
    }
    private(set) var drawn: DrawnFacts?

    /// Brings the drawing up to date with the session; redraws only when what it shows changed (`force`:
    /// the picture's place in the view changed too).
    func refresh(force: Bool = false) {
        let frame = frameSize
        var facts = DrawnFacts(frame: frame, safeMargins: target == .program && state.showsSafeMargins)
        if editing == nil, session.tool == .selection || session.tool == .text, let active = activeClip() {
            facts.corners = ClipGeometry.corners(pose: active.pose, source: active.source, frame: frame)
            var handles: [ClipGeometry.Handle] = (0..<4).map { .corner($0) }
            handles += (0..<4).map { .edge($0) }
            facts.handles = handles.compactMap { handle in
                ClipGeometry.handleUV(handle, pose: active.pose).map { ClipGeometry.framePoint($0, pose: active.pose, source: active.source, frame: frame) }
            }
            facts.anchor = ClipGeometry.anchorPoint(pose: active.pose, frame: frame)
        }
        guard force || facts != drawn else { return }
        drawn = facts
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("monitor overlay draw") { drawContents(dirtyRect) } }

    /// A frame point in this view, for drawing (from the drawn facts' frame size, not the session's).
    private func drawnPoint(_ p: CGPoint, frame f: PixelSize, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + p.x / Double(f.width) * rect.width, y: rect.minY + p.y / Double(f.height) * rect.height)
    }

    private func drawContents(_ dirtyRect: NSRect) {
        if isDropTarget {
            Theme.NS.accent.setStroke()
            let outline = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            outline.lineWidth = 2
            outline.stroke()
        }
        let rect = pictureRect
        guard rect.width > 0, let drawn else { return }
        let f = drawn.frame
        let viewPoint = { (p: CGPoint) in self.drawnPoint(p, frame: f, in: rect) }
        if drawn.safeMargins {
            let areas = ClipGeometry.safeAreas(frame: f)
            for area in [areas.action, areas.title] {
                let a = viewPoint(area.origin), b = viewPoint(CGPoint(x: area.maxX, y: area.maxY))
                let box = NSRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).insetBy(dx: 0.5, dy: 0.5)
                Theme.MonitorNS.safeMarginHalo.setStroke()
                let halo = NSBezierPath(rect: box.insetBy(dx: -1, dy: -1))
                halo.lineWidth = 1
                halo.stroke()
                Theme.MonitorNS.safeMargin.setStroke()
                NSBezierPath(rect: box).stroke()
            }
        }
        guard editing == nil, let framed = drawn.corners, framed.count == 4 else { return }
        let corners = framed.map(viewPoint)
        let outline = NSBezierPath()
        outline.move(to: corners[0])
        for corner in corners.dropFirst() { outline.line(to: corner) }
        outline.close()
        outline.lineWidth = 1
        Theme.MonitorNS.handle.setStroke()
        outline.stroke()
        for handle in drawn.handles {
            let p = viewPoint(handle)
            let square = NSRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
            Theme.MonitorNS.handleFill.setFill()
            square.fill()
            Theme.MonitorNS.handle.setStroke()
            NSBezierPath(rect: square.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        // The anchor: a small crosshair in a circle.
        let a = viewPoint(drawn.anchor)
        let ring = NSBezierPath(ovalIn: NSRect(x: a.x - 5, y: a.y - 5, width: 10, height: 10))
        ring.lineWidth = 1
        Theme.MonitorNS.handle.setStroke()
        ring.stroke()
        let cross = NSBezierPath()
        cross.move(to: CGPoint(x: a.x - 8, y: a.y)); cross.line(to: CGPoint(x: a.x + 8, y: a.y))
        cross.move(to: CGPoint(x: a.x, y: a.y - 8)); cross.line(to: CGPoint(x: a.x, y: a.y + 8))
        cross.stroke()
    }

    // MARK: Mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let clicks reach the title editor while it's open.
        if let editor, editor.frame.contains(convert(point, from: superview)) { return editor }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        state.focusedPanel = target == .program ? .program : .source
        state.activeMonitor = target
        let point = convert(event.locationInWindow, from: nil)
        if editor != nil { endEditing(commit: true) }
        if target == .source {
            sourceDragStart = point
            return
        }
        let p = framePoint(point)
        if session.tool == .text {
            beginNewTitle(at: p)
            return
        }
        if event.clickCount == 2, beginEditingTitle(at: p) { return }
        guard let active = activeClip() else {
            selectClip(at: p)
            return
        }
        let tolerance = 7 * pixelsPerPoint
        guard let handle = ClipGeometry.hit(p, pose: active.pose, source: active.source, frame: frameSize, tolerance: tolerance) else {
            selectClip(at: p)
            return
        }
        guard let change = InteractiveChange(session) else { return }
        drag = (handle, p, active.pose, active.clip.id, change)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if target == .source {
            if let start = sourceDragStart, hypot(point.x - start.x, point.y - start.y) > 4 { beginSourceDrag(event) }
            return
        }
        guard let drag, let active = activeClip() else { return }
        let pose = ClipGeometry.drag(drag.handle, from: drag.start, to: framePoint(point), pose: drag.pose, source: active.source,
                                     frame: frameSize, proportional: event.modifierFlags.contains(.shift))
        let time = session.program.currentTime
        let id = drag.clipID
        drag.change.update { timeline in Self.apply(pose, changed: drag.handle, to: id, at: time, in: &timeline) }
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        sourceDragStart = nil
        guard let drag else { return }
        self.drag = nil
        let name: String = switch drag.handle {
        case .body: "Move"
        case .anchor: "Move Anchor Point"
        case .rotate: "Rotate"
        case .corner, .edge: "Scale"
        }
        drag.change.commit(name)
        refresh(force: true)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let drag {
            drag.change.cancel()
            self.drag = nil
            refresh(force: true)
            return
        }
        super.keyDown(with: event)
    }

    /// Writes the dragged values into the clip at `time` (a keyframe there when animated).
    static func apply(_ pose: ClipPose, changed handle: ClipGeometry.Handle, to id: UUID, at time: MediaTime, in timeline: inout Timeline) {
        timeline.updateClip(id) { clip in
            let source = clip.sourceTime(at: time)
            switch handle {
            case .body:
                clip.transform.position.set(.point(pose.position.x, pose.position.y), at: source)
            case .anchor:
                clip.transform.anchor.set(.point(pose.anchor.x, pose.anchor.y), at: source)
                clip.transform.position.set(.point(pose.position.x, pose.position.y), at: source)
            case .rotate:
                clip.transform.rotation.set(.number(pose.rotation), at: source)
            case .corner, .edge:
                clip.transform.scale.set(.point(pose.scale.x, pose.scale.y), at: source)
            }
        }
    }

    /// A click on the picture selects the topmost clip under it (an empty spot deselects).
    private func selectClip(at p: CGPoint) {
        guard let timeline = session.timeline else { return }
        let time = session.program.currentTime
        for track in timeline.videoTracks.reversed() where track.isEnabled {
            guard let clip = track.clip(at: time), clip.isEnabled else { continue }
            if case .adjustment = clip.content { continue }
            let source = SessionCommands(session).pictureSize(of: clip, frame: timeline.settings.size)
            let pose = ClipPose(clip, sourceTime: clip.sourceTime(at: time))
            if ClipGeometry.hit(p, pose: pose, source: source, frame: frameSize, tolerance: 0) == .body {
                session.selectedClipIDs = SessionCommands(session).expandLinks([clip.id])
                refresh(force: true)
                return
            }
        }
        session.selectedClipIDs = []
        refresh(force: true)
    }

    // MARK: Titles in place

    private func beginNewTitle(at p: CGPoint) {
        let f = frameSize
        let position = CurvePoint(x: min(max(p.x / Double(f.width), 0), 1), y: min(max(p.y / Double(f.height), 0), 1))
        guard let id = SessionCommands(session).newTitle(text: "Title", at: position, duration: AppSettings.shared.stillDuration) else { return }
        session.tool = .selection
        DispatchQueue.main.async { [weak self] in
            guard let self, let clip = self.session.timeline?.clip(id), case .title(let doc) = clip.content, let layer = doc.layers.first else { return }
            self.openEditor(clipID: id, layer: layer, clip: clip, selectAll: true)
        }
    }

    /// Opens the text editor over the title text layer under `p`. Returns whether there was one.
    private func beginEditingTitle(at p: CGPoint) -> Bool {
        guard let timeline = session.timeline else { return false }
        let time = session.program.currentTime
        for track in timeline.videoTracks.reversed() {
            guard let clip = track.clip(at: time), case .title(let document) = clip.content else { continue }
            let pose = ClipPose(clip, sourceTime: clip.sourceTime(at: time))
            guard let uv = ClipGeometry.sourcePoint(p, pose: pose, source: timeline.settings.size, frame: frameSize) else { continue }
            for layer in document.layers.reversed() {
                guard case .text = layer.kind, TitleLayout.bounds(of: layer, frameSize: timeline.settings.size).insetBy(dx: -0.01, dy: -0.01).contains(uv) else { continue }
                session.selectedClipIDs = [clip.id]
                openEditor(clipID: clip.id, layer: layer, clip: clip, selectAll: false)
                return true
            }
        }
        return false
    }

    private func openEditor(clipID: UUID, layer: TitleLayer, clip: Clip, selectAll: Bool) {
        guard case .text(let string) = layer.kind, let timeline = session.timeline else { return }
        let frame = timeline.settings.size
        let pose = ClipPose(clip, sourceTime: clip.sourceTime(at: session.program.currentTime))
        let box = TitleLayout.bounds(of: layer, frameSize: frame)
        let a = viewPoint(ClipGeometry.framePoint(CGPoint(x: box.minX, y: box.minY), pose: pose, source: frame, frame: frameSize))
        let b = viewPoint(ClipGeometry.framePoint(CGPoint(x: box.maxX, y: box.maxY), pose: pose, source: frame, frame: frameSize))
        let pointSize = max(layer.fontSize * Double(frame.height) / pixelsPerPoint * pose.scale.y, 9)
        let rect = NSRect(x: min(a.x, b.x) - 8, y: min(a.y, b.y) - 4, width: max(abs(b.x - a.x) + 16, 120), height: max(abs(b.y - a.y) + 8, pointSize * 1.4))
        let text = NSTextView(frame: rect)
        text.string = string
        var font = layer.fontName.isEmpty ? NSFont.systemFont(ofSize: pointSize, weight: layer.isBold ? .bold : .regular)
                                          : (NSFont(name: layer.fontName, size: pointSize) ?? .systemFont(ofSize: pointSize))
        if layer.isItalic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        text.font = font
        text.alignment = layer.alignment == .left ? .left : layer.alignment == .right ? .right : .center
        text.textColor = NSColor(srgbRed: layer.fill.red, green: layer.fill.green, blue: layer.fill.blue, alpha: 1)
        text.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        text.insertionPointColor = Theme.NS.accent
        text.isRichText = false
        text.allowsUndo = true
        text.delegate = self
        text.focusRingType = .exterior
        text.setAccessibilityLabel("Title text")
        addSubview(text)
        editor = text
        editing = (clipID, layer.id)
        window?.makeFirstResponder(text)
        if selectAll { text.selectAll(nil) }
        refresh(force: true)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(cancelOperation(_:)) { endEditing(commit: false); return true }
        if selector == #selector(insertNewline(_:)), NSEvent.modifierFlags.contains(.command) { endEditing(commit: true); return true }
        return false
    }

    func textDidEndEditing(_ notification: Notification) { endEditing(commit: true) }

    private func endEditing(commit: Bool) {
        guard let editor, let editing else { return }
        self.editor = nil
        self.editing = nil
        let text = editor.string
        editor.removeFromSuperview()
        window?.makeFirstResponder(self)
        if commit, !text.isEmpty {
            session.editTimeline("Edit Text") { timeline in
                timeline.updateClip(editing.clipID) { clip in
                    guard case .title(var document) = clip.content,
                          let index = document.layers.firstIndex(where: { $0.id == editing.layerID }) else { return }
                    document.layers[index].kind = .text(text)
                    clip.content = .title(document)
                }
            }
        }
        refresh(force: true)
    }

    var isEditingText: Bool { editor != nil }

    // MARK: Dragging out of the source monitor

    private func beginSourceDrag(_ event: NSEvent) {
        sourceDragStart = nil
        guard let id = session.sourceAssetID else { return }
        let item = NSDraggingItem(pasteboardWriter: KinemaPasteboard.item(for: KinemaPasteboard.AssetDrag(assetID: id)))
        let image = NSImage(systemSymbolName: "film", accessibilityDescription: nil) ?? NSImage()
        item.setDraggingFrame(NSRect(origin: convert(event.locationInWindow, from: nil), size: NSSize(width: 32, height: 32)), contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .copy : []
    }
}
