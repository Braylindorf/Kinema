// OWNER: Timeline workstream. The timeline panel: tools palette, track headers, time ruler, the Metal clip
// area with its input layer, the zoom/scroll bar and the audio meters, all computing from one
// `TimelineLayout`. The workspace hosts it and calls `projectDidChange(_:)` after every edit and during
// drags. Nothing here is SwiftUI: the playhead and meters move every frame without invalidating anything.
//
// Design plan (Aurora, working tool):
//   Job: arrange and trim a sequence. Direction: calm neutral chrome, clips are the colour.
//   Order: the clips and the playhead (what is where, where am I) → the ruler (when) → the track
//   headers (which track, is it live) → tools, zoom bar and meters at the edges.
//   Exceptions (AGENTS.md): 28pt-class controls in headers and palette; data colours on clips.
import AppKit
import KinemaCore
import KinemaEngine
import KinemaMedia
import Observation

/// How the view follows the playhead during playback.
public enum TimelineAutoScroll: String, CaseIterable, Sendable {
    /// Jump a page when the playhead reaches the right edge.
    case page
    /// Keep the playhead still in the middle and move the clips under it.
    case smooth
    case off
}

/// What a trim, slip or slide is showing, for the program monitor's two-up view (W7 may adopt it).
public struct TimelineTrimPreview: Sendable, Equatable {
    /// The timeline times of the frames either side of the edit being changed.
    public var outgoingFrame: MediaTime?
    public var incomingFrame: MediaTime?
    /// The change so far and the clip's new duration.
    public var delta: MediaTime
    public var duration: MediaTime
}

public final class TimelinePanelView: NSView {
    public let session: EditorSession

    // MARK: Parts
    let toolsPalette: TimelineToolsPalette
    let headerCorner: TimelineHeaderCorner
    let headers: TrackHeadersView
    let ruler: TimelineRulerView
    let clipView: TimelineClipView
    let inputView: TimelineInputView
    let zoomBar: TimelineZoomBar
    let meters: AudioMetersView
    let hud = TimelineHUD()
    let emptyLabel = NSTextField(labelWithString: "Import media (⌘I), then double-click it or drag it here to start a sequence.")
    private let playheadLayer = CALayer()
    private let playheadHead = CAShapeLayer()

    // MARK: View state
    /// Zoom (points per second) and the time at the clip area's left edge.
    public internal(set) var pointsPerSecond: Double = 40
    public internal(set) var startTime: MediaTime = .zero
    /// The divider's position as a share of the track area (video above, audio below).
    public internal(set) var dividerFraction: CGFloat = 0.5
    /// True once the divider has been dragged; until then it splits the height by the tracks' content, so
    /// both groups fit whenever the panel is tall enough.
    private var dividerPlacedByHand = false
    public internal(set) var videoOffset: CGFloat = 0
    public internal(set) var audioOffset: CGFloat = 0
    public var autoScroll: TimelineAutoScroll = .page
    /// Called while trimming, slipping or sliding (nil when it ends). For the program monitor.
    public var onTrimPreview: ((TimelineTrimPreview?) -> Void)?
    /// Where copy and paste go (tests use a private one so they never touch the user's clipboard).
    public var clipboard: KinemaClipboard = .shared
    /// The default transition length at a frame rate (the workspace passes Settings' value).
    public var transitionDuration: (FrameRate) -> MediaTime = { $0.time(ofFrame: $0.timecodeBase) }
    /// How long a dropped still lasts (the workspace passes Settings' value).
    public var stillDuration = MediaTime(seconds: 5)
    /// The tools palette at the left edge (View ▸ Tools Palette).
    public var showsToolsPalette = true { didSet { if showsToolsPalette != oldValue { toolsPalette.isHidden = !showsToolsPalette; needsLayout = true } } }
    /// The audio meters at the right edge (View ▸ Audio Meters).
    public var showsMeters = true { didSet { if showsMeters != oldValue { meters.isHidden = !showsMeters; needsLayout = true } } }

    /// The timeline shown (the session's active one, possibly a drag preview), always read live.
    var timeline: Timeline? { session.timeline }
    /// The timeline as of the last `projectDidChange`, for drawing and layout. AppKit tracks `@Observable`
    /// reads made in `draw(_:)` and `layout()` and invalidates the view when they change; reading the
    /// session there would redraw the ruler, zoom bar and headers on every drag or scrub preview even when
    /// nothing they show changed. This copy isn't observable, so they redraw only when told to.
    private(set) var drawnTimeline: Timeline?
    /// Track count and heights last laid out, to notice when tracks change.
    private var trackSignature: [Double] = []
    private var lastProject: Project?
    private(set) var assetsByID: [UUID: MediaAsset] = [:]
    private(set) var offlineAssets: Set<UUID> = []
    private var checkedAssets: Set<UUID> = []
    private var shownTimelineID: UUID?
    private var shownRulerFacts: RulerFacts?
    var overlay = TimelineOverlay() { didSet { if overlay != oldValue { clipView.requestFrame() } } }
    /// A marquee's selection while it is being drawn (committed to the session on mouse-up).
    var liveSelection: Set<UUID>? { didSet { if liveSelection != oldValue { clipView.requestFrame() } } }
    /// A gap selected by clicking it (Delete ripple-deletes it).
    var selectedGap: (address: TrackAddress, range: TimeRange)?
    var gesture: TimelineGesture?
    var lastPointer: CGPoint?
    var lastModifiers: NSEvent.ModifierFlags = []
    /// ⌘-clicking the same edge twice cycles ripple → roll.
    var commandEdgeCycle: (clipID: UUID, edge: TrimEdge, roll: Bool)?
    var autoscrollTimer: Timer?
    /// Edit points picked for a multi-edit trim (⇧-click edges): a trim that grabs one of them moves them all.
    var selectedEdits: Set<EditPoint> = [] { didSet { if selectedEdits != oldValue { clipView.requestFrame() } } }
    /// A selection made by ⌥-clicking one clip of a linked pair: edits on it leave the partners alone.
    var singlePick: Set<UUID>?
    private var palette: TimelinePalette?

    private var timeObservation: EngineObservation?
    private var stateObservation: EngineObservation?
    private var lastPlayheadTime: MediaTime = .zero

    public init(session: EditorSession) {
        self.session = session
        toolsPalette = TimelineToolsPalette(session: session)
        headerCorner = TimelineHeaderCorner(session: session)
        headers = TrackHeadersView(session: session)
        ruler = TimelineRulerView()
        clipView = TimelineClipView(frame: .zero)
        inputView = TimelineInputView()
        zoomBar = TimelineZoomBar()
        meters = AudioMetersView(engine: session.program)
        super.init(frame: NSRect(x: 0, y: 0, width: 1200, height: 360))
        wantsLayer = true
        layer?.masksToBounds = true
        for view in [clipView, inputView, ruler, headers, headerCorner, toolsPalette, zoomBar, meters] as [NSView] { addSubview(view) }
        emptyLabel.font = Theme.nsLabelFont
        emptyLabel.textColor = Theme.NS.muted
        emptyLabel.alignment = .center
        addSubview(emptyLabel)
        hud.onChange = { [weak self] in self?.hudChanged() }
        playheadLayer.zPosition = 10
        playheadHead.zPosition = 11
        layer?.addSublayer(playheadLayer)
        layer?.addSublayer(playheadHead)

        inputView.panel = self
        ruler.panel = self
        headers.panel = self
        zoomBar.panel = self
        toolsPalette.panel = self
        headerCorner.panel = self
        clipView.makeInput = { [weak self] in self?.sceneInput() }

        timeObservation = session.program.observeTime { [weak self] time in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.playheadDidMove(time) } }
        }
        stateObservation = session.program.observeState { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.playbackStateDidChange() } }
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Timeline")
        projectDidChange(session.project)
        observeSession()
    }

    /// Follows the session's rarely changing facts (the project, the selection, the tool, snapping), so
    /// the panel stays current when another panel changes them, whether or not the host calls
    /// `projectDidChange`. Observation fires before the change lands, so the refresh hops to the next turn.
    private func observeSession() {
        withObservationTracking {
            _ = session.project
            _ = session.selectedClipIDs
            _ = session.selectedTransitionID
            _ = session.tool
            _ = session.isSnappingEnabled
            _ = session.isLinkedSelectionEnabled
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    BenchProbe.measure("timeline panel") {
                        self.projectDidChange(self.session.project)
                        self.observeSession()
                    }
                }
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("TimelinePanelView is created in code") }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }
    public override func becomeFirstResponder() -> Bool { window?.makeFirstResponder(inputView) ?? false }

    // MARK: Project

    /// Called after every edit (and during drags) with the project now shown.
    public func projectDidChange(_ project: Project) {
        let next = session.timeline
        drawnTimeline = next
        // Called by the host and by the panel's own observation: the second call for the same project
        // only redraws (the selection or tool may be what changed).
        if let lastProject, lastProject == project, next?.id == shownTimelineID {
            headerCorner.refresh()
            toolsPalette.refresh()
            clipView.requestFrame()
            return
        }
        lastProject = project
        refreshAssets(project, thorough: true)
        let changedTimeline = next?.id != shownTimelineID
        let signature = (next?.videoTracks ?? []).map(\.height) + [-1] + (next?.audioTracks ?? []).map(\.height)
        let tracksChanged = signature != trackSignature
        trackSignature = signature
        shownTimelineID = next?.id
        clipView.renderer?.thumbnails.media = session.services.media
        clipView.renderer?.waveforms.media = session.services.media
        if changedTimeline {
            selectedGap = nil
            if let next, frame.width > 0 { zoomToFit(next) }
        }
        emptyLabel.isHidden = next != nil
        if tracksChanged || changedTimeline { fitDivider(); clampOffsets(); needsLayout = true }
        headers.reload()
        // The ruler and zoom bar redraw only when what they show changed (not on every drag or scrub preview).
        let rulerFacts = RulerFacts(next)
        if rulerFacts != shownRulerFacts || changedTimeline {
            shownRulerFacts = rulerFacts
            ruler.needsDisplay = true
            zoomBar.needsDisplay = true
        }
        headerCorner.refresh()
        toolsPalette.refresh()
        updatePlayhead()
        clipView.requestFrame()
    }

    /// The readout goes into the clip area's frame (see `TimelineHUD`).
    private func hudChanged() {
        let area = clipAreaFrame
        overlay.hud = hud.isHidden ? nil : TimelineHUD.Shown(text: hud.text, frame: hud.frame.offsetBy(dx: -area.minX, dy: -area.minY))
    }

    /// What the ruler and the zoom bar draw from the timeline (beyond the view's zoom and scroll).
    struct RulerFacts: Equatable {
        var inPoint: MediaTime?
        var outPoint: MediaTime?
        var duration: MediaTime
        var rate: FrameRate?
        var markers: [Marker]

        init(_ timeline: Timeline?) {
            inPoint = timeline?.inPoint
            outPoint = timeline?.outPoint
            duration = timeline?.duration ?? .zero
            rate = timeline?.frameRate
            markers = timeline?.markers ?? []
        }
    }

    /// Keeps the asset lookup current. `thorough` compares every asset; otherwise only the count.
    private func refreshAssets(_ project: Project, thorough: Bool) {
        guard assetsByID.count != project.assets.count || (thorough && project.assets.contains(where: { assetsByID[$0.id] != $0 })) else { return }
        assetsByID = Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // A file that has gone missing shows as offline. Checked once per asset (not per drag frame).
        let unchecked = project.assets.filter { !checkedAssets.contains($0.id) }
        guard !unchecked.isEmpty else { return }
        checkedAssets.formUnion(unchecked.map(\.id))
        let offline = OfflineMedia.shared(for: session.services.media)
        offline.check(unchecked) { [weak self] in
            guard let self else { return }
            let found = offline.offline(among: unchecked)
            guard !found.isSubset(of: self.offlineAssets) else { return }
            self.offlineAssets.formUnion(found)
            self.clipView.requestFrame()
        }
    }

    // MARK: Geometry

    var clipAreaFrame: CGRect {
        let x = toolsWidth + Theme.Timeline.headerWidth
        let y = Theme.Timeline.rulerHeight
        return CGRect(x: x, y: y, width: max(bounds.width - x - metersWidth, 1),
                      height: max(bounds.height - y - Theme.Timeline.zoomBarHeight, 1))
    }

    private var toolsWidth: CGFloat { showsToolsPalette ? Theme.Timeline.toolsWidth : 0 }
    private var metersWidth: CGFloat { showsMeters ? Theme.Timeline.metersWidth : 0 }

    /// The shared geometry, in clip-area coordinates.
    public var layoutModel: TimelineLayout {
        let area = clipAreaFrame
        let dividerY = ((area.height - TimelineLayout.dividerHeight) * dividerFraction).rounded()
        let shown = drawnTimeline
        let heights = (shown?.videoTracks.map { CGFloat($0.height) } ?? [], shown?.audioTracks.map { CGFloat($0.height) } ?? [])
        return TimelineLayout(size: area.size, pointsPerSecond: pointsPerSecond, start: startTime, dividerY: dividerY,
                              videoOffset: videoOffset, audioOffset: audioOffset, videoHeights: heights.0, audioHeights: heights.1)
    }

    public override func layout() { BenchProbe.measure("timeline panel layout") { layoutContents() } }

    private func layoutContents() {
        super.layout()
        let area = clipAreaFrame
        let tools = toolsWidth
        let headerWidth = Theme.Timeline.headerWidth
        toolsPalette.frame = CGRect(x: 0, y: 0, width: tools, height: bounds.height)
        headerCorner.frame = CGRect(x: tools, y: 0, width: headerWidth, height: Theme.Timeline.rulerHeight)
        headers.frame = CGRect(x: tools, y: area.minY, width: headerWidth, height: area.height + Theme.Timeline.zoomBarHeight)
        ruler.frame = CGRect(x: area.minX, y: 0, width: area.width, height: Theme.Timeline.rulerHeight)
        clipView.frame = area
        inputView.frame = area
        zoomBar.frame = CGRect(x: area.minX, y: area.maxY, width: area.width, height: Theme.Timeline.zoomBarHeight)
        meters.frame = CGRect(x: area.maxX, y: 0, width: metersWidth, height: bounds.height)
        emptyLabel.sizeToFit()
        emptyLabel.frame = CGRect(x: area.minX + Theme.space4, y: area.midY - emptyLabel.frame.height / 2,
                                  width: max(area.width - Theme.space5, 10), height: emptyLabel.frame.height)
        if let timeline = drawnTimeline, shownTimelineID == timeline.id, !didFitOnce, area.width > 1 {
            didFitOnce = true
            zoomToFit(timeline)
        }
        fitDivider()
        clampOffsets()
        headers.reload()
        updatePlayhead()
        clipView.requestFrame()
    }
    private var didFitOnce = false

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        palette = nil
        shownPlayhead = nil
        updatePlayhead()
        ruler.needsDisplay = true
        headers.reload()
        clipView.requestFrame()
    }

    func sceneInput() -> SceneInput? {
        guard let timeline else { return nil }
        refreshAssets(session.project, thorough: false)
        if palette == nil { palette = TimelinePalette(appearance: effectiveAppearance) }
        return SceneInput(layout: layoutModel, timeline: timeline, assets: assetsByID, offlineAssets: offlineAssets,
                          selectedClips: liveSelection ?? session.selectedClipIDs, selectedTransition: session.selectedTransitionID,
                          palette: palette!, scale: window?.backingScaleFactor ?? 2, overlay: overlay,
                          showsVideoRubberBands: session.tool == .pen, selectedEdits: selectedEdits)
    }

    /// Redraws everything that depends on the view state (after a scroll or zoom).
    func viewStateDidChange() {
        ruler.needsDisplay = true
        zoomBar.needsDisplay = true
        headers.reposition()
        updatePlayhead()
        clipView.requestFrame()
    }

    // MARK: Scroll and zoom

    /// The furthest the left edge can scroll: the sequence's end, leaving half a view of room.
    var maxStartTime: MediaTime {
        let end = max(drawnTimeline?.duration ?? .zero, MediaTime(seconds: 1))
        return max(.zero, end - layoutModel.duration(ofWidth: clipAreaFrame.width * 0.5))
    }

    public func scroll(toStart time: MediaTime) {
        let clamped = min(max(time, .zero), maxStartTime)
        guard clamped != startTime else { return }
        startTime = clamped
        viewStateDidChange()
    }

    /// Scrolls a track group vertically (positive shows lower audio tracks / higher video tracks).
    public func scrollTracks(_ kind: TrackKind, by delta: CGFloat) {
        if kind == .video { videoOffset += delta } else { audioOffset += delta }
        clampOffsets()
        viewStateDidChange()
    }

    /// Splits the track area between video and audio in proportion to their content (unless the divider
    /// was placed by hand), so a sequence whose tracks fit shows all of them with nothing cut off.
    func fitDivider() {
        guard !dividerPlacedByHand, let timeline = drawnTimeline else { return }
        let video = timeline.videoTracks.reduce(0) { $0 + $1.height }
        let audio = timeline.audioTracks.reduce(0) { $0 + $1.height }
        guard video + audio > 0 else { return }
        let area = clipAreaFrame.height - TimelineLayout.dividerHeight
        // When both fit, give the spare room to audio (video sits on the divider, so spare room above it is empty).
        let fraction = area >= CGFloat(video + audio) ? (CGFloat(video) + 2) / max(area, 1) : CGFloat(video / (video + audio))
        dividerFraction = min(max(fraction, 0.2), 0.8)
    }

    func clampOffsets() {
        let layout = layoutModel
        videoOffset = min(max(videoOffset, 0), layout.maxOffset(.video))
        audioOffset = min(max(audioOffset, 0), layout.maxOffset(.audio))
    }

    /// Moves the divider (a drag on it): from then on it stays where the person put it.
    public func setDividerFraction(_ fraction: CGFloat) {
        dividerPlacedByHand = true
        dividerFraction = min(max(fraction, 0.08), 0.92)
        clampOffsets()
        viewStateDidChange()
    }

    /// Zooms to `pointsPerSecond`, keeping the time under `anchorX` (clip-area x) in place.
    public func zoom(to newValue: Double, aboutX anchorX: CGFloat? = nil) {
        let rate = timeline?.frameRate ?? .fps30
        let clamped = min(max(newValue, TimelineLayout.minPointsPerSecond), TimelineLayout.maxPointsPerSecond(for: rate))
        guard clamped != pointsPerSecond else { return }
        let anchor = anchorX ?? playheadAnchorX()
        let zoomed = layoutModel.zoomed(to: clamped, about: anchor)
        pointsPerSecond = clamped
        startTime = min(zoomed.start, maxStartTime)
        viewStateDidChange()
    }

    /// Zoom in/out about the playhead when it is visible, else the middle.
    private func playheadAnchorX() -> CGFloat {
        let x = layoutModel.x(for: session.program.currentTime)
        return x >= 0 && x <= clipAreaFrame.width ? x : clipAreaFrame.width / 2
    }

    public func zoomIn() { zoom(to: pointsPerSecond * 1.5) }
    public func zoomOut() { zoom(to: pointsPerSecond / 1.5) }

    /// Shows the whole sequence.
    public func zoomToFit() { if let timeline { zoomToFit(timeline) } }

    private func zoomToFit(_ timeline: Timeline) {
        let width = clipAreaFrame.width
        guard width > 40 else { return }
        let duration = max(timeline.duration.seconds, 10)
        let rate = timeline.frameRate
        pointsPerSecond = min(max(Double(width - 40) / duration, TimelineLayout.minPointsPerSecond), TimelineLayout.maxPointsPerSecond(for: rate))
        startTime = .zero
        viewStateDidChange()
    }

    // MARK: Playhead

    private func playheadDidMove(_ time: MediaTime) {
        lastPlayheadTime = time
        if session.program.isPlaying { followPlayhead(time) }
        updatePlayhead()
        headerCorner.showTime(time)
    }

    private func playbackStateDidChange() {
        meters.isMetering = session.program.isPlaying
    }

    /// Keeps the playhead in view while playing.
    private func followPlayhead(_ time: MediaTime) {
        let layout = layoutModel
        let x = layout.x(for: time)
        let width = clipAreaFrame.width
        switch autoScroll {
        case .off: return
        case .page:
            if x > width - 2 || x < 0 { scroll(toStart: time - layout.duration(ofWidth: width * 0.05)) }
        case .smooth:
            if x > width / 2 || x < 0 { scroll(toStart: time - layout.duration(ofWidth: width / 2)) }
        }
    }

    /// Moves the playhead layer (no clip redraw: the clips don't change when only the playhead moves).
    func updatePlayhead() {
        let area = clipAreaFrame
        let time = session.program.currentTime
        let x = area.minX + layoutModel.x(for: time)
        let visible = drawnTimeline != nil && x >= area.minX - 1 && x <= area.maxX + 1
        let appearance = effectiveAppearance
        let scale = window?.backingScaleFactor ?? 2
        let pixelX = (x * scale).rounded() / scale
        // Called after every edit and drag preview as well as every played frame: touch the layers only when
        // the playhead really moved.
        let facts = PlayheadFacts(x: pixelX, visible: visible, bottom: area.maxY, appearance: appearance.name)
        guard facts != shownPlayhead else { return }
        shownPlayhead = facts
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let color = Theme.NS.playhead.cgColor(in: appearance)
        playheadLayer.isHidden = !visible
        playheadHead.isHidden = !visible
        playheadLayer.backgroundColor = color
        // One point wide, starting on the frame boundary (the line sits inside the frame it shows).
        playheadLayer.frame = CGRect(x: pixelX, y: Theme.Timeline.rulerHeight - 8, width: 1, height: area.maxY - Theme.Timeline.rulerHeight + 8)
        let head = CGMutablePath()
        let size: CGFloat = 6
        let centre = pixelX + 0.5
        head.move(to: CGPoint(x: centre - size, y: Theme.Timeline.rulerHeight - 12))
        head.addLine(to: CGPoint(x: centre + size, y: Theme.Timeline.rulerHeight - 12))
        head.addLine(to: CGPoint(x: centre + size, y: Theme.Timeline.rulerHeight - 6))
        head.addLine(to: CGPoint(x: centre, y: Theme.Timeline.rulerHeight))
        head.addLine(to: CGPoint(x: centre - size, y: Theme.Timeline.rulerHeight - 6))
        head.closeSubpath()
        playheadHead.path = head
        playheadHead.fillColor = color
        CATransaction.commit()
    }

    private struct PlayheadFacts: Equatable {
        var x: CGFloat
        var visible: Bool
        var bottom: CGFloat
        var appearance: NSAppearance.Name
    }
    private var shownPlayhead: PlayheadFacts?

    /// The playhead's x in the panel's coordinates (nil when off screen), for tests and the snapshot.
    public var playheadX: CGFloat? {
        guard !playheadLayer.isHidden else { return nil }
        return playheadLayer.frame.midX
    }

    // MARK: Self-test and snapshots

    /// Frames the clip area has drawn (on screen, or off screen in tests).
    public var presentedFrameCount: Int { clipView.presentedFrameCount }

    /// CPU seconds spent building and encoding the last clip-area frame.
    public var lastFrameCPUSeconds: Double { clipView.lastFrameCPUSeconds }

    /// True when nothing is scheduled: no frame waiting, no meter link, no thumbnail or waveform loads.
    public var isIdle: Bool {
        !clipView.isFramePending && !meters.isMetering && autoscrollTimer == nil
            && (clipView.renderer?.thumbnails.inFlightCount ?? 0) == 0 && (clipView.renderer?.waveforms.inFlightCount ?? 0) == 0
    }

    /// Bytes the thumbnail and waveform caches hold, and their budgets.
    public var cacheUsage: (thumbnails: Int, thumbnailBudget: Int, waveforms: Int, waveformBudget: Int) {
        guard let renderer = clipView.renderer else { return (0, 0, 0, 0) }
        return (renderer.thumbnails.residentBytes, renderer.thumbnails.budgetBytes, renderer.waveforms.residentBytes, renderer.waveforms.budgetBytes)
    }

    /// The whole panel drawn off screen at `scale`, Metal clip area included (`cacheDisplay` can't see
    /// Metal content, so the clip area's own offscreen image is drawn into the capture).
    public func snapshotImage(scale: CGFloat = 2) -> CGImage? {
        layoutSubtreeIfNeeded()
        let width = Int((bounds.width * scale).rounded())
        let height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        // Flip so drawing uses the panel's top-left origin.
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            context.setFillColor(Theme.NS.bg.cgColor)
            context.fill(bounds)
        }
        for view in subviews where !view.isHidden && view !== clipView && view !== inputView {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            rep.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let image = rep.cgImage else { continue }
            draw(image, in: view.frame, context: context)
        }
        if let clips = clipView.renderImage(scale: scale) { draw(clips, in: clipView.frame, context: context) }
        meters.drawSnapshot(in: context, frame: meters.frame)
        if !playheadLayer.isHidden {
            context.setFillColor(playheadLayer.backgroundColor ?? .black)
            context.fill(playheadLayer.frame)
            if let path = playheadHead.path {
                context.addPath(path)
                context.setFillColor(playheadHead.fillColor ?? .black)
                context.fillPath()
            }
        }
        return context.makeImage()
    }

    private func draw(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        // Images draw bottom-up; undo the flip for this rect.
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    isolated deinit {
        autoscrollTimer?.invalidate()
    }
}
