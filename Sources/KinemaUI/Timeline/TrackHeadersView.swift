// OWNER: Timeline workstream. Track headers, one row per track, scrolled with its group: target toggle
// (the track name chip), sync lock, lock, eye (video) or mute and solo (audio), the name (double-click to
// rename in place), and a height handle at the row's outer edge. Every switch is an undoable edit.
import AppKit
import KinemaCore

@MainActor
final class TrackHeadersView: NSView {
    weak var panel: TimelinePanelView?
    let session: EditorSession
    private let videoGroup = FlippedView()
    private let audioGroup = FlippedView()
    private(set) var rows: [TrackAddress: TrackHeaderRow] = [:]

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        for group in [videoGroup, audioGroup] {
            group.wantsLayer = true
            group.layer?.masksToBounds = true
            addSubview(group)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("track headers draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
        guard let panel else { return }
        let divider = panel.layoutModel.dividerRect
        Theme.NS.line.mixed(with: Theme.NS.timelineBackground, 0.3).setFill()
        NSRect(x: 0, y: divider.minY, width: bounds.width, height: divider.height).fill()
        Theme.NS.lineStrong.setFill()
        NSRect(x: 0, y: divider.minY, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: divider.maxY - 1, width: bounds.width, height: 1).fill()
        Theme.NS.line.setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    /// Makes one row per track and refreshes their switches.
    func reload() {
        guard let panel else { return }
        let timeline = panel.drawnTimeline
        let addresses = Set(timeline?.trackAddresses ?? [])
        for (address, row) in rows where !addresses.contains(address) {
            row.removeFromSuperview()
            rows[address] = nil
        }
        for address in timeline?.trackAddresses ?? [] {
            guard let track = timeline?[address] else { continue }
            let row = rows[address] ?? {
                let made = TrackHeaderRow(address: address, panel: panel)
                (address.kind == .video ? videoGroup : audioGroup).addSubview(made)
                rows[address] = made
                return made
            }()
            row.update(track)
        }
        reposition()
    }

    /// Moves rows to follow their group's scroll and the track heights.
    func reposition() {
        guard let panel else { return }
        let layout = panel.layoutModel
        let videoFrame = CGRect(x: 0, y: layout.videoRegion.minY, width: bounds.width - 1, height: layout.videoRegion.height)
        let audioFrame = CGRect(x: 0, y: layout.audioRegion.minY, width: bounds.width - 1, height: layout.audioRegion.height)
        if videoGroup.frame != videoFrame { videoGroup.frame = videoFrame }
        if audioGroup.frame != audioFrame { audioGroup.frame = audioFrame }
        for (address, row) in rows {
            let rect = layout.rowRect(for: address)
            let region = layout.region(for: address.kind)
            let frame = CGRect(x: 0, y: rect.minY - region.minY, width: bounds.width - 1, height: rect.height)
            if row.frame != frame { row.frame = frame }
        }
        // The background draws only the divider between the groups: redraw when it moves, not on every edit.
        let drawn = DrawnFacts(divider: layout.dividerRect, size: bounds.size)
        if drawn != drawnFacts {
            drawnFacts = drawn
            needsDisplay = true
        }
    }

    private struct DrawnFacts: Equatable {
        var divider: CGRect
        var size: CGSize
    }
    private var drawnFacts: DrawnFacts?
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class TrackHeaderRow: NSView, NSTextFieldDelegate {
    let address: TrackAddress
    weak var panel: TimelinePanelView?
    let target: TrackTargetChip
    let syncLock = TimelineIconButton(symbol: "arrow.triangle.2.circlepath", help: "Toggle Sync Lock")
    let lock = TimelineIconButton(symbol: "lock.open", symbolOn: "lock.fill", help: "Toggle Track Lock")
    let eye = TimelineIconButton(symbol: "eye.slash", symbolOn: "eye", help: "Toggle Track Output")
    let mute = TimelineIconButton(symbol: "m.square", help: "Mute Track")
    let solo = TimelineIconButton(symbol: "s.square", help: "Solo Track")
    let name = NSTextField(labelWithString: "")
    private var trackName = ""

    init(address: TrackAddress, panel: TimelinePanelView) {
        self.address = address
        self.panel = panel
        target = TrackTargetChip(title: "")
        super.init(frame: .zero)
        target.target = self
        target.action = #selector(toggleTarget)
        target.toolTip = "Target this track for edits, paste and Add Edit"
        let buttons: [TimelineIconButton] = address.kind == .video ? [syncLock, lock, eye] : [syncLock, lock, mute, solo]
        for button in buttons {
            button.target = self
            addSubview(button)
        }
        syncLock.action = #selector(toggleSync)
        lock.action = #selector(toggleLock)
        eye.action = #selector(toggleEnabled)
        mute.action = #selector(toggleEnabled)
        solo.action = #selector(toggleSolo)
        mute.onColor = Theme.NS.meterHot
        solo.onColor = Theme.NS.meterHot
        name.font = Theme.nsLabelFont
        name.textColor = Theme.NS.fg
        name.lineBreakMode = .byTruncatingTail
        name.delegate = self
        addSubview(target)
        addSubview(name)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }

    private var shown: (String, Bool, Bool, Bool, Bool, Bool)?

    func update(_ track: Track) {
        let state = (track.name, track.isTargeted, track.isSyncLocked, track.isLocked, track.isEnabled, track.isSolo)
        if let shown, shown == state { return }
        shown = state
        trackName = track.name
        target.title = address.kind == .video ? "V\(address.index + 1)" : "A\(address.index + 1)"
        target.isOn = track.isTargeted
        // The chip already says "V1": the name shows only once someone has named the track.
        if name.currentEditor() == nil { name.stringValue = track.name == target.title ? "" : track.name }
        syncLock.isOn = track.isSyncLocked
        lock.isOn = track.isLocked
        eye.isOn = track.isEnabled
        mute.isOn = !track.isEnabled
        solo.isOn = track.isSolo
        setAccessibilityLabel("Track \(track.name)")
        needsLayout = true
        needsDisplay = true
    }

    override func layout() { BenchProbe.measure("track headers layout") { layoutContents() } }

    private func layoutContents() {
        super.layout()
        let size: CGFloat = 22
        let y = min((bounds.height - size) / 2, Theme.space1 + 2)
        target.frame = CGRect(x: Theme.space1 + 2, y: y, width: 30, height: size)
        var x = target.frame.maxX + Theme.space1
        for button in [syncLock, lock] {
            button.frame = CGRect(x: x, y: y, width: size, height: size)
            x += size + 1
        }
        var right = bounds.width - Theme.space1
        let trailing = address.kind == .video ? [eye] : [solo, mute]
        for button in trailing {
            right -= size
            button.frame = CGRect(x: right, y: y, width: size, height: size)
            right -= 1
        }
        let nameHeight = name.intrinsicContentSize.height
        name.frame = CGRect(x: x + Theme.space1, y: y + (size - nameHeight) / 2, width: max(right - x - Theme.space2, 0), height: nameHeight)
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("track headers draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
        Theme.NS.line.setFill()
        // The edge you drag to resize: the top of a video row, the bottom of an audio row.
        let edgeY = address.kind == .video ? 0 : bounds.height - 1
        NSRect(x: 0, y: edgeY, width: bounds.width, height: 1).fill()
    }

    // MARK: Height drag on the outer edge

    private var resizeZone: CGRect {
        address.kind == .video ? CGRect(x: 0, y: 0, width: bounds.width, height: 4)
                               : CGRect(x: 0, y: bounds.height - 4, width: bounds.width, height: 4)
    }

    override func resetCursorRects() {
        addCursorRect(resizeZone, cursor: .rowResize)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let panel else { return }
        if resizeZone.insetBy(dx: 0, dy: -1).contains(p), let base = panel.session.beginInteractiveEdit(), let track = base[address] {
            panel.gesture = .trackHeight(address: address, base: base, startY: -event.locationInWindow.y,
                                         startHeight: track.height)
            return
        }
        if event.clickCount == 2, name.frame.insetBy(dx: -4, dy: -4).contains(p) { beginRename(); return }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panel, panel.gesture != nil else { return }
        // Window y, flipped so down is positive: the row itself moves while it resizes.
        panel.drag(to: CGPoint(x: 0, y: -event.locationInWindow.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard let panel, panel.gesture != nil else { return }
        panel.inputMouseUp(at: .zero, event: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? { panel?.trackMenu(for: address) }

    // MARK: Rename

    func beginRename() {
        name.stringValue = trackName
        name.isEditable = true
        name.isBordered = true
        name.drawsBackground = true
        name.backgroundColor = Theme.NS.stage
        window?.makeFirstResponder(name)
        name.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        name.isEditable = false
        name.isBordered = false
        name.drawsBackground = false
        let newName = name.stringValue.trimmingCharacters(in: .whitespaces)
        guard let panel, !newName.isEmpty, newName != trackName else {
            name.stringValue = trackName == target.title ? "" : trackName
            return
        }
        let address = address
        panel.session.editTimeline("Rename Track") { $0.renameTrack(address, to: newName) }
    }

    // MARK: Switches

    private func toggle(_ name: String, _ body: @escaping (inout Track) -> Void) {
        guard let panel else { return }
        let address = address
        panel.session.editTimeline(name) { timeline in
            if var track = timeline[address] { body(&track); timeline[address] = track }
        }
    }

    @objc func toggleTarget() { toggle("Target Track") { $0.isTargeted.toggle() } }
    @objc func toggleSync() { toggle("Sync Lock") { $0.isSyncLocked.toggle() } }
    @objc func toggleLock() { toggle("Lock Track") { $0.isLocked.toggle() } }
    @objc func toggleEnabled() { toggle(address.kind == .video ? "Toggle Track Output" : "Mute Track") { $0.isEnabled.toggle() } }
    @objc func toggleSolo() { toggle("Solo Track") { $0.isSolo.toggle() } }
}

/// The track's name chip ("V1"): on = targeted.
@MainActor
final class TrackTargetChip: NSButton {
    var isOn = false { didSet { needsDisplay = true } }

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .default
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var title: String { didSet { needsDisplay = true; setAccessibilityLabel("Target \(title)") } }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("track headers draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall)
        if isOn {
            Theme.NS.accent.setFill()
            path.fill()
        } else {
            Theme.NS.lineStrong.setStroke()
            path.stroke()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: Theme.nsLabelFont, .foregroundColor: isOn ? Theme.NS.onAccent : Theme.NS.muted]
        let text = NSAttributedString(string: title, attributes: attributes)
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall).fill() }
}

extension NSColor {
    /// This color mixed toward `other` (both resolved in the current appearance).
    func mixed(with other: NSColor, _ amount: CGFloat) -> NSColor { blended(withFraction: amount, of: other) ?? self }
}
