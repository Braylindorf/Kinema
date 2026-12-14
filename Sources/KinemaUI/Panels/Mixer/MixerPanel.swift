// OWNER: App workstream (P2). The Audio workspace's track mixer: one strip per audio track with its fader
// (track volume, dB), the value as a scrubby number, pan, mute and solo. These are the track-level controls
// the mixer already honours (`Track.volume/pan/isEnabled/isSolo`) and that nothing else in the window sets.
// AppKit throughout: a fader drag previews through the session's interactive edit and records one undo
// step, and the strips refresh from the session observer's listener (never from inside drawing or layout).
//
// Design (Aurora, working tool): Job: balance the tracks. Order: which track (name) → how loud (fader and
// value) → where (pan) → on or off (mute, solo). Calm chrome; the value is the scrub colour, as everywhere.
// Per-track level meters need the playback engine to publish the mixer's track meters (see the P2 report);
// the program's master meters stay at the timeline's edge.
import AppKit
import KinemaCore
import SwiftUI

@MainActor
final class MixerView: NSView {
    let session: EditorSession
    private var listener: ObserverToken?
    private var strips: [UUID: MixerStrip] = [:]
    private var order: [UUID] = []
    private let emptyLabel = NSTextField(wrappingLabelWithString: "Open a sequence to mix its audio tracks.")
    private let scroll = NSScrollView()
    private let document = FlippedView()

    static let stripWidth: CGFloat = 76

    init(session: EditorSession, observer: SessionObserver) {
        self.session = session
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        addSubview(scroll)
        emptyLabel.font = Theme.nsBodyFont
        emptyLabel.textColor = Theme.NS.muted
        emptyLabel.alignment = .center
        addSubview(emptyLabel)
        listener = observer.addListener { [weak self] in self?.refresh() }
        setAccessibilityRole(.group)
        setAccessibilityLabel("Audio track mixer")
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }

    /// After an edit or a drag preview: one strip per audio track, each showing its track.
    func refresh() {
        let tracks = session.timeline?.audioTracks ?? []
        let ids = tracks.map(\.id)
        if ids != order {
            for (id, strip) in strips where !ids.contains(id) { strip.removeFromSuperview(); strips[id] = nil }
            for id in ids where strips[id] == nil {
                let strip = MixerStrip(session: session)
                strips[id] = strip
                document.addSubview(strip)
            }
            order = ids
            needsLayout = true
        }
        for (index, track) in tracks.enumerated() { strips[track.id]?.show(track, index: index) }
        emptyLabel.isHidden = !tracks.isEmpty
    }

    /// The strips, in track order (tests).
    var orderedStrips: [MixerStrip] { order.compactMap { strips[$0] } }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let height = max(bounds.height - (scroll.hasHorizontalScroller ? 12 : 0), 200)
        for (index, id) in order.enumerated() {
            strips[id]?.frame = CGRect(x: CGFloat(index) * Self.stripWidth, y: 0, width: Self.stripWidth, height: height)
        }
        document.frame = CGRect(x: 0, y: 0, width: max(CGFloat(order.count) * Self.stripWidth, bounds.width), height: height)
        emptyLabel.frame = bounds.insetBy(dx: Theme.space4, dy: 0)
        let size = emptyLabel.cell?.cellSize(forBounds: emptyLabel.frame) ?? .zero
        emptyLabel.frame = CGRect(x: Theme.space4, y: (bounds.height - size.height) / 2, width: max(bounds.width - Theme.space5, 0), height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
    }
}

/// One audio track's strip.
@MainActor
final class MixerStrip: NSView {
    let session: EditorSession
    private(set) var trackID: UUID?
    private var index = 0
    private let name = NSTextField(labelWithString: "")
    private let chip = NSTextField(labelWithString: "")
    let pan = ScrubNumberView()
    let fader = InspectorSlider(value: 0, minValue: MixerStrip.floor, maxValue: MixerStrip.ceiling, target: nil, action: nil)
    let value = ScrubNumberView()
    let mute = TimelineIconButton(symbol: "m.square", help: "Mute Track")
    let solo = TimelineIconButton(symbol: "s.square", help: "Solo Track")
    private var change: InteractiveChange?
    private var shown: Shown?

    /// What a strip shows of its track (not its clips, which change on every timeline drag).
    private struct Shown: Equatable {
        var id: UUID, index: Int, name: String, volume: Double, pan: Double, isEnabled: Bool, isSolo: Bool
    }

    static let floor = -60.0
    static let ceiling = 12.0

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        chip.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        chip.textColor = Theme.NS.accent
        chip.alignment = .center
        name.font = Theme.nsLabelFont
        name.textColor = Theme.NS.fg
        name.alignment = .center
        name.lineBreakMode = .byTruncatingTail
        fader.isVertical = true
        fader.controlSize = .small
        fader.isContinuous = true
        fader.target = self
        fader.action = #selector(faderMoved(_:))
        fader.onBegin = { [weak self] in self?.beginChange() }
        fader.onEnd = { [weak self] in self?.endChange("Track Volume") }
        value.unit = "dB"
        value.onBegin = { [weak self] in self?.beginChange() }
        value.onScrub = { [weak self] base, distance, fast, fine in
            let step = fast ? 1.0 : fine ? 0.01 : 0.1
            self?.setVolume((base.number ?? 0) + distance * step)
        }
        value.onEnd = { [weak self] in self?.endChange("Track Volume") }
        value.onType = { [weak self] text, _ in
            guard let self, let typed = Self.number(in: text) else { return }
            self.beginChange(); self.setVolume(typed); self.endChange("Track Volume")
        }
        pan.onBegin = { [weak self] in self?.beginChange() }
        pan.onScrub = { [weak self] base, distance, fast, fine in
            let step = fast ? 0.05 : fine ? 0.001 : 0.01
            self?.setPan((base.number ?? 0) + distance * step)
        }
        pan.onEnd = { [weak self] in self?.endChange("Track Pan") }
        pan.onType = { [weak self] text, _ in
            guard let self, let typed = Self.pan(from: text) else { return }
            self.beginChange(); self.setPan(typed); self.endChange("Track Pan")
        }
        mute.onColor = Theme.NS.meterHot
        solo.onColor = Theme.NS.meterHot
        mute.target = self
        mute.action = #selector(toggleMute)
        solo.target = self
        solo.action = #selector(toggleSolo)
        for view in [chip, name, pan, fader, value, mute, solo] as [NSView] { addSubview(view) }
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }

    func show(_ track: Track, index: Int) {
        let facts = Shown(id: track.id, index: index, name: track.name, volume: track.volume, pan: track.pan,
                          isEnabled: track.isEnabled, isSolo: track.isSolo)
        guard facts != shown else { return }
        trackID = track.id
        self.index = index
        shown = facts
        let label = "A\(index + 1)"
        chip.stringValue = label
        name.stringValue = track.name == label ? "" : track.name
        name.toolTip = track.name
        if !fader.isTracking, fader.doubleValue != track.volume { fader.doubleValue = min(max(track.volume, Self.floor), Self.ceiling) }
        value.value = .number(track.volume)
        value.text = String(format: "%.1f", track.volume)
        value.accessibilityName = "\(label) volume"
        pan.value = .number(track.pan)
        pan.text = Self.panText(track.pan)
        pan.accessibilityName = "\(label) pan"
        mute.isOn = !track.isEnabled
        solo.isOn = track.isSolo
        fader.setAccessibilityLabel("\(label) volume")
        setAccessibilityLabel("Track \(label) \(track.name)")
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        var y = Theme.space2
        chip.frame = CGRect(x: 0, y: y, width: w, height: 16); y += 16
        name.frame = CGRect(x: Theme.space1, y: y, width: w - Theme.space2, height: 16); y += 16 + Theme.space2
        let panSize = pan.intrinsicContentSize
        pan.frame = CGRect(x: ((w - panSize.width) / 2).rounded(), y: y, width: panSize.width, height: 20); y += 20 + Theme.space2
        let buttons: CGFloat = 22
        let bottom = bounds.height - Theme.space2
        mute.frame = CGRect(x: w / 2 - buttons - 2, y: bottom - buttons, width: buttons, height: buttons)
        solo.frame = CGRect(x: w / 2 + 2, y: bottom - buttons, width: buttons, height: buttons)
        let valueSize = value.intrinsicContentSize
        value.frame = CGRect(x: ((w - valueSize.width) / 2).rounded(), y: mute.frame.minY - Theme.space1 - 20, width: valueSize.width, height: 20)
        fader.frame = CGRect(x: (w - 24) / 2, y: y, width: 24, height: max(value.frame.minY - Theme.space1 - y, 40))
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.NS.line.setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
        // 0 dB, beside the fader.
        let travel = fader.frame.insetBy(dx: 0, dy: 10)
        let zero = travel.maxY - CGFloat((0 - Self.floor) / (Self.ceiling - Self.floor)) * travel.height
        Theme.NS.lineStrong.setFill()
        NSRect(x: fader.frame.minX - 6, y: zero.rounded(), width: 5, height: 1).fill()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) { super.resizeSubviews(withOldSize: oldSize); needsDisplay = true }

    // MARK: Editing

    private func beginChange() {
        if change == nil { change = InteractiveChange(session) }
    }

    private func endChange(_ name: String) {
        change?.commit(name)
        change = nil
    }

    private func update(_ body: @escaping (inout Track) -> Void) {
        guard let id = trackID else { return }
        if change == nil { beginChange() }
        change?.update { timeline in
            guard let index = timeline.audioTracks.firstIndex(where: { $0.id == id }) else { return }
            body(&timeline.audioTracks[index])
        }
    }

    private func setVolume(_ dB: Double) {
        let clamped = (min(max(dB, Self.floor), Self.ceiling) * 10).rounded() / 10
        update { $0.volume = clamped }
        value.text = String(format: "%.1f", clamped)
    }

    private func setPan(_ value: Double) {
        let clamped = (min(max(value, -1), 1) * 100).rounded() / 100
        update { $0.pan = clamped }
        pan.text = Self.panText(clamped)
    }

    @objc private func faderMoved(_ sender: NSSlider) { setVolume(sender.doubleValue) }

    @objc private func toggleMute() { toggle("Mute Track") { $0.isEnabled.toggle() } }
    @objc private func toggleSolo() { toggle("Solo Track") { $0.isSolo.toggle() } }

    private func toggle(_ name: String, _ body: @escaping (inout Track) -> Void) {
        guard let id = trackID else { return }
        session.editTimeline(name) { timeline in
            guard let index = timeline.audioTracks.firstIndex(where: { $0.id == id }) else { return }
            body(&timeline.audioTracks[index])
        }
    }

    // MARK: Text

    /// "C", "L 25", "R 40" (pan −1…1 as percent).
    static func panText(_ pan: Double) -> String {
        let percent = Int((abs(pan) * 100).rounded())
        return percent == 0 ? "C" : "\(pan < 0 ? "L" : "R") \(percent)"
    }

    /// Reads "L 25", "r40", "-25", "C" or "0".
    static func pan(from text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).uppercased()
        if trimmed == "C" { return 0 }
        if let first = trimmed.first, first == "L" || first == "R", let n = number(in: String(trimmed.dropFirst())) {
            return (first == "L" ? -1 : 1) * min(abs(n), 100) / 100
        }
        return number(in: trimmed).map { min(max($0, -100), 100) / 100 }
    }

    static func number(in text: String) -> Double? {
        Double(text.replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "−", with: "-").trimmingCharacters(in: .whitespaces))
    }
}

/// The mixer in the left column's tab.
struct MixerPanelView: NSViewRepresentable {
    let session: EditorSession
    let observer: SessionObserver

    func makeNSView(context: Context) -> MixerView { MixerView(session: session, observer: observer) }
    func updateNSView(_ view: MixerView, context: Context) {}
}
