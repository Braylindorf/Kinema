// OWNER: App workstream (W7). A keyframe lane: a mini timeline spanning the clip under an animated
// parameter, with its own playhead. Click a keyframe to select it (⇧ adds), drag to move the selection
// (one undo step), click empty space to move the playhead, Delete removes, and the context menu sets the
// interpolation (linear, hold, ease in/out/both, Bézier) and copies or pastes keyframes. AppKit: the
// playhead is a layer moved per frame; the lane redraws only on edits.
import AppKit
import KinemaCore
import KinemaEngine
import SwiftUI

@MainActor
final class KeyframeLaneView: NSView, NSMenuDelegate {
    let session: EditorSession
    var clipID: UUID { didSet { needsDisplay = true; clipChanged() } }
    var target: ParamTarget { didSet { needsDisplay = true; clipChanged() } }
    private var selected: Set<MediaTime> = []
    private var drag: (start: CGPoint, base: Set<MediaTime>, editor: InteractiveChange, moved: Bool)?
    private let playhead = CALayer()
    private var timeObservation: EngineObservation?
    private var listener: ObserverToken?
    private let flag = CoalescingFlag()

    init(session: EditorSession, observer: SessionObserver?, clipID: UUID, target: ParamTarget) {
        self.session = session
        self.clipID = clipID
        self.target = target
        super.init(frame: .zero)
        wantsLayer = true
        playhead.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
        layer?.addSublayer(playhead)
        let menu = NSMenu()
        menu.delegate = self
        self.menu = menu
        let flag = self.flag
        timeObservation = session.program.observeTime { [weak self] _ in
            guard flag.raise() else { return }
            DispatchQueue.main.async {
                flag.lower()
                MainActor.assumeIsolated { self?.placePlayhead() }
            }
        }
        listener = observer?.addListener { [weak self] in self?.clipChanged() }
        clipChanged()
        setAccessibilityRole(.group)
        setAccessibilityLabel("Keyframes")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("KeyframeLaneView is created in code") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The clip as last drawn. Drawing reads this copy, not the session: AppKit re-draws a view whenever an
    /// `@Observable` value its `draw(_:)` read changes, and the session changes on every drag preview.
    private var clip: Clip?
    private var drawnKeys: [Keyframe]?

    /// Takes the clip from the session (outside drawing) and redraws only when what the lane shows changed.
    func clipChanged() {
        let now = session.timeline?.clip(clipID)
        let keys = now?.animatedValue(target)?.keyframes
        // The lane is drawn relative to the clip's own start: moving the clip in time (a timeline drag) moves
        // only the playhead layer; a trim, slip or speed change redraws.
        let span = now.map(LaneSpan.init)
        clip = now
        if keys != drawnKeys || span != drawnSpan {
            drawnKeys = keys
            drawnSpan = span
            needsDisplay = true
        }
        placePlayhead()
    }

    private struct LaneSpan: Equatable {
        var duration: MediaTime
        var sourceStart: MediaTime
        var speed: Double
        var isReversed: Bool
        init(_ clip: Clip) {
            duration = clip.duration
            sourceStart = clip.sourceStart
            speed = clip.speed
            isReversed = clip.isReversed
        }
    }
    private var drawnSpan: LaneSpan?
    private var inset: CGFloat { 6 }

    private func x(for time: MediaTime, in clip: Clip) -> CGFloat {
        let span = max(Double(clip.duration.ticks), 1)
        return inset + CGFloat(Double((time - clip.start).ticks) / span) * (bounds.width - inset * 2)
    }

    private func time(forX x: CGFloat, in clip: Clip) -> MediaTime {
        let fraction = Double(min(max((x - inset) / max(bounds.width - inset * 2, 1), 0), 1))
        return clip.start + MediaTime(ticks: Int64(Double(clip.duration.ticks) * fraction))
    }

    private func keyframes(_ clip: Clip) -> [(Keyframe, CGFloat)] {
        (clip.animatedValue(target)?.keyframes ?? []).map { ($0, x(for: clip.timelineTime(ofSourceTime: $0.time), in: clip)) }
    }

    override func layout() {
        super.layout()
        placePlayhead()
    }

    private func placePlayhead() {
        guard let clip else { return }
        let time = session.program.currentTime
        playhead.isHidden = !clip.range.contains(time)
        playhead.backgroundColor = Theme.NS.playhead.cgColor(in: effectiveAppearance)
        playhead.frame = CGRect(x: x(for: time, in: clip).rounded() - 0.5, y: 0, width: 1, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("inspector keyframe lane draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.stage.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall).fill()
        guard let clip else { return }
        let mid = bounds.midY
        let keys = keyframes(clip)
        Theme.NS.lineStrong.setFill()
        if let first = keys.first?.1, let last = keys.last?.1 { NSRect(x: first, y: mid - 0.5, width: last - first, height: 1).fill() }
        for (key, kx) in keys {
            let isSelected = selected.contains(key.time)
            let path = Self.shape(for: key.interpolation, at: CGPoint(x: kx, y: mid), size: 5)
            (isSelected ? Theme.NS.accent : Theme.NS.fg).setFill()
            path.fill()
        }
    }

    /// Diamonds for linear, squares for hold, rounded diamonds for eased and Bézier keyframes.
    static func shape(for interpolation: Interpolation, at p: CGPoint, size s: CGFloat) -> NSBezierPath {
        switch interpolation {
        case .hold:
            return NSBezierPath(rect: NSRect(x: p.x - s * 0.8, y: p.y - s * 0.8, width: s * 1.6, height: s * 1.6))
        case .linear:
            let path = NSBezierPath()
            path.move(to: CGPoint(x: p.x, y: p.y - s)); path.line(to: CGPoint(x: p.x + s, y: p.y))
            path.line(to: CGPoint(x: p.x, y: p.y + s)); path.line(to: CGPoint(x: p.x - s, y: p.y)); path.close()
            return path
        default:
            return NSBezierPath(ovalIn: NSRect(x: p.x - s, y: p.y - s, width: s * 2, height: s * 2))
        }
    }

    // MARK: Mouse

    private func keyframe(at point: CGPoint) -> MediaTime? {
        guard let clip else { return nil }
        return keyframes(clip).min { abs($0.1 - point.x) < abs($1.1 - point.x) }.flatMap { abs($0.1 - point.x) <= 6 ? $0.0.time : nil }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        guard let clip else { return }
        if let hit = keyframe(at: point) {
            if event.modifierFlags.contains(.shift) {
                if selected.contains(hit) { selected.remove(hit) } else { selected.insert(hit) }
            } else if !selected.contains(hit) {
                selected = [hit]
            }
            if event.clickCount == 2 { session.program.seek(to: clip.timelineTime(ofSourceTime: hit)) }
            if let editor = InteractiveChange(session) { drag = (point, selected, editor, false) }
        } else {
            selected = []
            session.program.seek(to: time(forX: point.x, in: clip))
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drag, let clip else { return }
        let point = convert(event.locationInWindow, from: nil)
        let rate = session.timeline?.frameRate ?? .fps30
        let delta = rate.round(time(forX: point.x, in: clip) - time(forX: drag.start.x, in: clip))
        drag.moved = true
        self.drag = drag
        let target = self.target, id = clipID, base = drag.base
        drag.editor.update { SessionCommands.moveKeyframes(base, of: target, clip: id, by: delta, in: &$0) }
        let sourceDelta = delta.scaled(by: clip.isReversed ? -clip.speed : clip.speed)
        selected = Set(base.map { $0 + sourceDelta })
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        if drag.moved { drag.editor.commit(drag.base.count == 1 ? "Move Keyframe" : "Move Keyframes") } else { drag.editor.cancel() }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117, !selected.isEmpty {
            SessionCommands(session).deleteKeyframes(selected, of: target, clip: clipID)
            selected = []
            return
        }
        super.keyDown(with: event)
    }

    @objc func delete(_ sender: Any?) {
        guard !selected.isEmpty else { return }
        SessionCommands(session).deleteKeyframes(selected, of: target, clip: clipID)
        selected = []
    }

    @objc func copy(_ sender: Any?) { SessionCommands(session).copyKeyframes(selected, of: target, clip: clipID) }
    @objc func paste(_ sender: Any?) { SessionCommands(session).pasteKeyframes(on: target, clip: clipID) }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let point = window.map({ convert($0.mouseLocationOutsideOfEventStream, from: nil) }), let hit = keyframe(at: point), !selected.contains(hit) {
            selected = [hit]
            needsDisplay = true
        }
        let commands = SessionCommands(session)
        let times = selected
        let interpolations: [(String, Interpolation)] = [("Linear", .linear), ("Hold", .hold), ("Ease In", .easeIn), ("Ease Out", .easeOut),
                                                         ("Ease In and Out", .easeInOut), ("Bézier", .bezier(0.25, 0.1, 0.25, 1))]
        let current = clip?.animatedValue(target)?.keyframes.first { times.contains($0.time) }?.interpolation
        for (title, value) in interpolations {
            let item = menuItem(title) { [weak self] in
                guard let self else { return }
                commands.setInterpolation(value, keyframes: times, of: self.target, clip: self.clipID)
            }
            item.isEnabled = !times.isEmpty
            if let current, Self.sameKind(current, value) { item.state = .on }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let copy = menuItem("Copy") { [weak self] in self?.copy(nil) }
        copy.isEnabled = !times.isEmpty
        menu.addItem(copy)
        let paste = menuItem("Paste at Playhead") { [weak self] in self?.paste(nil) }
        paste.isEnabled = KinemaClipboard.shared.keyframes != nil
        menu.addItem(paste)
        let delete = menuItem(times.count > 1 ? "Delete Keyframes" : "Delete Keyframe") { [weak self] in self?.delete(nil) }
        delete.isEnabled = !times.isEmpty
        menu.addItem(delete)
    }

    static func sameKind(_ a: Interpolation, _ b: Interpolation) -> Bool {
        switch (a, b) {
        case (.linear, .linear), (.hold, .hold), (.easeIn, .easeIn), (.easeOut, .easeOut), (.easeInOut, .easeInOut), (.bezier, .bezier): true
        default: false
        }
    }
}

/// Hosts a keyframe lane in SwiftUI.
struct KeyframeLane: NSViewRepresentable {
    let session: EditorSession
    let observer: SessionObserver?
    let clipID: UUID
    let target: ParamTarget

    func makeNSView(context: Context) -> KeyframeLaneView {
        KeyframeLaneView(session: session, observer: observer, clipID: clipID, target: target)
    }

    func updateNSView(_ view: KeyframeLaneView, context: Context) {
        if view.clipID != clipID { view.clipID = clipID }
        if view.target != target { view.target = target }
    }
}

/// The inspector's top strip: the clip's span with In and Out timecodes and the playhead; click or drag
/// to move the playhead inside the clip.
@MainActor
final class ClipRulerView: NSView {
    let session: EditorSession
    var range: TimeRange? { didSet { needsDisplay = true; placePlayhead() } }
    /// The sequence's frame rate, for the timecodes. Drawing reads this, never the session: AppKit redraws a
    /// view whenever an `@Observable` value read in `draw(_:)` changes, and the session changes on every
    /// drag or scrub preview.
    var rate: FrameRate = .fps30 { didSet { if rate != oldValue { needsDisplay = true } } }
    private let playhead = CALayer()
    private var observation: EngineObservation?
    private let flag = CoalescingFlag()

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        playhead.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
        layer?.addSublayer(playhead)
        let flag = self.flag
        observation = session.program.observeTime { [weak self] _ in
            guard flag.raise() else { return }
            DispatchQueue.main.async {
                flag.lower()
                MainActor.assumeIsolated { self?.placePlayhead() }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ClipRulerView is created in code") }

    override var isFlipped: Bool { true }

    private func x(_ time: MediaTime, _ range: TimeRange) -> CGFloat {
        let fraction = Double((time - range.start).ticks) / max(Double(range.duration.ticks), 1)
        return 6 + CGFloat(fraction) * (bounds.width - 12)
    }

    override func layout() { super.layout(); placePlayhead() }

    private func placePlayhead() {
        guard let range else { playhead.isHidden = true; return }
        let time = session.program.currentTime
        playhead.isHidden = !range.contains(time)
        playhead.backgroundColor = Theme.NS.playhead.cgColor(in: effectiveAppearance)
        playhead.frame = CGRect(x: x(time, range).rounded() - 0.5, y: 0, width: 1, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("inspector clip ruler draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        guard let range else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: Theme.nsDataFont, .foregroundColor: Theme.NS.muted]
        let start = Timecode.string(for: range.start, rate: rate) as NSString
        let end = Timecode.string(for: range.end, rate: rate) as NSString
        start.draw(at: CGPoint(x: 6, y: 2), withAttributes: attributes)
        let endSize = end.size(withAttributes: attributes)
        end.draw(at: CGPoint(x: bounds.width - 6 - endSize.width, y: 2), withAttributes: attributes)
        Theme.NS.lineStrong.setFill()
        NSRect(x: 6, y: bounds.height - 6, width: bounds.width - 12, height: 2).fill()
        for i in 0...10 {
            let tx = 6 + (bounds.width - 12) * CGFloat(i) / 10
            NSRect(x: tx, y: bounds.height - (i % 5 == 0 ? 10 : 8), width: 1, height: i % 5 == 0 ? 6 : 4).fill()
        }
    }

    override func mouseDown(with event: NSEvent) { seek(event) }
    override func mouseDragged(with event: NSEvent) { seek(event, scrub: true) }
    override func mouseUp(with event: NSEvent) { seek(event) }

    private func seek(_ event: NSEvent, scrub: Bool = false) {
        guard let range else { return }
        let px = convert(event.locationInWindow, from: nil).x
        let fraction = Double(min(max((px - 6) / max(bounds.width - 12, 1), 0), 1))
        let time = rate.floor(range.start + MediaTime(ticks: Int64(Double(range.duration.ticks) * fraction)))
        session.program.seek(to: min(time, range.end - rate.frameDuration), access: scrub ? .scrub : .exact)
    }
}

struct ClipRuler: NSViewRepresentable {
    let session: EditorSession
    let range: TimeRange?
    let rate: FrameRate

    func makeNSView(context: Context) -> ClipRulerView { ClipRulerView(session: session) }
    func updateNSView(_ view: ClipRulerView, context: Context) {
        if view.rate != rate { view.rate = rate }
        if view.range != range { view.range = range }
    }
}
