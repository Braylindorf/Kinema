// OWNER: App workstream (A1). The one implementation of every editing command the menu bar, the keyboard
// and the timeline panel's context menus run, done through `EditorSession` with Core's `Timeline`
// operations (linked variants carry linked partners). Headless: everything here works without a window,
// so tests drive the same code the menus do. The timeline panel calls these with what it alone knows (a
// picked gap, picked edit points, an ⌥-picked single clip) in `context`; the workspace falls back to them
// with an empty context when there is no panel.
import Foundation
import KinemaCore
import KinemaEngine

/// Which monitor a transport or marking command acts on.
public enum MonitorTarget: String, Sendable, CaseIterable {
    case source, program
}

/// What the timeline panel knows about the selection that the session doesn't.
public struct TimelineContext: Sendable {
    /// A gap picked by clicking it (Delete and Ripple Delete close it).
    public var gap: (address: TrackAddress, range: TimeRange)?
    /// Edit points picked for a multi-edit trim (⌥←/→ trims them).
    public var edits: Set<EditPoint>
    /// A clip ⌥-picked out of its linked set: edits of exactly this selection leave its partners alone.
    public var singlePick: Set<UUID>?

    public init(gap: (address: TrackAddress, range: TimeRange)? = nil, edits: Set<EditPoint> = [], singlePick: Set<UUID>? = nil) {
        self.gap = gap
        self.edits = edits
        self.singlePick = singlePick
    }
}

/// The editing commands over one session. A value: make one wherever it's needed.
@MainActor
public struct SessionCommands {
    public let session: EditorSession
    /// The length of a default transition (Settings).
    public var transitionDuration: MediaTime
    /// The timeline panel's picks (empty without a panel).
    public var context: TimelineContext
    /// Where copied clips go.
    public var clipboard: KinemaClipboard

    public init(_ session: EditorSession, transitionDuration: MediaTime = MediaTime(seconds: 1), context: TimelineContext = TimelineContext(),
                clipboard: KinemaClipboard = .shared) {
        self.session = session
        self.transitionDuration = transitionDuration
        self.context = context
        self.clipboard = clipboard
    }

    // MARK: Facts the menus validate with

    public var timeline: Timeline? { session.timeline }
    public var playhead: MediaTime { session.program.currentTime }
    public var hasClipSelection: Bool { !session.selectedClipIDs.isEmpty }
    public var selectedClips: [Clip] {
        guard let timeline else { return [] }
        return timeline.allClips.filter { session.selectedClipIDs.contains($0.id) }
    }

    /// Unlocked targeted tracks of the active timeline (both kinds unless `kind` is given).
    public func targetedTracks(_ kind: TrackKind? = nil) -> [TrackAddress] {
        guard let timeline else { return [] }
        return timeline.targetedAddresses.filter { address in
            (kind == nil || address.kind == kind) && timeline[address]?.isLocked == false
        }
    }

    /// The clips under the playhead on targeted, unlocked tracks.
    public func clipsUnderPlayhead() -> [Clip] {
        guard let timeline else { return [] }
        let time = playhead
        return targetedTracks().compactMap { timeline[$0]?.clip(at: time) }
    }

    /// `ids` with every clip linked or grouped with them, when linked selection is on.
    public func expandLinks(_ ids: Set<UUID>) -> Set<UUID> {
        guard let timeline else { return ids }
        return timeline.selectionExpanded(ids, linked: session.isLinkedSelectionEnabled, grouped: true)
    }

    /// Whether edits of `ids` carry their linked partners (Core's `linked:`): linked selection is on and
    /// the selection isn't one clip ⌥-picked out of its set.
    public func linkedEditing(_ ids: Set<UUID>) -> Bool {
        session.isLinkedSelectionEnabled && context.singlePick != ids
    }

    /// Clip edges on the targeted tracks (every track when none is targeted), sorted: what ↑/↓, Q/W and
    /// ⌘D step between.
    public func editPoints() -> [MediaTime] {
        guard let timeline else { return [] }
        let targets = timeline.targetedAddresses
        return timeline.editPoints(on: targets.isEmpty ? timeline.trackAddresses : targets)
    }

    // MARK: Selection

    public func selectAll() {
        guard let timeline else { return }
        session.selectedClipIDs = Set(timeline.allClips.map(\.id))
        session.selectedTransitionID = nil
    }

    public func deselectAll() {
        session.selectedClipIDs = []
        session.selectedTransitionID = nil
    }

    /// D: selects the clips under the playhead on targeted tracks (with their linked partners).
    public func selectClipAtPlayhead() {
        session.selectedClipIDs = expandLinks(Set(clipsUnderPlayhead().map(\.id)))
        session.selectedTransitionID = nil
    }

    // MARK: Cutting and removing

    /// ⌘K: cuts the selected clips under the playhead (with their partners), or with no selection there,
    /// the clips under it on targeted tracks. `allTracks` (⇧⌘K) cuts every unlocked track.
    public func addEdit(allTracks: Bool = false) {
        guard let timeline else { return }
        let time = playhead
        if allTracks {
            session.editTimeline("Add Edit to All Tracks") { $0.addEditToAllTracks(at: time) }
            return
        }
        let selected = session.selectedClipIDs.filter { id in timeline.clip(id).map { $0.start < time && $0.end > time } ?? false }
        if selected.isEmpty {
            guard clipsUnderPlayhead().contains(where: { $0.start < time }) else {
                session.statusMessage = "There's no clip under the playhead on a targeted track."
                return
            }
            session.editTimeline("Add Edit") { $0.addEdit(at: time) }
        } else {
            let linked = linkedEditing(session.selectedClipIDs)
            session.editTimeline("Add Edit") { $0.split(at: time, clipIDs: selected, linked: linked) }
        }
    }

    /// Delete / ⌥⌫: removes the selected transition, the selected clips (with their partners), or closes
    /// a picked gap (Core's `closeGap`, which closes only what every sync-locked track leaves empty).
    public func deleteSelection(ripple: Bool) {
        if let transition = session.selectedTransitionID, session.selectedClipIDs.isEmpty {
            session.editTimeline("Delete Transition") { $0.removeTransition(transition) }
            session.selectedTransitionID = nil
            return
        }
        let ids = session.selectedClipIDs
        if ids.isEmpty, let gap = context.gap {
            session.editTimeline("Ripple Delete") { $0.closeGap(at: gap.range.start, on: gap.address) }
            return
        }
        guard !ids.isEmpty else { return }
        let linked = linkedEditing(ids)
        session.editTimeline(ripple ? "Ripple Delete" : "Delete") { $0.remove(ids, ripple: ripple, linked: linked) }
        session.selectedClipIDs = []
    }

    /// Close All Gaps: every gap that is empty on all sync-locked tracks.
    public func closeAllGaps() {
        session.editTimeline("Close All Gaps") { $0.closeAllGaps() }
    }

    /// Q / W: removes from the previous edit to the playhead (Q) or from the playhead to the next edit (W)
    /// on targeted tracks and closes the gap (Premiere's "Ripple Trim Previous/Next Edit to Playhead").
    public func rippleTrimToPlayhead(_ edge: TrimEdge) {
        guard let timeline else { return }
        let time = timeline.frameRate.floor(playhead)
        let targets = targetedTracks()
        let points = timeline.editPoints(on: targets)
        if edge == .head {
            guard let previous = points.last(where: { $0 < time }) else { session.statusMessage = "There's no edit before the playhead."; return }
            session.editTimeline("Ripple Trim Previous Edit") { $0.removeRange(TimeRange(start: previous, end: time), on: targets, ripple: true) }
            session.program.seek(to: previous)
        } else {
            guard let next = points.first(where: { $0 > time }) else { session.statusMessage = "There's no edit after the playhead."; return }
            session.editTimeline("Ripple Trim Next Edit") { $0.removeRange(TimeRange(start: time, end: next), on: targets, ripple: true) }
        }
    }

    /// `;` Lift and `'` Extract: Core's `liftInOut`/`extractInOut` on the targeted tracks; with only one
    /// mark, from the In to the end or from the start to the Out; with no marks, the selected clips. The
    /// marks are cleared after.
    public func liftOrExtract(ripple: Bool) {
        guard let timeline else { return }
        let name = ripple ? "Extract" : "Lift"
        if let range = timeline.inOutRange {
            session.editTimeline(name) { timeline in
                if ripple { timeline.extractInOut() } else { timeline.liftInOut() }
                timeline.inPoint = nil
                timeline.outPoint = nil
            }
            if ripple { session.program.seek(to: range.start) }
        } else if timeline.inPoint != nil || timeline.outPoint != nil {
            let range = TimeRange(start: timeline.inPoint ?? .zero, end: timeline.outPoint ?? timeline.duration)
            let targets = targetedTracks()
            session.editTimeline(name) { $0.removeRange(range, on: targets, ripple: ripple); $0.inPoint = nil; $0.outPoint = nil }
        } else if !session.selectedClipIDs.isEmpty {
            let ids = session.selectedClipIDs
            let linked = linkedEditing(ids)
            session.editTimeline(name) { $0.remove(ids, ripple: ripple, linked: linked) }
            session.selectedClipIDs = []
        } else {
            session.statusMessage = "Mark an In and an Out point, or select clips, first."
        }
    }

    /// True when Lift and Extract have something to remove.
    public func canLift(_ timeline: Timeline) -> Bool {
        timeline.inPoint != nil || timeline.outPoint != nil || !session.selectedClipIDs.isEmpty
    }

    // MARK: Clip state

    /// ⇧E: enables the selected clips, or disables them when they're all enabled.
    public func toggleEnabled() {
        let clips = selectedClips
        guard !clips.isEmpty else { return }
        let enable = clips.contains { !$0.isEnabled }
        let ids = Set(clips.map(\.id))
        session.editTimeline(enable ? "Enable" : "Disable") { $0.setEnabled(ids, enable) }
    }

    /// True when the selected clips (two or more) share one link: ⌘L unlinks them.
    public var selectionIsLinked: Bool {
        let clips = selectedClips
        guard clips.count > 1 else { return false }
        let links = Set(clips.map(\.linkID))
        return links.count == 1 && links.first! != nil
    }

    /// ⌘L: Core's `unlink` when the selection is one linked set, otherwise `link`.
    public func linkUnlink() {
        let ids = Set(selectedClips.map(\.id))
        guard !ids.isEmpty else { return }
        if selectionIsLinked {
            session.editTimeline("Unlink") { $0.unlink(ids) }
        } else {
            guard ids.count > 1 else { session.statusMessage = "Select two or more clips to link."; return }
            session.editTimeline("Link") { _ = $0.link(ids) }
        }
    }

    /// ⌘G / ⇧⌘G: Core's groups (`Clip.groupID`): grouped clips select and move together.
    public func group(_ on: Bool) {
        let ids = Set(selectedClips.map(\.id))
        if on {
            guard ids.count > 1 else { session.statusMessage = "Select two or more clips to group."; return }
            session.editTimeline("Group") { _ = $0.group(ids) }
        } else {
            guard selectedClips.contains(where: { $0.groupID != nil }) else { return }
            session.editTimeline("Ungroup") { $0.ungroup(ids) }
        }
    }

    public func setLabel(_ label: LabelColor?) {
        let ids = Set(selectedClips.map(\.id))
        guard !ids.isEmpty else { return }
        session.editTimeline("Label") { timeline in for id in ids { timeline.updateClip(id) { $0.label = label } } }
    }

    public func rename(clip id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.editTimeline("Rename") { $0.updateClip(id) { $0.name = trimmed } }
    }

    // MARK: Moving the selection

    /// ⌥← / ⌥→ (five frames with ⇧): picked edit points trim by whole frames (rolling with the Rolling
    /// Edit tool, rippling with the Ripple Edit tool); otherwise the selected clips nudge, overwriting
    /// what they land on.
    public func nudge(frames: Int) {
        guard let timeline else { return }
        if !context.edits.isEmpty {
            let points = Array(context.edits)
            let mode: TrimMode = session.tool == .rollingEdit ? .roll : session.tool == .rippleEdit ? .ripple : .normal
            let delta = MediaTime(ticks: timeline.frameRate.frameDuration.ticks * Int64(frames))
            let linked = session.isLinkedSelectionEnabled
            session.editTimeline(Self.trimName(mode, rateStretch: false, multi: points.count > 1)) {
                $0.trim(points, by: delta, mode: mode, linked: linked)
            }
            return
        }
        let ids = session.selectedClipIDs
        guard !ids.isEmpty else { return }
        let linked = linkedEditing(ids)
        session.editTimeline(frames < 0 ? "Nudge Left" : "Nudge Right") { $0.nudge(ids, frames: frames, linked: linked) }
    }

    /// The undo name for a trim.
    public static func trimName(_ mode: TrimMode, rateStretch: Bool, multi: Bool = false) -> String {
        if rateStretch { return "Rate Stretch" }
        switch mode {
        case .ripple: return multi ? "Multi-Edit Ripple Trim" : "Ripple Trim"
        case .roll: return multi ? "Multi-Edit Roll" : "Roll Edit"
        case .normal: return multi ? "Multi-Edit Trim" : "Trim"
        }
    }

    /// ⌥↑ / ⌥↓: moves the selection one track up or down on screen: a higher video track and a lower
    /// audio track for up (audio stacks downward), each group within its own tracks.
    public func moveSelection(tracks step: Int) {
        let ids = session.selectedClipIDs
        guard !ids.isEmpty, let timeline else { return }
        let linked = linkedEditing(ids)
        var moved = timeline
        let moving = linked ? moved.selectionExpanded(ids) : ids
        let kinds = Set(moving.compactMap { moved.locate($0)?.address.kind })
        let video = kinds.contains(.video) ? step : 0
        let audio = kinds.contains(.audio) ? -step : 0
        var ok = moved.nudge(ids, frames: 0, videoTrackDelta: video, audioTrackDelta: audio, linked: linked)
        if !ok {
            // A group at its edge stays; move the other one alone.
            if video != 0 { ok = moved.nudge(ids, frames: 0, videoTrackDelta: video, linked: linked) }
            if !ok, audio != 0 { ok = moved.nudge(ids, frames: 0, audioTrackDelta: audio, linked: linked) }
        }
        guard ok else { session.statusMessage = "There's no unlocked track to move to."; return }
        session.editTimeline(step > 0 ? "Move Up a Track" : "Move Down a Track") { $0 = moved }
    }

    // MARK: Navigation

    /// ↑ / ↓: the previous or next clip edge on targeted tracks.
    public func editPoint(after: Bool) -> MediaTime? {
        let time = playhead
        let points = editPoints()
        return after ? points.first { $0 > time } : points.last { $0 < time }
    }

    public func goToEdit(next: Bool) {
        if let time = editPoint(after: next) { session.program.seek(to: time) }
    }

    // MARK: Tracks

    public func addTrack(_ kind: TrackKind) {
        session.editTimeline(kind == .video ? "Add Video Track" : "Add Audio Track") { _ = $0.addTrack(kind) }
    }

    /// Deletes the targeted tracks, keeping at least one of each kind.
    public func deleteTargetedTracks() {
        guard let timeline else { return }
        let targeted = timeline.targetedAddresses
        guard !targeted.isEmpty else { return }
        session.editTimeline(targeted.count == 1 ? "Delete Track" : "Delete Tracks") { timeline in
            // Highest index first, so earlier addresses stay valid.
            for address in targeted.sorted(by: { $0.index > $1.index }) { timeline.removeTrack(address) }
        }
    }

    // MARK: Transitions

    /// The default transition of a kind.
    public static func defaultTransitionID(_ kind: TrackKind) -> String {
        kind == .video ? BuiltIn.crossDissolve : BuiltIn.constantPowerCrossfade
    }

    /// ⌘D / ⇧⌘D: the default transition at both ends of each selected clip of `kind`, or with none, at the
    /// edit nearest the playhead on the targeted tracks of `kind`. Returns how many were added.
    @discardableResult
    public func applyDefaultTransition(_ kind: TrackKind) -> Int {
        guard let timeline else { return 0 }
        var targets: [(TrackAddress, MediaTime)] = []
        for clip in selectedClips {
            guard let found = timeline.locate(clip.id), found.address.kind == kind else { continue }
            targets += [(found.address, clip.start), (found.address, clip.end)]
        }
        if targets.isEmpty {
            let addresses = targetedTracks(kind)
            let time = playhead
            if let nearest = timeline.editPoints(on: addresses).min(by: { abs(($0 - time).ticks) < abs(($1 - time).ticks) }) {
                targets = addresses.filter { address in
                    timeline[address]?.clips.contains { $0.start == nearest || $0.end == nearest } ?? false
                }.map { ($0, nearest) }
            }
        }
        return addTransitions(targets, typeID: Self.defaultTransitionID(kind),
                              name: kind == .video ? "Apply Video Transition" : "Apply Audio Transition", selects: true)
    }

    /// ⇧D: default transitions at both ends of each selected clip, of each clip's kind.
    @discardableResult
    public func applyDefaultTransitionsToSelection() -> Int {
        guard let timeline else { return 0 }
        var targets: [(TrackAddress, MediaTime, String)] = []
        for clip in selectedClips {
            guard let address = timeline.locate(clip.id)?.address else { continue }
            let typeID = Self.defaultTransitionID(address.kind)
            targets += [(address, clip.start, typeID), (address, clip.end, typeID)]
        }
        guard !targets.isEmpty else { return 0 }
        var count = 0
        let duration = transitionDuration
        session.editTimeline("Apply Default Transitions") { timeline in
            for (address, cut, typeID) in targets where timeline.addTransition(typeID: typeID, at: cut, on: address, duration: duration) != nil {
                count += 1
            }
        }
        return count
    }

    /// Adds `typeID` at an edit point (a transition dropped on a cut, or double-clicked in the effects
    /// browser) with its own default duration, and selects it.
    @discardableResult
    public func addTransition(_ typeID: String, at cut: MediaTime, on address: TrackAddress) -> Bool {
        addTransitions([(address, cut)], typeID: typeID, name: "Apply Transition", selects: true) > 0
    }

    private func addTransitions(_ targets: [(TrackAddress, MediaTime)], typeID: String, name: String, selects: Bool) -> Int {
        guard !targets.isEmpty else {
            session.statusMessage = "There's no edit point on a targeted track."
            return 0
        }
        var count = 0
        let duration = EffectCatalog.transition(for: typeID)?.defaultDuration ?? transitionDuration
        var added: UUID?
        session.editTimeline(name) { timeline in
            for (address, cut) in targets {
                if let id = timeline.addTransition(typeID: typeID, at: cut, on: address, duration: duration) { count += 1; added = id }
            }
        }
        if count == 0 { session.statusMessage = "There's no room for a transition there." }
        if selects, count == 1, let added { session.selectedTransitionID = added; session.selectedClipIDs = [] }
        return count
    }

    // MARK: Marks (In and Out)

    /// I: the In mark of `target` at its playhead.
    public func markIn(_ target: MonitorTarget) { setMark(target, in: engine(target).currentTime, out: nil, setIn: true, setOut: false) }
    public func markOut(_ target: MonitorTarget) { setMark(target, in: nil, out: outTime(target), setIn: false, setOut: true) }

    /// ⌥I, ⌥O, ⌥X.
    public func clearMarks(_ target: MonitorTarget, in clearIn: Bool, out clearOut: Bool) {
        setMark(target, in: nil, out: nil, setIn: clearIn, setOut: clearOut)
    }

    /// X: In and Out around the selected clips under the playhead, or the topmost clip under the playhead
    /// on the targeted tracks.
    public func markClip() {
        guard let timeline else { return }
        var clips = selectedClips.filter { $0.range.contains(playhead) }
        if clips.isEmpty {
            let targets = targetedTracks().sorted { ($0.kind == .video ? -$0.index : 1000 + $0.index) < ($1.kind == .video ? -$1.index : 1000 + $1.index) }
            if let clip = timeline.clipsUnder(playhead, on: targets).first { clips = [clip] }
        }
        if clips.isEmpty { clips = selectedClips }
        guard let start = clips.map(\.start).min(), let end = clips.map(\.end).max() else {
            session.statusMessage = "There's no clip under the playhead to mark."
            return
        }
        setMark(.program, in: start, out: end, setIn: true, setOut: true)
    }

    /// `/`: In and Out around the selected clips.
    public func markSelection() {
        let clips = selectedClips
        guard let start = clips.map(\.start).min(), let end = clips.map(\.end).max() else { return }
        setMark(.program, in: start, out: end, setIn: true, setOut: true)
    }

    /// ⇧I / ⇧O. An Out mark is exclusive (it sits at the end of the last marked frame), so ⇧O shows
    /// that last frame.
    public func goToMark(_ target: MonitorTarget, out: Bool) {
        let time: MediaTime?
        switch target {
        case .program: time = out ? timeline?.outPoint : timeline?.inPoint
        case .source:
            let asset = session.sourceAssetID.flatMap { session.project.asset($0) }
            time = out ? asset?.markOut : asset?.markIn
        }
        guard let time else { return }
        let rate = target == .program ? timeline?.frameRate : sourceRate
        engine(target).seek(to: out ? max(time - (rate?.frameDuration ?? .zero), .zero) : time)
    }

    /// The marks `target` has: (In, Out).
    public func marks(_ target: MonitorTarget) -> (MediaTime?, MediaTime?) {
        switch target {
        case .program: return (timeline?.inPoint, timeline?.outPoint)
        case .source:
            let asset = session.sourceAssetID.flatMap { session.project.asset($0) }
            return (asset?.markIn, asset?.markOut)
        }
    }

    public func engine(_ target: MonitorTarget) -> PlaybackEngine { target == .program ? session.program : session.source }

    var sourceRate: FrameRate? {
        session.sourceAssetID.flatMap { session.project.asset($0) }?.info.video?.frameRate ?? .fps30
    }

    /// Out marks sit at the end of the frame under the playhead, so marking In and Out on one frame
    /// marks that one frame.
    private func outTime(_ target: MonitorTarget) -> MediaTime {
        let time = engine(target).currentTime
        let rate = target == .program ? (timeline?.frameRate ?? .fps30) : (sourceRate ?? .fps30)
        return rate.time(ofFrame: rate.frameIndex(at: time) + 1)
    }

    private func setMark(_ target: MonitorTarget, in newIn: MediaTime?, out newOut: MediaTime?, setIn: Bool, setOut: Bool) {
        let name = setIn && setOut ? (newIn == nil ? "Clear In and Out" : "Mark Clip") : setIn ? (newIn == nil ? "Clear In" : "Mark In")
            : (newOut == nil ? "Clear Out" : "Mark Out")
        switch target {
        case .program:
            guard timeline != nil else { return }
            session.editTimeline(name) { timeline in
                if setIn { timeline.inPoint = newIn }
                if setOut { timeline.outPoint = newOut }
                // An In after the Out (or the reverse) moves the other mark out of the way.
                if let a = timeline.inPoint, let b = timeline.outPoint, a >= b {
                    if setIn && !setOut { timeline.outPoint = nil } else if setOut && !setIn { timeline.inPoint = nil }
                }
            }
        case .source:
            guard let id = session.sourceAssetID else { return }
            session.edit(name) { project in
                guard let index = project.assets.firstIndex(where: { $0.id == id }) else { return }
                if setIn { project.assets[index].markIn = newIn }
                if setOut { project.assets[index].markOut = newOut }
                if let a = project.assets[index].markIn, let b = project.assets[index].markOut, a >= b {
                    if setIn && !setOut { project.assets[index].markOut = nil } else if setOut && !setIn { project.assets[index].markIn = nil }
                }
            }
        }
    }

    // MARK: Markers

    /// M: a marker at the playhead (selects nothing, changes no clip), unless one is there already.
    @discardableResult
    public func addMarker(name: String = "", color: LabelColor = .green) -> UUID? {
        guard let timeline else { return nil }
        let time = timeline.frameRate.floor(playhead)
        guard !timeline.markers.contains(where: { $0.time == time }) else {
            session.statusMessage = "There's already a marker here."
            return nil
        }
        let marker = Marker(time: time, name: name, color: color)
        session.editTimeline("Add Marker") { _ = $0.addMarker(marker) }
        return marker.id
    }

    public func marker(after: Bool) -> Marker? {
        guard let timeline else { return nil }
        return after ? timeline.nextMarker(after: playhead) : timeline.previousMarker(before: playhead)
    }

    /// ⇧M / ⇧⌘M.
    public func goToMarker(next: Bool) {
        if let marker = marker(after: next) { session.program.seek(to: marker.time) }
    }

    /// ⌥M: removes the marker at the playhead.
    public func clearMarkerAtPlayhead() {
        guard let timeline else { return }
        let frame = timeline.frameRate.frameIndex(at: playhead)
        guard let marker = timeline.markers.first(where: { timeline.frameRate.frameIndex(at: $0.time) == frame }) else { return }
        session.editTimeline("Clear Marker") { $0.removeMarker(marker.id) }
    }

    /// ⌥⌘M.
    public func clearAllMarkers() {
        guard timeline?.markers.isEmpty == false else { return }
        session.editTimeline("Clear All Markers") { $0.removeAllMarkers() }
    }

    public func updateMarker(_ id: UUID, _ body: (inout Marker) -> Void) {
        session.editTimeline("Edit Marker") { $0.updateMarker(id, body) }
    }

    // MARK: Frame holds and through edits

    /// Add Frame Hold: cuts the clip at `time` and holds that frame for the rest of it. Selects the held part.
    public func addFrameHold(_ clipID: UUID, at time: MediaTime) {
        var held: UUID?
        session.editTimeline("Add Frame Hold") { held = $0.addFrameHold(clipID, at: time) }
        if let held { session.selectedClipIDs = [held] }
    }

    /// Insert Frame Hold Segment: two seconds of the frame at `time`, rippling what follows.
    public func insertFrameHoldSegment(_ clipID: UUID, at time: MediaTime) {
        var segment: UUID?
        session.editTimeline("Insert Frame Hold Segment") { segment = $0.insertFrameHoldSegment(clipID, at: time) }
        if let segment { session.selectedClipIDs = [segment] }
    }

    public func clearFrameHold(_ ids: Set<UUID>) {
        session.editTimeline("Clear Frame Hold") { $0.clearFrameHold(ids) }
    }

    /// The through edits (cuts that change nothing on screen) at either end of the given clips, as Core
    /// names them: by their right-hand clip.
    public func throughEdits(touching ids: Set<UUID>) -> Set<UUID> {
        guard let timeline else { return [] }
        return Set(timeline.throughEdits().filter { right in
            guard !ids.contains(right) else { return true }
            guard let found = timeline.locate(right), found.index > 0, let track = timeline[found.address] else { return false }
            return ids.contains(track.clips[found.index - 1].id)
        })
    }

    /// Join Through Edits: merges the through edits at the selected clips' ends.
    public func joinThroughEdits() {
        let rights = throughEdits(touching: session.selectedClipIDs)
        guard !rights.isEmpty else { return }
        session.editTimeline("Join Through Edits") { _ = $0.joinThroughEdits(rights) }
        session.selectedClipIDs = session.selectedClipIDs.filter { session.timeline?.clip($0) != nil }
    }

    // MARK: Toggles

    public func toggleSnapping() {
        session.isSnappingEnabled.toggle()
        session.statusMessage = session.isSnappingEnabled ? "Snapping on" : "Snapping off"
    }

    public func toggleLinkedSelection() { session.isLinkedSelectionEnabled.toggle() }
}
