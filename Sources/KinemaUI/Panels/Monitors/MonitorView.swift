// OWNER: App workstream (W7). The source and program monitors. AppKit throughout the per-frame path: the
// engine's frames go straight to the `ViewerView`'s sink, and its clock moves the readout, the scrub bar's
// playhead and (for animated clips) the overlay, coalesced to one main-thread update per display frame.
// SwiftUI draws only the header and the button row, which change when playback starts or stops.
import AppKit
import KinemaCore
import KinemaEngine
import KinemaRender
import Observation
import SwiftUI

/// What a monitor's button row shows; changes when playback starts, stops or loops.
@MainActor @Observable
final class TransportFacts {
    var isPlaying = false
    var loops = false
    var droppedFrames = 0
    var hasContent = false
}

@MainActor
final class MonitorView: NSView {
    let session: EditorSession
    let target: MonitorTarget
    let state: WorkspaceState
    let observer: SessionObserver
    let viewer = ViewerView()
    let overlay: MonitorOverlayView
    let scrubBar = ScrubBarView()
    let waveform: MonitorWaveformView
    let stats = PlaybackStatsView()
    let twoUp = TrimTwoUpView()
    private let readout = TimecodeField()
    private let durationLabel = NSTextField(labelWithString: "")
    private let droppedLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let header: NSHostingView<AnyView>
    private let transport: NSHostingView<AnyView>
    let facts = TransportFacts()

    private var frameObservation: EngineObservation?
    private var timeObservation: EngineObservation?
    private var stateObservation: EngineObservation?
    private var listener: ObserverToken?
    private let timeFlag = CoalescingFlag()

    var engine: PlaybackEngine { target == .program ? session.program : session.source }

    init(session: EditorSession, target: MonitorTarget, state: WorkspaceState, observer: SessionObserver) {
        self.session = session
        self.target = target
        self.state = state
        self.observer = observer
        overlay = MonitorOverlayView(session: session, target: target, state: state)
        waveform = MonitorWaveformView(media: session.services.media)
        let facts = self.facts
        header = ProbedHostingView(rootView: AnyView(MonitorHeader(target: target, state: state, project: observer.project, session: session)),
                                   probe: "\(target == .program ? "program" : "source") monitor header")
        transport = ProbedHostingView(rootView: AnyView(MonitorTransport(target: target, session: session, state: state, facts: facts,
                                                                     project: observer.project)),
                                      probe: "\(target == .program ? "program" : "source") monitor transport")
        super.init(frame: .zero)
        wantsLayer = true
        overlay.viewer = viewer
        twoUp.engine = engine
        for view in [viewer, waveform, overlay, emptyLabel, scrubBar, readout, durationLabel, droppedLabel, header, transport] as [NSView] {
            addSubview(view)
        }
        header.sizingOptions = []
        transport.sizingOptions = []
        configureLabels()
        bind()
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("MonitorView is created in code") }

    override var isFlipped: Bool { true }

    private func configureLabels() {
        readout.font = Theme.nsMonitorReadoutFont
        readout.textColor = Theme.NS.accent
        readout.setAccessibilityLabel(target == .program ? "Program position" : "Source position")
        readout.onCommit = { [weak self] text in self?.typedTimecode(text) }
        readout.onAbandon = { [weak self] in self?.timeChanged(force: true) }
        durationLabel.font = Theme.nsSmallDataFont
        durationLabel.textColor = Theme.NS.muted
        durationLabel.alignment = .right
        durationLabel.toolTip = "Duration"
        droppedLabel.font = Theme.nsLabelFont
        droppedLabel.textColor = Theme.NS.danger
        droppedLabel.isHidden = true
        emptyLabel.font = Theme.nsBodyFont
        emptyLabel.textColor = Theme.NS.muted
        emptyLabel.alignment = .center
        emptyLabel.stringValue = target == .program ? "Import media (⌘I), then drag it to the timeline or double-click it."
                                                    : "Double-click a clip in the project panel to open it here."
        viewer.stageColor = Theme.NS.viewerStage.cgColor(in: effectiveAppearance)
        scrubBar.onSeek = { [weak self] time, scrub in self?.seek(time, scrub: scrub) }
        waveform.onSeek = { [weak self] time, scrub in self?.seek(time, scrub: scrub) }
    }

    private func bind() {
        let sink = viewer.frameSink
        frameObservation = engine.observeFrames { frame in sink.enqueue(frame) }
        let flag = timeFlag
        timeObservation = engine.observeTime { [weak self] _ in
            guard flag.raise() else { return }
            DispatchQueue.main.async {
                flag.lower()
                MainActor.assumeIsolated { self?.timeChanged() }
            }
        }
        stateObservation = engine.observeState { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.playbackChanged() } }
        }
        listener = observer.addListener { [weak self] in self?.refresh() }
    }

    // MARK: Updates

    /// After an edit, a selection change or a different clip in the source.
    func refresh() {
        let c = SessionCommands(session)
        var content = ScrubBarView.Content()
        if target == .program, let timeline = session.timeline {
            content = .init(duration: timeline.duration, rate: timeline.frameRate, inPoint: timeline.inPoint, outPoint: timeline.outPoint,
                            markers: timeline.markers)
            viewer.setPictureSize(timeline.settings.size)
        } else if target == .source, let asset = session.sourceAssetID.flatMap({ session.project.asset($0) }) {
            content = .init(duration: engine.duration, rate: c.sourceRate ?? .fps30, inPoint: asset.markIn, outPoint: asset.markOut)
            if let size = asset.info.video?.displaySize { viewer.setPictureSize(size) }
        }
        let asset = target == .source ? session.sourceAssetID.flatMap { session.project.asset($0) } : nil
        // A drag or a value scrub previews on every move: when nothing this monitor shows changed, only the
        // overlay (the selected clip's box) needs drawing.
        let shown = RefreshFacts(content: content, sourceAsset: asset?.id, hasTimeline: session.timeline != nil)
        if shown == lastRefresh {
            overlay.refresh()
            return
        }
        lastRefresh = shown
        scrubBar.content = content
        let audioOnly = asset.map { !$0.hasVideo } ?? false
        waveform.isHidden = !audioOnly
        waveform.show(audioOnly ? asset : nil)
        viewer.isHidden = audioOnly
        let hasContent = target == .program ? session.timeline != nil : session.sourceAssetID != nil
        emptyLabel.isHidden = hasContent
        if facts.hasContent != hasContent { facts.hasContent = hasContent }
        readout.textColor = hasContent ? Theme.NS.accent : Theme.NS.muted
        readout.isEditable = hasContent
        scrubBar.showsPlayhead = hasContent
        if !hasContent { viewer.display(nil) }
        let rate = content.rate
        var length = content.duration
        if let a = content.inPoint ?? (content.outPoint != nil ? .zero : nil), let b = content.outPoint ?? (content.inPoint != nil ? content.duration : nil), b > a {
            length = b - a
        }
        durationLabel.stringValue = hasContent ? Timecode.string(for: length, rate: rate) : ""
        durationLabel.toolTip = content.inPoint != nil || content.outPoint != nil ? "Duration from In to Out" : "Duration"
        timeChanged()
        overlay.refresh(force: true)
        applyZoom()
    }

    private struct RefreshFacts: Equatable {
        var content: ScrubBarView.Content
        var sourceAsset: UUID?
        var hasTimeline: Bool
    }
    private var lastRefresh: RefreshFacts?

    private func timeChanged(force: Bool = false) {
        let time = engine.currentTime
        scrubBar.time = time
        waveform.time = time
        if readout.currentEditor() == nil || force {
            let text = facts.hasContent ? Timecode.string(for: time, rate: scrubBar.content.rate) : "--:--:--:--"
            if readout.stringValue != text { readout.stringValue = text }
        }
        if target == .program, !session.selectedClipIDs.isEmpty { overlay.refresh() }
        if engine.isPlaying {
            let dropped = engine.droppedFrameCount
            if dropped != facts.droppedFrames { facts.droppedFrames = dropped; showDropped(dropped) }
        }
    }

    private func playbackChanged() {
        let playing = engine.isPlaying
        if facts.isPlaying != playing { facts.isPlaying = playing }
        if facts.loops != engine.loops { facts.loops = engine.loops }
        let dropped = engine.droppedFrameCount
        if dropped != facts.droppedFrames { facts.droppedFrames = dropped }
        showDropped(dropped)
        timeChanged()
    }

    private func showDropped(_ count: Int) {
        droppedLabel.isHidden = count == 0
        droppedLabel.stringValue = count == 1 ? "1 dropped frame" : "\(count) dropped frames"
        droppedLabel.toolTip = "Frames skipped during the last playback to keep sound and picture together."
    }

    /// The playback performance overlay follows `state.showsPlaybackStatistics` (program monitor only).
    func applyStatistics() {
        let shows = target == .program && state.showsPlaybackStatistics
        // Over the picture only while shown: nothing sits above the Metal viewer otherwise.
        if shows, stats.superview == nil { addSubview(stats, positioned: .above, relativeTo: overlay); needsLayout = true }
        stats.follow(shows ? engine : nil)
        if !shows { stats.removeFromSuperview() }
    }

    /// The timeline's trim, slip or slide: the frames either side two-up over the picture (nil ends it).
    func showTrimPreview(_ preview: TimelineTrimPreview?) {
        if let timeline = session.timeline {
            twoUp.rate = timeline.frameRate
            twoUp.pictureAspect = CGFloat(timeline.settings.size.width) / CGFloat(max(timeline.settings.size.height, 1))
        }
        if preview != nil, twoUp.superview == nil {
            addSubview(twoUp, positioned: .above, relativeTo: overlay)
            twoUp.frame = viewer.frame
        }
        twoUp.show(preview)
        if preview == nil { twoUp.removeFromSuperview() }
    }

    func applyZoom() {
        let zoom = target == .program ? state.programZoom : state.sourceZoom
        let wanted: ViewerView.Zoom = zoom.scale.map { .scale($0) } ?? .fit
        if viewer.zoom != wanted { viewer.zoom = wanted }
        overlay.refresh(force: true)
    }

    private func seek(_ time: MediaTime, scrub: Bool) {
        state.activeMonitor = target
        engine.seek(to: time, access: scrub ? .scrub : .exact)
    }

    private func typedTimecode(_ text: String) {
        let rate = scrubBar.content.rate
        if let time = TimecodeEntry.time(from: text, current: engine.currentTime, rate: rate) { engine.seek(to: time) }
        else { session.statusMessage = "“\(text)” isn't a timecode. Type hours:minutes:seconds:frames, or +/− an offset." }
        window?.makeFirstResponder(overlay)
        timeChanged()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        viewer.stageColor = Theme.NS.viewerStage.cgColor(in: effectiveAppearance)
        layer?.backgroundColor = Theme.NS.surface.cgColor(in: effectiveAppearance)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        viewDidChangeEffectiveAppearance()
    }

    // MARK: Layout

    override func layout() { BenchProbe.measure("monitor layout") { layoutContents() } }

    private func layoutContents() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let headerH = Theme.panelHeaderHeight, transportH = Theme.barHeight, scrubH = Theme.scrubBarHeight, infoH = Theme.monitorInfoHeight
        header.frame = NSRect(x: 0, y: 0, width: w, height: headerH)
        let bottom = h - transportH - scrubH - infoH
        let picture = NSRect(x: 0, y: headerH, width: w, height: max(bottom - headerH, 0))
        viewer.frame = picture
        waveform.frame = picture
        overlay.frame = picture
        twoUp.frame = picture
        stats.frame.origin = CGPoint(x: picture.minX + Theme.space2, y: picture.minY + Theme.space2)
        // The Color and Effects workspaces collapse the source monitor to zero
        // width. Insetting that rect produces CGRect.null with infinite origins.
        let labelWidth = max(0, picture.width - Theme.space5 * 2)
        if labelWidth > 0 {
            let available = NSRect(x: 0, y: 0, width: labelWidth, height: picture.height)
            let labelHeight = min(picture.height, emptyLabel.cell?.cellSize(forBounds: available).height ?? Theme.monitorInfoHeight)
            emptyLabel.frame = NSRect(x: Theme.space5, y: picture.midY - labelHeight / 2, width: labelWidth, height: labelHeight)
        } else {
            emptyLabel.frame = .zero
        }
        let readoutH: CGFloat = 20
        readout.frame = NSRect(x: Theme.space3 - 2, y: bottom + (infoH - readoutH) / 2, width: 130, height: readoutH)
        droppedLabel.frame = NSRect(x: readout.frame.maxX + Theme.space2, y: bottom + (infoH - 14) / 2, width: 130, height: 14)
        durationLabel.frame = NSRect(x: w - Theme.space3 - 110, y: bottom + (infoH - 14) / 2, width: 110, height: 14)
        scrubBar.frame = NSRect(x: 0, y: bottom + infoH, width: w, height: scrubH)
        transport.frame = NSRect(x: 0, y: h - transportH, width: w, height: transportH)
        // Not `refresh`: reading the session in `layout()` would make AppKit lay this view out again on every
        // drag preview. The box's facts don't depend on the layout; only where the picture sits does.
        overlay.needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        state.focusedPanel = target == .program ? .program : .source
        state.activeMonitor = target
        window?.makeFirstResponder(overlay)
    }

    /// For snapshots: the panel with the picture drawn in (`cacheDisplay` can't see layer contents set
    /// from an IOSurface).
    func compositePicture(into context: CGContext, rootHeight: CGFloat, origin: CGPoint) {
        guard !viewer.isHidden, let frame = viewer.currentFrame, let image = PixelBuffers.cgImage(from: frame.pixelBuffer) else { return }
        let rect = viewer.convert(viewer.pictureRect, to: nil)
        context.draw(image, in: CGRect(x: rect.minX - origin.x, y: rect.minY - origin.y, width: rect.width, height: rect.height))
    }
}

/// A one-shot flag between threads: the first `raise` since the last `lower` wins.
nonisolated final class CoalescingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() -> Bool { lock.withLock { defer { raised = true }; return !raised } }
    func lower() { lock.withLock { raised = false } }
}

/// The monitor's position readout: shows the playhead, and takes a typed timecode on click.
final class TimecodeField: NSTextField, NSTextFieldDelegate {
    var onCommit: ((String) -> Void)?
    /// Called when editing ends without Return (focus moved away): the field shows the time again.
    var onAbandon: (() -> Void)?
    private var committed = false

    init() {
        super.init(frame: .zero)
        isBezeled = false
        drawsBackground = false
        isEditable = true
        isSelectable = true
        focusRingType = .exterior
        lineBreakMode = .byClipping
        delegate = self
        toolTip = "Click to type a timecode (or +/− an offset) and press Return"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("TimecodeField is created in code") }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(insertNewline(_:)) { committed = true; onCommit?(textView.string); return true }
        if selector == #selector(cancelOperation(_:)) { window?.makeFirstResponder(nil); return true }
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if !committed { DispatchQueue.main.async { [weak self] in self?.onAbandon?() } }
        committed = false
    }
}

// MARK: - SwiftUI chrome

/// The monitor's title row: its name and what it shows, and the zoom, resolution and safe-margin choices.
struct MonitorHeader: View {
    let target: MonitorTarget
    @Bindable var state: WorkspaceState
    let project: ProjectFacts
    let session: EditorSession

    private var detail: String {
        if target == .program { return project.sequences.first { $0.id == project.activeTimelineID }?.name ?? "" }
        return project.assets.first { $0.id == project.sourceAssetID }?.name ?? ""
    }

    var body: some View {
        PanelHeader {
            PanelTitle(title: target == .program ? "Program" : "Source", detail: detail,
                       isFocused: state.focusedPanel == (target == .program ? .program : .source))
        } trailing: {
            Menu {
                ForEach(MonitorZoom.allCases, id: \.self) { zoom in
                    Button { setZoom(zoom) } label: { Text(zoom.title) }
                }
            } label: {
                Text((target == .program ? state.programZoom : state.sourceZoom).title).font(Theme.textLabel)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Zoom")
            if target == .program {
                Menu {
                    Button("Full") { setQuality(.full) }
                    Button("1/2") { setQuality(.half) }
                    Button("1/4") { setQuality(.quarter) }
                } label: {
                    Text(qualityTitle).font(Theme.textLabel)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Playback resolution: paused frames are always full resolution")
                Menu {
                    Toggle("Safe Margins", isOn: $state.showsSafeMargins)
                    Toggle("Playback Performance", isOn: $state.showsPlaybackStatistics)
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: Theme.iconMedium))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Monitor overlays: safe margins, dropped frames and playback performance")
                .accessibilityLabel("Monitor options")
            }
        }
    }

    @State private var quality = AppSettings.shared.playbackQuality

    private var qualityTitle: String {
        switch quality {
        case .full: "Full"
        case .half: "1/2"
        case .quarter: "1/4"
        }
    }

    private func setZoom(_ zoom: MonitorZoom) {
        if target == .program { state.programZoom = zoom } else { state.sourceZoom = zoom }
    }

    private func setQuality(_ value: PlaybackQuality) {
        quality = value
        session.program.quality = value
        session.source.quality = value
        AppSettings.shared.playbackQuality = value
    }
}

/// The monitor's button row.
struct MonitorTransport: View {
    let target: MonitorTarget
    let session: EditorSession
    let state: WorkspaceState
    let facts: TransportFacts
    /// Narrow facts (not `session.project`, which changes on every drag preview).
    let project: ProjectFacts

    private var engine: PlaybackEngine { target == .program ? session.program : session.source }
    private var commands: SessionCommands {
        SessionCommands(session, transitionDuration: AppSettings.shared.transitionDuration(at: session.timeline?.frameRate ?? .fps30))
    }
    private var none: String? { facts.hasContent ? nil : (target == .program ? "Open a sequence first." : "Open a clip in the source monitor first.") }

    var body: some View {
        // The full row when it fits; narrower monitors drop the secondary buttons (they stay in the menus).
        ViewThatFits(in: .horizontal) {
            row(.full)
            row(.compact)
            row(.minimal)
        }
        .padding(.horizontal, Theme.space2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }

    private enum Density { case full, compact, minimal }

    private func row(_ density: Density) -> some View {
        HStack(spacing: Theme.space1) {
            Spacer(minLength: 0)
            group {
                bracket("{", help: "Mark In (I)") { commands.markIn(target) }
                bracket("}", help: "Mark Out (O)") { commands.markOut(target) }
            }
            gap
            group {
                if density == .full {
                    IconButton(symbol: "arrow.left.to.line", help: "Go to In (⇧I)", disabledReason: none) { commands.goToMark(target, out: false) }
                }
                IconButton(symbol: "backward.frame.fill", help: "Step back one frame (←)", disabledReason: none) { focus(); engine.step(frames: -1) }
                IconButton(symbol: facts.isPlaying ? "pause.fill" : "play.fill", help: facts.isPlaying ? "Pause (Space)" : "Play (Space)",
                           disabledReason: none) { focus(); engine.playRange = nil; engine.togglePlayback() }
                IconButton(symbol: "forward.frame.fill", help: "Step forward one frame (→)", disabledReason: none) { focus(); engine.step(frames: 1) }
                if density == .full {
                    IconButton(symbol: "arrow.right.to.line", help: "Go to Out (⇧O)", disabledReason: none) { commands.goToMark(target, out: true) }
                    IconButton(symbol: "repeat", help: "Loop playback", isSelected: facts.loops, disabledReason: none) {
                        engine.loops.toggle()
                        facts.loops = engine.loops
                    }
                }
            }
            if density != .minimal {
                gap
                if target == .program {
                    IconButton(symbol: "arrow.up.to.line.compact", help: "Lift In to Out, leaving a gap (;)", disabledReason: none) {
                        commands.liftOrExtract(ripple: false)
                    }
                    IconButton(symbol: "arrow.up.and.line.horizontal.and.arrow.down", help: "Extract In to Out, closing the gap (')", disabledReason: none) {
                        commands.liftOrExtract(ripple: true)
                    }
                    if density == .full {
                        gap
                        IconButton(symbol: "camera", help: "Export frame (⇧E)", disabledReason: none) {
                            NSApp.sendAction(#selector(WorkspaceActions.exportFrame(_:)), to: nil, from: nil)
                        }
                    }
                } else {
                    IconButton(symbol: "arrow.down.right.and.arrow.up.left", help: "Insert into the sequence at the playhead (,)", disabledReason: none) {
                        commands.editFromSource(.insert, stillDuration: AppSettings.shared.stillDuration)
                    }
                    IconButton(symbol: "arrow.down.to.line.compact", help: "Overwrite the sequence at the playhead (.)", disabledReason: none) {
                        commands.editFromSource(.overwrite, stillDuration: AppSettings.shared.stillDuration)
                    }
                    if density == .full {
                        gap
                        dragHandle(symbol: "film", help: "Drag the picture only to the timeline", video: true, audio: false)
                        dragHandle(symbol: "waveform", help: "Drag the sound only to the timeline", video: false, audio: true)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity)
    }

    private var gap: some View { Rectangle().fill(Theme.line).frame(width: 1, height: 16).padding(.horizontal, Theme.space1) }

    @ViewBuilder private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0) { content() }
    }

    private func focus() {
        state.activeMonitor = target
    }

    private func bracket(_ glyph: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(glyph).font(.system(size: 15, weight: .medium, design: .monospaced))
        }
        .buttonStyle(KinemaIconButtonStyle())
        .help(none ?? help)
        .disabled(none != nil)
        .accessibilityLabel(help)
    }

    private func dragHandle(symbol: String, help: String, video: Bool, audio: Bool) -> some View {
        let asset = project.assets.first { $0.id == project.sourceAssetID }
        let available = asset.map { video ? $0.hasVideo : $0.hasAudio } ?? false
        return Image(systemName: symbol)
            .font(.system(size: Theme.iconMedium))
            .foregroundStyle(available ? Theme.fg : Theme.muted.opacity(0.6))
            .frame(width: Theme.hitMin, height: Theme.hitMin)
            .contentShape(Rectangle())
            .help(available ? help : (asset == nil ? "Open a clip in the source monitor first." : "This clip has no \(video ? "picture" : "sound")."))
            .accessibilityLabel(help)
            .onDrag {
                guard let id = asset?.id, available,
                      let data = try? JSONEncoder().encode(KinemaPasteboard.AssetDrag(assetID: id, includesVideo: video, includesAudio: audio)) else {
                    return NSItemProvider()
                }
                return KinemaPasteboard.itemProvider(KinemaPasteboard.asset, data: data)
            }
    }
}
