// OWNER: App workstream (W7). The main window's arrangement: Project/Effects (tabbed) left, the Source and
// Program monitors side by side, the inspector right, the timeline across the bottom (its tools palette and
// meters are inside the panel), and the status bar at the very bottom. AppKit split views (resizable, the
// sizes remembered per workspace preset), panels collapse by hiding, and presets rearrange them.
import AppKit
import KinemaCore
import KinemaEngine
import Observation
import SwiftUI

/// A split view with the theme's one-point dividers and a comfortable grab area.
final class WorkspaceSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 1 }
    override var dividerColor: NSColor { Theme.NS.line }
}

@MainActor
public final class WorkspaceView: NSView, NSSplitViewDelegate {
    public let session: EditorSession
    public let state: WorkspaceState
    public let observer: SessionObserver
    public let activity: EngineActivity
    public let queue: ExportJobs
    public let actions: WorkspaceActions
    let thumbnails: ProjectThumbnails
    let projectActions: ProjectPanelActions

    let vertical = WorkspaceSplitView()
    let top = WorkspaceSplitView()
    let left: NSHostingView<AnyView>
    let source: MonitorView
    let program: MonitorView
    let inspector: NSHostingView<AnyView>
    public let timeline: TimelinePanelView
    let status: NSHostingView<AnyView>

    private var applying = false
    private var pendingLayout: WorkspaceLayout?
    private var stateTracking = false

    public init(session: EditorSession, state: WorkspaceState, queue: ExportJobs, actions: WorkspaceActions, openQueue: @escaping () -> Void) {
        self.session = session
        self.state = state
        self.queue = queue
        self.actions = actions
        observer = SessionObserver(session: session)
        activity = EngineActivity(session: session)
        thumbnails = ProjectThumbnails(media: session.services.media)
        projectActions = ProjectPanelActions(session: session, state: state)
        projectActions.workspaceActions = actions
        left = ProbedHostingView(rootView: AnyView(LeftPaneView(session: session, state: state, observer: observer, thumbnails: thumbnails,
                                                               actions: projectActions, library: .shared)), probe: "project panel")
        source = MonitorView(session: session, target: .source, state: state, observer: observer)
        program = MonitorView(session: session, target: .program, state: state, observer: observer)
        inspector = ProbedHostingView(rootView: AnyView(InspectorView(session: session, facts: observer.inspector, observer: observer, state: state,
                                                                     library: .shared)), probe: "inspector")
        timeline = TimelinePanelView(session: session)
        status = ProbedHostingView(rootView: AnyView(StatusBar(session: session, queue: queue, activity: activity, openQueue: openQueue)), probe: "status bar")
        super.init(frame: NSRect(x: 0, y: 0, width: 1440, height: 900))
        for host in [left, inspector, status] as [NSView] {
            (host as? NSHostingView<AnyView>)?.sizingOptions = []
        }
        assemble()
        // The timeline panel follows the session itself (`observeSession`); handing it every change from the
        // observer too would run its refresh twice per drag preview.
        timeline.projectDidChange(session.project)
        actions.timelinePanel = { [weak self] in self?.timeline }
        timeline.onTrimPreview = { [weak self] preview in self?.program.showTrimPreview(preview) }
        let settings = actions.settings
        timeline.transitionDuration = { settings.transitionDuration(at: $0) }
        timeline.stillDuration = settings.stillDuration
        applyTimelineChrome()
        trackState()
        apply(state.layout(for: state.preset))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("WorkspaceView is created in code") }

    public override var isFlipped: Bool { true }

    private func assemble() {
        top.isVertical = true
        top.dividerStyle = .thin
        top.delegate = self
        vertical.isVertical = false
        vertical.dividerStyle = .thin
        vertical.delegate = self
        for view in [left, source, program, inspector] as [NSView] { top.addSubview(view) }
        vertical.addSubview(top)
        vertical.addSubview(timeline)
        addSubview(vertical)
        addSubview(status)
        // Lower holding priority = gives up space first. The monitors take window resizes.
        top.setHoldingPriority(.init(260), forSubviewAt: 0)
        top.setHoldingPriority(.init(200), forSubviewAt: 1)
        top.setHoldingPriority(.init(200), forSubviewAt: 2)
        top.setHoldingPriority(.init(260), forSubviewAt: 3)
        vertical.setHoldingPriority(.init(200), forSubviewAt: 0)
        vertical.setHoldingPriority(.init(250), forSubviewAt: 1)
    }

    /// Follows the workspace choices that change the arrangement.
    private func trackState() {
        withObservationTracking {
            _ = state.showsToolsPalette
            _ = state.showsAudioMeters
            _ = state.programZoom
            _ = state.sourceZoom
            _ = state.showsSafeMargins
            _ = state.showsPlaybackStatistics
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.applyTimelineChrome()
                    self.source.applyZoom()
                    self.program.applyZoom()
                    self.program.overlay.refresh(force: true)
                    self.program.applyStatistics()
                    self.trackState()
                }
            }
        }
    }

    // MARK: Layout

    public override func layout() { BenchProbe.measure("workspace layout") { layoutContents() } }

    private func layoutContents() {
        super.layout()
        let statusHeight = Theme.statusHeight
        vertical.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - statusHeight, 0))
        status.frame = NSRect(x: 0, y: bounds.height - statusHeight, width: bounds.width, height: statusHeight)
        if let pending = pendingLayout, bounds.width > 0, bounds.height > 0 {
            pendingLayout = nil
            vertical.layoutSubtreeIfNeeded()
            place(pending)
        }
    }

    /// The View menu's toggles for the timeline panel's own tools palette and meters.
    private func applyTimelineChrome() {
        timeline.showsToolsPalette = state.showsToolsPalette
        timeline.showsMeters = state.showsAudioMeters
    }

    /// Rearranges for `layout` (a preset's remembered or default arrangement).
    public func apply(_ layout: WorkspaceLayout) {
        state.leftTab = layout.leftTab
        left.isHidden = layout.leftCollapsed
        source.isHidden = layout.sourceCollapsed
        inspector.isHidden = layout.inspectorCollapsed
        pendingLayout = layout
        needsLayout = true
        if bounds.width > 0 { layoutSubtreeIfNeeded() }
    }

    private func place(_ layout: WorkspaceLayout) {
        applying = true
        defer { applying = false }
        let width = top.bounds.width
        let height = vertical.bounds.height
        guard width > 0, height > 0 else { pendingLayout = layout; return }
        // Frames side by side (a collapsed pane is zero wide), then let the split view settle its dividers.
        let divider = top.dividerThickness
        let leftWidth = left.isHidden ? 0 : min(max(layout.leftWidth, 200), width * 0.35)
        let inspectorWidth = inspector.isHidden ? 0 : min(max(layout.inspectorWidth, Theme.inspectorMinWidth), width * 0.35)
        let monitors = max(width - leftWidth - inspectorWidth - divider * 3, 320)
        let sourceWidth = source.isHidden ? 0 : (monitors * layout.sourceFraction).rounded()
        let programWidth = monitors - sourceWidth
        var x: CGFloat = 0
        for (view, w) in [(left as NSView, leftWidth), (source, sourceWidth), (program, programWidth), (inspector, inspectorWidth)] {
            view.frame = NSRect(x: x, y: 0, width: w, height: top.bounds.height)
            x += w + divider
        }
        let bottomHeight = (height * layout.timelineFraction).rounded()
        top.frame.size.height = height - bottomHeight - vertical.dividerThickness
        vertical.setPosition(height - bottomHeight - vertical.dividerThickness, ofDividerAt: 0)
        top.adjustSubviews()
        // A collapsed pane throws off the split view's proportional adjustment: put the outer panes back
        // at their widths (the monitors take what's left).
        if !left.isHidden { top.setPosition(leftWidth, ofDividerAt: 0) }
        if !inspector.isHidden { top.setPosition(width - inspectorWidth - divider, ofDividerAt: 2) }
    }

    /// The arrangement as it is now, to remember for the preset.
    func currentLayout() -> WorkspaceLayout {
        var layout = state.layout(for: state.preset)
        let monitors = (source.isHidden ? 0 : source.frame.width) + program.frame.width
        layout.leftWidth = left.isHidden ? layout.leftWidth : left.frame.width
        layout.leftCollapsed = left.isHidden
        layout.sourceCollapsed = source.isHidden
        layout.sourceFraction = source.isHidden || monitors <= 0 ? layout.sourceFraction : source.frame.width / monitors
        layout.inspectorWidth = inspector.isHidden ? layout.inspectorWidth : inspector.frame.width
        layout.inspectorCollapsed = inspector.isHidden
        if vertical.bounds.height > 0 { layout.timelineFraction = timeline.frame.height / vertical.bounds.height }
        layout.leftTab = state.leftTab
        return layout
    }

    /// Shows a hidden panel and gives it focus.
    public func reveal(_ panel: WorkspacePanel) {
        var layout = currentLayout()
        switch panel {
        case .project, .effects, .scopes, .mixer: layout.leftCollapsed = false; layout.leftTab = panel
        case .source: layout.sourceCollapsed = false
        case .inspector: layout.inspectorCollapsed = false
        default: break
        }
        apply(layout)
        state.remember(layout, for: state.preset)
        let view: NSView? = switch panel {
        case .timeline: timeline
        case .program: program.overlay
        case .source: source.overlay
        default: nil
        }
        if let view { window?.makeFirstResponder(view) }
        state.focusedPanel = panel
    }

    /// Collapses or shows a panel (the panel menu's toggles).
    public func toggle(_ panel: WorkspacePanel) {
        var layout = currentLayout()
        switch panel {
        case .project, .effects, .scopes, .mixer: layout.leftCollapsed.toggle()
        case .source: layout.sourceCollapsed.toggle()
        case .inspector: layout.inspectorCollapsed.toggle()
        default: return
        }
        apply(layout)
        state.remember(layout, for: state.preset)
    }

    /// Applies the current preset's remembered arrangement (after Window ▸ Workspaces).
    public func presetChanged() {
        apply(state.layout(for: state.preset))
    }

    // MARK: Focus

    /// The panel that contains `view`.
    func panel(containing view: NSView?) -> WorkspacePanel? {
        var current = view
        while let candidate = current {
            if candidate === timeline { return .timeline }
            if candidate === source { return .source }
            if candidate === program { return .program }
            if candidate === inspector { return .inspector }
            if candidate === left { return state.leftTab }
            current = candidate.superview
        }
        return nil
    }

    // MARK: Split view delegate

    /// The narrowest each top pane may be (a collapsed one takes no room).
    private func minimumWidth(of view: NSView) -> CGFloat {
        if view.isHidden { return 0 }
        if view === left { return 200 }
        if view === inspector { return Theme.inspectorMinWidth }
        if view === program { return 320 }
        return 160
    }

    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        if splitView === vertical { return 200 }
        return proposedMinimumPosition + minimumWidth(of: splitView.subviews[index])
    }

    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        if splitView === vertical { return splitView.bounds.height - 160 }
        return proposedMaximumPosition - minimumWidth(of: splitView.subviews[index + 1])
    }

    /// A window resize goes to the monitors (and the timeline's height to both rows); the side panes keep
    /// the widths the person gave them.
    public func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        guard splitView === top else { return true }
        return view === source || view === program
    }

    public func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === left || subview === source || subview === inspector
    }

    public func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect,
                          ofDividerAt dividerIndex: Int) -> NSRect {
        // A one-point line, a seven-point grab area.
        splitView.isVertical ? drawnRect.insetBy(dx: -3, dy: 0) : drawnRect.insetBy(dx: 0, dy: -3)
    }

    public func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !applying, window != nil, pendingLayout == nil, bounds.width > 0 else { return }
        // Remember the arrangement the person left for this preset (after the drag settles).
        rememberWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.state.remember(self.currentLayout(), for: self.state.preset)
            }
        }
        rememberWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private var rememberWork: DispatchWorkItem?
}

/// The left column: Project and Effects tabs (and Scopes in the Color workspace, the Mixer in the Audio one).
struct LeftPaneView: View {
    let session: EditorSession
    @Bindable var state: WorkspaceState
    let observer: SessionObserver
    private var facts: ProjectFacts { observer.project }
    let thumbnails: ProjectThumbnails
    let actions: ProjectPanelActions
    let library: EffectLibrary

    private var tabs: [WorkspacePanel] {
        if state.preset == .color || state.leftTab == .scopes { return [.scopes, .project, .effects] }
        if state.preset == .audio || state.leftTab == .mixer { return [.mixer, .project, .effects] }
        return [.project, .effects]
    }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader {
                HStack(spacing: 0) {
                    ForEach(tabs, id: \.self) { tab in
                        PanelTab(title: tab.title, isSelected: state.leftTab == tab, isFocused: state.focusedPanel == tab) {
                            state.leftTab = tab
                            state.focusedPanel = tab
                        }
                    }
                }
            } trailing: {
                if state.leftTab == .project {
                    IconButton(symbol: "folder.badge.plus", help: "New bin (⌘/)", size: 26) {
                        NSApp.sendAction(#selector(WorkspaceActions.newBin(_:)), to: nil, from: nil)
                    }
                    IconButton(symbol: "square.and.arrow.down", help: "Import media (⌘I)", size: 26) {
                        NSApp.sendAction(#selector(WorkspaceActions.importMedia(_:)), to: nil, from: nil)
                    }
                }
            }
            switch state.leftTab {
            case .effects: EffectsBrowserView(session: session, state: state, library: library)
            case .scopes: ScopesPanelView(session: session, state: state)
            case .mixer: MixerPanelView(session: session, observer: observer)
            default: ProjectPanelView(session: session, state: state, facts: facts, thumbnails: thumbnails, actions: actions)
            }
        }
        .background(Theme.surface)
    }
}
