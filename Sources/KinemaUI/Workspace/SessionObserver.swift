// OWNER: App workstream (W7). Watches the session once and hands each panel only the facts it shows
// (AGENTS.md "SwiftUI observation rule"). A timeline drag previews through `session.project` on every mouse
// move; this turns that into: the timeline panel's `projectDidChange` (every change, next turn of the run
// loop), AppKit listeners (monitor overlays, scrub bars), and SwiftUI facts that are assigned only when
// they really differ (assets, bins, sequences) or at most 30 times a second (the inspector's clip).
import AppKit
import KinemaCore
import Observation

/// A sequence as the project panel lists it.
nonisolated public struct SequenceSummary: Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var settings: TimelineSettings
    public var duration: MediaTime
}

/// What the project panel shows.
@MainActor @Observable
public final class ProjectFacts {
    public internal(set) var assets: [MediaAsset] = []
    public internal(set) var bins: [Bin] = []
    public internal(set) var sequences: [SequenceSummary] = []
    public internal(set) var activeTimelineID: UUID?
    public internal(set) var sourceAssetID: UUID?
    public internal(set) var offlineAssetIDs: Set<UUID> = []
    public internal(set) var projectName = ""
    public init() {}
}

/// What the inspector shows: the selected clips (one of each kind leads), or the selected transition,
/// or with nothing selected the active sequence's settings.
@MainActor @Observable
public final class InspectorFacts {
    /// The leading clips as of the last refresh. Not observed: a value scrub changes these on every
    /// refresh, and the inspector's structure must not re-render for it. Views observe `videoShape` /
    /// `audioShape` (what the structure shows) and each row its own `ParamCell`.
    @ObservationIgnored public internal(set) var videoClip: Clip?
    @ObservationIgnored public internal(set) var audioClip: Clip?
    /// What the inspector's structure shows of each leading clip; changes when sections, effects, names,
    /// speed, fades or a title change, not when a parameter's value does.
    public internal(set) var videoShape: ClipShape?
    public internal(set) var audioShape: ClipShape?
    /// Every selected clip's id, for edits that apply to all of them.
    public internal(set) var videoClipIDs: Set<UUID> = []
    public internal(set) var audioClipIDs: Set<UUID> = []
    public internal(set) var transition: ClipTransition?
    public internal(set) var transitionTrack: TrackAddress?
    public internal(set) var timelineID: UUID?
    public internal(set) var timelineName = ""
    public internal(set) var settings = TimelineSettings()
    /// The leading video clip's picture size (its media's, or the frame's for generated clips).
    public internal(set) var videoSourceSize = PixelSize.hd1080
    /// The frame the values are read at. Changes while paused (and with a cap while scrubbing) only when
    /// an inspected value is animated, so playback never re-evaluates the inspector per frame.
    public internal(set) var time: MediaTime = .zero
    public init() {}

    public var hasSelection: Bool { videoShape != nil || audioShape != nil || transition != nil }

    @ObservationIgnored private var cells: [CellKey: ParamCell] = [:]
    private struct CellKey: Hashable { var clip: UUID; var target: ParamTarget }

    /// The observable value of `target` on `clip` (made on first use), so a row re-renders only when its
    /// own value changes.
    public func cell(for clip: Clip, target: ParamTarget) -> ParamCell {
        let key = CellKey(clip: clip.id, target: target)
        if let cell = cells[key] { return cell }
        let cell = ParamCell(animated: clip.animatedValue(target), timing: ClipTiming(clip))
        cells[key] = cell
        return cell
    }

    /// Brings every cell up to date with the inspected clips, dropping cells of clips no longer inspected.
    func updateCells() {
        let clips = [videoClip, audioClip].compactMap { $0 }
        let live = Set(clips.map(\.id))
        cells = cells.filter { live.contains($0.key.clip) }
        for (key, cell) in cells {
            guard let clip = clips.first(where: { $0.id == key.clip }) else { continue }
            let animated = clip.animatedValue(key.target)
            if cell.animated != animated { cell.animated = animated }
            let timing = ClipTiming(clip)
            if cell.timing != timing { cell.timing = timing }
        }
    }
}

/// One inspected parameter's value, observed by its row alone.
@MainActor @Observable
public final class ParamCell {
    public internal(set) var animated: AnimatedValue? {
        didSet {
            let now = animated?.isAnimated ?? false
            if now != isAnimated { isAnimated = now }
            let times = animated?.keyframes.map(\.time) ?? []
            if times != keyframeTimes { keyframeTimes = times }
        }
    }
    var timing: ClipTiming
    /// Whether the value has keyframes: changes only when animation is switched on or off, so the inspector's
    /// structure (which shows a keyframe lane under animated rows) can follow it without following the value.
    public private(set) var isAnimated: Bool
    /// The keyframes' times (source time): changes when keyframes are added, removed or moved, not when the
    /// value at one changes. The keyframe buttons follow this.
    public private(set) var keyframeTimes: [MediaTime]
    init(animated: AnimatedValue?, timing: ClipTiming) {
        self.animated = animated
        self.timing = timing
        isAnimated = animated?.isAnimated ?? false
        keyframeTimes = animated?.keyframes.map(\.time) ?? []
    }
}

/// What the inspector's structure shows of a clip (everything but its parameters' values).
public struct ClipShape: Equatable, Sendable {
    public struct Effect: Equatable, Sendable {
        public var id: UUID
        public var typeID: String
        public var isEnabled: Bool
    }
    public var id: UUID
    public var name: String
    public var range: TimeRange
    /// The content for titles and mattes (their editors show it); other kinds only by kind.
    public var content: ClipContent?
    public var contentKind: String
    public var effects: [Effect]
    public var blendMode: KinemaCore.BlendMode
    public var speed: Double
    public var isReversed: Bool
    public var fadeIn: MediaTime
    public var fadeOut: MediaTime

    public init(_ clip: Clip) {
        id = clip.id
        name = clip.name
        range = clip.range
        switch clip.content {
        case .title, .solid: content = clip.content
        default: content = nil
        }
        contentKind = "\(clip.content)".prefix(while: { $0 != "(" }).description
        effects = clip.effects.map { Effect(id: $0.id, typeID: $0.typeID, isEnabled: $0.isEnabled) }
        blendMode = clip.blendMode
        speed = clip.speed
        isReversed = clip.isReversed
        fadeIn = clip.fadeIn
        fadeOut = clip.fadeOut
    }
}

@MainActor
public final class SessionObserver {
    public let session: EditorSession
    public let project = ProjectFacts()
    public let inspector = InspectorFacts()

    /// Called with the project after every change (and every drag preview), for the timeline panel.
    public var onProjectChange: ((Project) -> Void)?
    private var listeners: [UUID: () -> Void] = [:]
    private var pending = false
    private var inspectorPending = false
    private var lastInspectorRefresh = 0.0
    private var timeObservation: AnyObject?
    private var stateObservation: AnyObject?
    private var timePending = false

    public init(session: EditorSession) {
        self.session = session
        refreshAll()
        track()
        timeObservation = session.program.observeTime { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.timeChanged() } }
        }
        // When playback stops, the inspector shows the frame it stopped on.
        stateObservation = session.program.observeState { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.session.program.isPlaying else { return }
                    self.set(\.time, self.session.program.currentTime)
                }
            }
        }
    }

    /// Registers an AppKit view's redraw for every change. Keep the token; dropping it unregisters.
    public func addListener(_ body: @escaping () -> Void) -> ObserverToken {
        let id = UUID()
        listeners[id] = body
        return ObserverToken { [weak self] in self?.listeners[id] = nil }
    }

    private func track() {
        withObservationTracking {
            _ = session.project
            _ = session.selectedClipIDs
            _ = session.selectedTransitionID
            _ = session.activeTimelineID
            _ = session.sourceAssetID
            // The program monitor's box shows only for the selection and text tools.
            _ = session.tool
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { BenchProbe.measure("session observer (monitors, inspector, project facts)") { self?.changed() } } }
        }
    }

    private func changed() {
        guard !pending else { return }
        pending = true
        defer { pending = false }
        track()
        onProjectChange?(session.project)
        BenchProbe.measure("project facts") { refreshProject() }
        BenchProbe.measure("listeners (monitors)") { for listener in listeners.values { listener() } }
        scheduleInspectorRefresh()
    }

    public func refreshAll() {
        refreshProject()
        refreshInspector()
        onProjectChange?(session.project)
    }

    private func refreshProject() {
        let current = session.project
        if project.assets != current.assets {
            project.assets = current.assets
            let offline = OfflineMedia.shared(for: session.services.media)
            let assets = current.assets
            project.offlineAssetIDs = offline.offline(among: assets)
            offline.check(assets) { [weak self] in
                guard let self, self.session.project.assets == assets else { return }
                let now = offline.offline(among: assets)
                if self.project.offlineAssetIDs != now { self.project.offlineAssetIDs = now }
            }
        }
        if project.bins != current.bins { project.bins = current.bins }
        if project.projectName != current.name { project.projectName = current.name }
        let sequences = current.timelines.map { SequenceSummary(id: $0.id, name: $0.name, settings: $0.settings, duration: $0.duration) }
        if project.sequences != sequences { project.sequences = sequences }
        if project.activeTimelineID != session.activeTimelineID { project.activeTimelineID = session.activeTimelineID }
        if project.sourceAssetID != session.sourceAssetID { project.sourceAssetID = session.sourceAssetID }
    }

    /// At most 30 inspector refreshes a second, the last change always landing.
    private func scheduleInspectorRefresh() {
        let now = CACurrentMediaTime()
        let wait = lastInspectorRefresh + 1.0 / 30 - now
        guard wait > 0 else { BenchProbe.measure("inspector facts") { refreshInspector(settling: false) }; return }
        guard !inspectorPending else { return }
        inspectorPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                self?.inspectorPending = false
                BenchProbe.measure("inspector facts") { self?.refreshInspector(settling: false) }
            }
        }
    }

    /// Debounces clip moves: while a clip only moves in time (a timeline drag), the inspector shows nothing
    /// that changes, so the facts catch up once the moves pause.
    private var settleWork: DispatchWorkItem?

    private static func onlyMoved(_ a: Clip?, _ b: Clip?) -> Bool {
        guard var a, let b, a != b else { return false }
        a.start = b.start
        return a == b
    }

    public func refreshInspector() { BenchProbe.measure("inspector facts") { refreshInspector(settling: false) } }

    private func refreshInspector(settling: Bool) {
        lastInspectorRefresh = CACurrentMediaTime()
        let timeline = session.timeline
        let selected = session.selectedClipIDs
        let (video, audio) = timeline.map { selectedClips(selected, in: $0) } ?? ([], [])
        func movedOrSame(_ old: Clip?, _ new: Clip?) -> Bool { old == new || Self.onlyMoved(old, new) }
        let moved = Self.onlyMoved(inspector.videoClip, video.first) || Self.onlyMoved(inspector.audioClip, audio.first)
        if !settling, moved, movedOrSame(inspector.videoClip, video.first), movedOrSame(inspector.audioClip, audio.first) {
            settleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refreshInspector(settling: true) } }
            settleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
            return
        }
        inspector.videoClip = video.first
        inspector.audioClip = audio.first
        set(\.videoShape, video.first.map(ClipShape.init))
        set(\.audioShape, audio.first.map(ClipShape.init))
        inspector.updateCells()
        set(\.videoClipIDs, Set(video.map(\.id)))
        set(\.audioClipIDs, Set(audio.map(\.id)))
        var transition: ClipTransition?
        var address: TrackAddress?
        if let id = session.selectedTransitionID, let timeline {
            for candidate in timeline.trackAddresses {
                if let found = timeline[candidate]?.transitions.first(where: { $0.id == id }) { transition = found; address = candidate; break }
            }
        }
        set(\.transition, transition)
        set(\.transitionTrack, address)
        set(\.timelineID, timeline?.id)
        set(\.timelineName, timeline?.name ?? "")
        set(\.settings, timeline?.settings ?? TimelineSettings())
        if let clip = video.first, let timeline {
            set(\.videoSourceSize, SessionCommands(session).pictureSize(of: clip, frame: timeline.settings.size))
        }
        set(\.time, session.program.currentTime)
    }

    /// Where each selected clip was last found, so a refresh during a drag or scrub (the same clips, at
    /// or near the same places) looks them up instead of searching every track.
    private var selectedLocations: [UUID: (address: TrackAddress, index: Int)] = [:]

    /// The selected clips, video and audio, in track order then time order (the first of each leads).
    private func selectedClips(_ selected: Set<UUID>, in timeline: Timeline) -> ([Clip], [Clip]) {
        guard !selected.isEmpty else { selectedLocations = [:]; return ([], []) }
        var found: [(address: TrackAddress, index: Int, clip: Clip)] = []
        var missing = false
        for id in selected {
            if let place = selectedLocations[id], let track = timeline[place.address], place.index < track.clips.count,
               track.clips[place.index].id == id {
                found.append((place.address, place.index, track.clips[place.index]))
            } else {
                missing = true
                break
            }
        }
        if missing {
            found = []
            for address in timeline.trackAddresses {
                guard let track = timeline[address] else { continue }
                for (index, clip) in track.clips.enumerated() where selected.contains(clip.id) { found.append((address, index, clip)) }
            }
            selectedLocations = Dictionary(found.map { ($0.clip.id, ($0.address, $0.index)) }, uniquingKeysWith: { a, _ in a })
        }
        found.sort { ($0.address.kind == .video ? 0 : 1, $0.address.index, $0.index) < ($1.address.kind == .video ? 0 : 1, $1.address.index, $1.index) }
        return (found.filter { $0.address.kind == .video }.map(\.clip), found.filter { $0.address.kind == .audio }.map(\.clip))
    }

    private func set<V: Equatable>(_ key: ReferenceWritableKeyPath<InspectorFacts, V>, _ value: V) {
        if inspector[keyPath: key] != value { inspector[keyPath: key] = value }
    }

    private func timeChanged() {
        guard !timePending else { return }
        let animated = [inspector.videoClip, inspector.audioClip].contains { clip in
            guard let clip else { return false }
            return clip.transform.position.isAnimated || clip.transform.scale.isAnimated || clip.transform.rotation.isAnimated
                || clip.transform.anchor.isAnimated || clip.transform.opacity.isAnimated || clip.volume.isAnimated || clip.pan.isAnimated
                || clip.transform.cropLeft.isAnimated || clip.transform.cropTop.isAnimated || clip.transform.cropRight.isAnimated
                || clip.transform.cropBottom.isAnimated || clip.effects.contains { $0.params.values.contains(where: \.isAnimated) }
        }
        guard animated, !session.program.isPlaying else { return }
        timePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 20) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timePending = false
                self.set(\.time, self.session.program.currentTime)
            }
        }
    }
}

/// Unregisters a listener when released.
public final class ObserverToken {
    private let cancel: @MainActor () -> Void
    init(_ cancel: @escaping @MainActor () -> Void) { self.cancel = cancel }
    deinit { MainActor.assumeIsolated { cancel() } }
}
