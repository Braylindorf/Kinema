// OWNER: App workstream (A1). The end of the main window's responder chain: every menu command the focused
// view didn't take arrives here. Timeline commands go to the hosted timeline panel when it implements
// them, else they're done through `SessionCommands` (the panel runs the same code). Validation says why a
// command can't run, in the item's tooltip (Aurora: disabled controls say why), with the same reasons the
// panel gives, and keeps titles live ("Undo Ripple Delete").
import AppKit
import KinemaCore
import KinemaEngine
import KinemaMedia

/// What the app layer does for File-menu and window commands.
@MainActor public protocol DocumentCommands: AnyObject {
    func newProject()
    func openProject()
    func saveProject()
    func saveProjectAs()
    func revertProject()
    func importMedia()
    func exportFrame()
    func showExportQueue()
    func showSettings()
    func showShortcuts()
    func revealInFinder()
    func relinkMedia()
    /// File ▸ Export ▸ Final Cut Pro XML / EDL (`tag` 0 = XML, 1 = EDL).
    func exportInterchange(_ format: InterchangeFormat)
    /// File ▸ Import Sequence (Final Cut Pro XML or EDL).
    func importInterchange()
}

/// The interchange files Kinema reads and writes (Core's FCP7 XML and CMX 3600 EDL).
public enum InterchangeFormat: Int, Sendable {
    case fcpXML, edl
}

@MainActor
public final class WorkspaceActions: NSResponder, NSMenuItemValidation {
    public var session: EditorSession
    public let state: WorkspaceState
    public let settings: AppSettings
    public let shuttle = Shuttle()
    public weak var documents: DocumentCommands?
    /// The hosted timeline panel, to forward timeline commands to when it implements them.
    public var timelinePanel: () -> NSResponder? = { nil }
    /// Called after the workspace preset or the panels change, so the window rearranges.
    public var onLayoutChange: () -> Void = {}

    public init(session: EditorSession, state: WorkspaceState, settings: AppSettings = .shared) {
        self.session = session
        self.state = state
        self.settings = settings
        super.init()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("WorkspaceActions is created in code") }

    public var commands: SessionCommands {
        SessionCommands(session, transitionDuration: settings.transitionDuration(at: session.timeline?.frameRate ?? .fps30))
    }

    private var target: MonitorTarget { state.transportTarget() }
    private var engine: PlaybackEngine { target == .source ? session.source : session.program }
    private var projectFocused: Bool { state.focusedPanel == .project }

    // MARK: Forwarding to the timeline panel

    /// Runs `selector` on the timeline panel when it implements it. Returns whether it did.
    private func forward(_ selector: Selector, _ sender: Any?) -> Bool {
        guard let panel = timelinePanel(), panel !== self, Self.implements(panel, selector) else { return false }
        panel.perform(selector, with: sender)
        return true
    }

    /// True when the panel's own class implements `selector` (not just NSView's or NSResponder's default,
    /// which would pass it back up the responder chain to here).
    static func implements(_ panel: NSResponder, _ selector: Selector) -> Bool {
        guard panel.responds(to: selector) else { return false }
        let base: AnyClass = panel is NSView ? NSView.self : NSResponder.self
        guard let mine = type(of: panel).instanceMethod(for: selector) else { return false }
        return base.instancesRespond(to: selector) ? mine != base.instanceMethod(for: selector) : true
    }

    /// The commands as the timeline panel would run them (with its picks and clipboard), or the session's
    /// own without a panel.
    private var timelineCommands: SessionCommands {
        guard let panel = timelinePanel() as? TimelinePanelView else { return commands }
        var commands = panel.commands
        commands.transitionDuration = self.commands.transitionDuration
        return commands
    }

    // MARK: Edit

    /// Edit ▸ Undo. Its own selector, because NSWindow answers `undo:` itself (with its undo manager,
    /// which the session doesn't use). While a text field is being typed in, it undoes the typing.
    @objc public func undoEdit(_ sender: Any?) {
        if let text = typingView { _ = text.tryToPerform(NSSelectorFromString("undo:"), with: sender); return }
        session.undo()
    }

    @objc public func redoEdit(_ sender: Any?) {
        if let text = typingView { _ = text.tryToPerform(NSSelectorFromString("redo:"), with: sender); return }
        session.redo()
    }

    /// The text view being typed in, if any.
    private var typingView: NSTextView? {
        guard let text = NSApp?.keyWindow?.firstResponder as? NSTextView, text.isEditable else { return nil }
        return text
    }

    @objc public func cut(_ sender: Any?) {
        if forward(#selector(cut(_:)), sender) { return }
        commands.cut()
    }

    @objc public func copy(_ sender: Any?) {
        if forward(#selector(copy(_:)), sender) { return }
        commands.copy()
    }

    @objc public func paste(_ sender: Any?) {
        if forward(#selector(paste(_:)), sender) { return }
        commands.paste()
    }

    @objc public func pasteInsert(_ sender: Any?) {
        if forward(#selector(pasteInsert(_:)), sender) { return }
        commands.paste(insert: true)
    }

    @objc public func pasteAttributes(_ sender: Any?) {
        if forward(#selector(pasteAttributes(_:)), sender) { return }
        state.dialog = .pasteAttributes
    }

    @objc public func duplicate(_ sender: Any?) {
        if projectFocused { commands.duplicate(assets: session.selectedAssetIDs); return }
        if forward(#selector(duplicate(_:)), sender) { return }
        commands.duplicateSelection()
    }

    @objc public func delete(_ sender: Any?) {
        if forward(#selector(delete(_:)), sender) { return }
        commands.deleteSelection(ripple: false)
    }

    @objc public func rippleDelete(_ sender: Any?) {
        if forward(#selector(rippleDelete(_:)), sender) { return }
        commands.deleteSelection(ripple: true)
    }

    @objc public override func selectAll(_ sender: Any?) {
        if forward(#selector(selectAll(_:)), sender) { return }
        commands.selectAll()
    }

    @objc public func deselectAll(_ sender: Any?) {
        if forward(#selector(deselectAll(_:)), sender) { return }
        commands.deselectAll()
        session.selectedAssetIDs = []
    }

    @objc public func findInProject(_ sender: Any?) {
        state.leftTab = .project
        if state.preset == .color { state.leftTab = .project }
        state.searchFocusRequest += 1
        onLayoutChange()
    }

    // MARK: Clip

    @objc public func renameClip(_ sender: Any?) {
        guard let clip = commands.selectedClips.first else { return }
        state.dialog = .renameClip(clip.id)
    }

    @objc public func toggleClipEnabled(_ sender: Any?) {
        if forward(#selector(toggleClipEnabled(_:)), sender) { return }
        commands.toggleEnabled()
    }

    @objc public func linkUnlink(_ sender: Any?) {
        if forward(#selector(linkUnlink(_:)), sender) { return }
        commands.linkUnlink()
    }

    @objc public func groupClips(_ sender: Any?) {
        if forward(#selector(groupClips(_:)), sender) { return }
        commands.group(true)
    }

    @objc public func ungroupClips(_ sender: Any?) {
        if forward(#selector(ungroupClips(_:)), sender) { return }
        commands.group(false)
    }

    @objc public func speedDuration(_ sender: Any?) { state.dialog = .speedDuration }
    @objc public func joinThroughEdits(_ sender: Any?) { commands.joinThroughEdits() }
    @objc public func closeAllGaps(_ sender: Any?) { commands.closeAllGaps() }
    @objc public func nestClips(_ sender: Any?) { commands.nestSelection() }
    @objc public func replaceWithSourceClip(_ sender: Any?) { commands.replaceWithSource() }
    @objc public func setToFrameSize(_ sender: Any?) { commands.scaleToFrame(fill: false) }
    @objc public func fillFrame(_ sender: Any?) { commands.scaleToFrame(fill: true) }
    @objc public func audioGain(_ sender: Any?) { state.dialog = .audioGain }
    @objc public func matchFrame(_ sender: Any?) { commands.matchFrame() }

    /// Clip ▸ Label: `representedObject` is a `LabelColor` raw value (nil = none). Labels the selected
    /// assets when the project panel has focus, else the selected clips.
    @objc public func setLabel(_ sender: Any?) {
        let label = ((sender as? NSMenuItem)?.representedObject as? String).flatMap(LabelColor.init(rawValue:))
        if projectFocused { commands.setAssetLabel(label, for: session.selectedAssetIDs) } else { commands.setLabel(label) }
    }

    // MARK: Sequence

    @objc public func newSequence(_ sender: Any?) { state.dialog = .newSequence }

    @objc public func sequenceSettings(_ sender: Any?) {
        guard let id = session.activeTimelineID else { return }
        state.dialog = .sequenceSettings(id)
    }

    @objc public func addEdit(_ sender: Any?) {
        if forward(#selector(addEdit(_:)), sender) { return }
        commands.addEdit()
    }

    @objc public func addEditToAllTracks(_ sender: Any?) {
        if forward(#selector(addEditToAllTracks(_:)), sender) { return }
        commands.addEdit(allTracks: true)
    }

    @objc public func rippleTrimPreviousEditToPlayhead(_ sender: Any?) {
        if forward(#selector(rippleTrimPreviousEditToPlayhead(_:)), sender) { return }
        commands.rippleTrimToPlayhead(.head)
    }

    @objc public func rippleTrimNextEditToPlayhead(_ sender: Any?) {
        if forward(#selector(rippleTrimNextEditToPlayhead(_:)), sender) { return }
        commands.rippleTrimToPlayhead(.tail)
    }

    @objc public func applyVideoTransition(_ sender: Any?) {
        if forward(#selector(applyVideoTransition(_:)), sender) { return }
        commands.applyDefaultTransition(.video)
    }

    @objc public func applyAudioTransition(_ sender: Any?) {
        if forward(#selector(applyAudioTransition(_:)), sender) { return }
        commands.applyDefaultTransition(.audio)
    }

    @objc public func applyDefaultTransitionsToSelection(_ sender: Any?) {
        if forward(#selector(applyDefaultTransitionsToSelection(_:)), sender) { return }
        commands.applyDefaultTransitionsToSelection()
    }

    @objc public func lift(_ sender: Any?) {
        if forward(#selector(lift(_:)), sender) { return }
        commands.liftOrExtract(ripple: false)
    }

    @objc public func extract(_ sender: Any?) {
        if forward(#selector(extract(_:)), sender) { return }
        commands.liftOrExtract(ripple: true)
    }

    @objc public func zoomIn(_ sender: Any?) { _ = forward(#selector(zoomIn(_:)), sender) }  // panel-only
    @objc public func zoomOut(_ sender: Any?) { _ = forward(#selector(zoomOut(_:)), sender) }
    @objc public func zoomToSequence(_ sender: Any?) { _ = forward(#selector(zoomToSequence(_:)), sender) }

    @objc public func toggleSnapping(_ sender: Any?) { commands.toggleSnapping() }
    @objc public func toggleLinkedSelection(_ sender: Any?) { commands.toggleLinkedSelection() }

    @objc public func goToNextEdit(_ sender: Any?) {
        if forward(#selector(goToNextEdit(_:)), sender) { return }
        commands.goToEdit(next: true)
    }

    @objc public func goToPreviousEdit(_ sender: Any?) {
        if forward(#selector(goToPreviousEdit(_:)), sender) { return }
        commands.goToEdit(next: false)
    }

    @objc public func selectClipAtPlayhead(_ sender: Any?) {
        if forward(#selector(selectClipAtPlayhead(_:)), sender) { return }
        commands.selectClipAtPlayhead()
    }

    @objc public func addVideoTrack(_ sender: Any?) {
        if forward(#selector(addVideoTrack(_:)), sender) { return }
        commands.addTrack(.video)
    }

    @objc public func addAudioTrack(_ sender: Any?) {
        if forward(#selector(addAudioTrack(_:)), sender) { return }
        commands.addTrack(.audio)
    }

    @objc public func deleteTargetedTracks(_ sender: Any?) {
        if forward(#selector(deleteTargetedTracks(_:)), sender) { return }
        commands.deleteTargetedTracks()
    }

    @objc public func nudgeLeft(_ sender: Any?) { if !forward(#selector(nudgeLeft(_:)), sender) { commands.nudge(frames: -1) } }
    @objc public func nudgeRight(_ sender: Any?) { if !forward(#selector(nudgeRight(_:)), sender) { commands.nudge(frames: 1) } }
    @objc public func nudgeLeftFive(_ sender: Any?) { if !forward(#selector(nudgeLeftFive(_:)), sender) { commands.nudge(frames: -5) } }
    @objc public func nudgeRightFive(_ sender: Any?) { if !forward(#selector(nudgeRightFive(_:)), sender) { commands.nudge(frames: 5) } }
    @objc public func moveSelectionUp(_ sender: Any?) { if !forward(#selector(moveSelectionUp(_:)), sender) { commands.moveSelection(tracks: 1) } }
    @objc public func moveSelectionDown(_ sender: Any?) { if !forward(#selector(moveSelectionDown(_:)), sender) { commands.moveSelection(tracks: -1) } }

    @objc public func insertFromSource(_ sender: Any?) {
        commands.editFromSource(.insert, stillDuration: settings.stillDuration)
    }

    @objc public func overwriteFromSource(_ sender: Any?) {
        commands.editFromSource(.overwrite, stillDuration: settings.stillDuration)
    }

    /// The tools: `representedObject` is an `EditTool` raw value.
    @objc public func selectTool(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String, let tool = EditTool(rawValue: raw) else { return }
        session.tool = tool
    }

    // MARK: Markers

    @objc public func markIn(_ sender: Any?) { commands.markIn(target) }
    @objc public func markOut(_ sender: Any?) { commands.markOut(target) }

    @objc public func markClip(_ sender: Any?) {
        if forward(#selector(markClip(_:)), sender) { return }
        commands.markClip()
    }

    @objc public func markSelection(_ sender: Any?) {
        if forward(#selector(markSelection(_:)), sender) { return }
        commands.markSelection()
    }

    @objc public func goToIn(_ sender: Any?) { commands.goToMark(target, out: false) }
    @objc public func goToOut(_ sender: Any?) { commands.goToMark(target, out: true) }
    @objc public func clearIn(_ sender: Any?) { commands.clearMarks(target, in: true, out: false) }
    @objc public func clearOut(_ sender: Any?) { commands.clearMarks(target, in: false, out: true) }
    @objc public func clearInAndOut(_ sender: Any?) { commands.clearMarks(target, in: true, out: true) }

    @objc public func addMarker(_ sender: Any?) {
        if forward(#selector(addMarker(_:)), sender) { return }
        commands.addMarker()
    }

    @objc public func goToNextMarker(_ sender: Any?) { commands.goToMarker(next: true) }
    @objc public func goToPreviousMarker(_ sender: Any?) { commands.goToMarker(next: false) }
    @objc public func clearCurrentMarker(_ sender: Any?) { commands.clearMarkerAtPlayhead() }
    @objc public func clearAllMarkers(_ sender: Any?) { commands.clearAllMarkers() }

    // MARK: Graphics

    @objc public func newText(_ sender: Any?) { commands.newTitle(duration: settings.stillDuration) }
    @objc public func newRectangle(_ sender: Any?) { commands.addShape(.rectangle(cornerRadius: 0)) }
    @objc public func newEllipse(_ sender: Any?) { commands.addShape(.ellipse) }
    @objc public func newColorMatte(_ sender: Any?) { state.dialog = .colorMatte }
    @objc public func newAdjustmentLayer(_ sender: Any?) { commands.newAdjustmentLayer(duration: settings.stillDuration) }
    @objc public func newBars(_ sender: Any?) { commands.newBars() }

    // MARK: Project

    @objc public func newBin(_ sender: Any?) {
        let parent = session.project.bins.first { session.selectedAssetIDs.isEmpty && $0.id == state.gridBinID }?.id
        let id = commands.newBin(in: parent)
        state.leftTab = .project
        pendingRenameBin = id
        onLayoutChange()
    }

    /// A bin just made, for the project panel to start renaming.
    public var pendingRenameBin: UUID?

    @objc public func newSequenceFromClip(_ sender: Any?) {
        guard let id = session.selectedAssetIDs.first ?? session.sourceAssetID else { return }
        commands.newSequence(from: id)
    }

    // MARK: Playback

    @objc public func playPause(_ sender: Any?) {
        engine.playRange = nil
        engine.togglePlayback()
    }

    @objc public func playInToOut(_ sender: Any?) {
        let (a, b) = commands.marks(target)
        guard let a, let b, b > a else { return }
        engine.playRange = TimeRange(start: a, end: b)
        engine.seek(to: a)
        engine.play()
    }

    @objc public func shuttleReverse(_ sender: Any?) { shuttle.press(forward: false, on: engine) }
    @objc public func shuttleStop(_ sender: Any?) { shuttle.stop(engine) }
    @objc public func shuttleForward(_ sender: Any?) { shuttle.press(forward: true, on: engine) }
    @objc public func stepBack(_ sender: Any?) { engine.step(frames: -1) }
    @objc public func stepForward(_ sender: Any?) { engine.step(frames: 1) }
    @objc public func stepBackFive(_ sender: Any?) { engine.step(frames: -5) }
    @objc public func stepForwardFive(_ sender: Any?) { engine.step(frames: 5) }
    @objc public func goToStart(_ sender: Any?) { engine.seek(to: .zero) }
    @objc public func goToEnd(_ sender: Any?) { engine.seek(to: engine.duration) }
    @objc public func toggleLoop(_ sender: Any?) { engine.loops.toggle() }

    // MARK: View

    /// `tag`: 0 Full, 1 Half, 2 Quarter.
    @objc public func setPlaybackResolution(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? 0
        let quality: PlaybackQuality = tag == 1 ? .half : tag == 2 ? .quarter : .full
        session.program.quality = quality
        session.source.quality = quality
        settings.playbackQuality = quality
    }

    @objc public func toggleSafeMargins(_ sender: Any?) { state.showsSafeMargins.toggle() }

    /// Playback reads proxies (where clips have them) or the originals; the monitors show the change at once.
    @objc public func toggleProxies(_ sender: Any?) {
        settings.usesProxies.toggle()
        session.services.media.useProxies = settings.usesProxies
        session.program.seek(to: session.program.currentTime)
        session.source.seek(to: session.source.currentTime)
        session.statusMessage = settings.usesProxies ? "Playing proxies where clips have them" : "Playing original media"
    }
    @objc public func togglePlaybackStatistics(_ sender: Any?) { state.showsPlaybackStatistics.toggle() }

    /// `tag`: index in `MonitorZoom.allCases`, for the program monitor.
    @objc public func setMonitorZoom(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? 0
        guard MonitorZoom.allCases.indices.contains(tag) else { return }
        state.programZoom = MonitorZoom.allCases[tag]
    }

    @objc public func toggleToolsPalette(_ sender: Any?) { state.showsToolsPalette.toggle(); onLayoutChange() }
    @objc public func toggleAudioMeters(_ sender: Any?) { state.showsAudioMeters.toggle(); onLayoutChange() }

    // MARK: Window

    /// `tag`: index in `WorkspacePreset.allCases`.
    @objc public func setWorkspace(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? 0
        guard WorkspacePreset.allCases.indices.contains(tag) else { return }
        state.preset = WorkspacePreset.allCases[tag]
        onLayoutChange()
    }

    /// Window ▸ Minimize (no shortcut: ⌘M exports, as in Premiere).
    @objc public func minimizeWindow(_ sender: Any?) { NSApp?.keyWindow?.miniaturize(sender) }

    @objc public func resetWorkspace(_ sender: Any?) {
        state.forgetLayout(for: state.preset)
        onLayoutChange()
    }

    /// `representedObject`: a `WorkspacePanel` raw value. Shows the panel (uncollapsing it) and focuses it.
    @objc public func showPanel(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String, let panel = WorkspacePanel(rawValue: raw) else { return }
        if [.project, .effects, .scopes, .mixer].contains(panel) { state.leftTab = panel }
        state.focusedPanel = panel
        revealPanel?(panel)
    }

    /// Set by the window: uncollapses and focuses a panel.
    public var revealPanel: ((WorkspacePanel) -> Void)?

    // MARK: File and app (forwarded to the app layer)

    @objc public func newProject(_ sender: Any?) { documents?.newProject() }
    @objc public func openProject(_ sender: Any?) { documents?.openProject() }
    @objc public func saveProject(_ sender: Any?) { documents?.saveProject() }
    @objc public func saveProjectAs(_ sender: Any?) { documents?.saveProjectAs() }
    @objc public func revertProject(_ sender: Any?) { documents?.revertProject() }
    @objc public func importMedia(_ sender: Any?) { documents?.importMedia() }

    /// File ▸ Import Image Sequence…: a folder of stills, or a numbered run starting at the chosen still, as
    /// one clip at the open sequence's frame rate (or the default sequence's).
    @objc public func importImageSequence(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.message = "Choose the first still of a numbered sequence, or a folder of stills."
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.image, .folder]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rate = session.timeline?.frameRate ?? settings.defaultSequencePreset.settings.frameRate
        let session = self.session
        Task {
            do {
                let asset = try await session.services.media.importImageSequence(at: url, frameRate: rate)
                session.edit("Import Image Sequence") { $0.assets.append(asset) }
                session.statusMessage = "Imported \(asset.name), \(asset.info.video.map { "\(Timecode.string(for: asset.info.duration, rate: $0.frameRate))" } ?? "")"
            } catch {
                session.statusMessage = "\(error)"
            }
        }
    }
    @objc public func exportMedia(_ sender: Any?) { state.dialog = .export }
    @objc public func exportFrame(_ sender: Any?) { documents?.exportFrame() }
    @objc public func showExportQueue(_ sender: Any?) { documents?.showExportQueue() }
    @objc public func showSettings(_ sender: Any?) { documents?.showSettings() }
    @objc public func showShortcuts(_ sender: Any?) { documents?.showShortcuts() }
    @objc public func revealInFinder(_ sender: Any?) { documents?.revealInFinder() }
    @objc public func relinkMedia(_ sender: Any?) { documents?.relinkMedia() }
    /// `tag`: an `InterchangeFormat` raw value.
    @objc public func exportInterchange(_ sender: Any?) {
        documents?.exportInterchange(InterchangeFormat(rawValue: (sender as? NSMenuItem)?.tag ?? 0) ?? .fcpXML)
    }
    @objc public func importInterchange(_ sender: Any?) { documents?.importInterchange() }

    // MARK: Validation

    /// Why `action` can't run now, in a sentence, or nil when it can.
    public func problem(for action: Selector) -> String? {
        let c = commands
        let noSequence = c.timeline == nil ? "Open a sequence first." : nil
        let noClips = noSequence ?? (c.hasClipSelection ? nil : "Select a clip in the timeline first.")
        let noSource = session.sourceAssetID == nil ? "Open a clip in the source monitor first." : nil
        let dialogOpen = state.dialog != nil ? "Close the open dialog first." : nil
        if let dialogOpen, action != #selector(showSettings(_:)), action != #selector(showShortcuts(_:)) { return dialogOpen }
        if action == #selector(duplicate(_:)), projectFocused {
            return session.selectedAssetIDs.isEmpty ? "Select an item in the project panel first." : nil
        }
        if TimelineCommandSelectors.all.contains(action) {
            if TimelineCommandSelectors.panelOnly.contains(action), !(timelinePanel() is TimelinePanelView) {
                return noSequence ?? "Click in the timeline first."
            }
            return timelineCommands.problem(for: action)
        }
        switch action {
        case #selector(undoEdit(_:)):
            if let text = typingView { return text.undoManager?.canUndo == true ? nil : "There's nothing to undo." }
            return session.canUndo ? nil : "There's nothing to undo."
        case #selector(redoEdit(_:)):
            if let text = typingView { return text.undoManager?.canRedo == true ? nil : "There's nothing to redo." }
            return session.canRedo ? nil : "There's nothing to redo."
        case #selector(speedDuration(_:)), #selector(nestClips(_:)), #selector(setToFrameSize(_:)), #selector(fillFrame(_:)),
             #selector(renameClip(_:)):
            return noClips
        case #selector(joinThroughEdits(_:)):
            return noClips ?? (c.throughEdits(touching: session.selectedClipIDs).isEmpty ? "There's no through edit at the selected clips." : nil)
        case #selector(closeAllGaps(_:)):
            return noSequence
        case #selector(audioGain(_:)):
            guard noClips == nil, let timeline = c.timeline else { return noClips }
            return c.selectedClips.contains { timeline.locate($0.id)?.address.kind == .audio } ? nil : "Select an audio clip first."
        case #selector(replaceWithSourceClip(_:)): return noClips ?? noSource
        case #selector(insertFromSource(_:)), #selector(overwriteFromSource(_:)): return noSource
        case #selector(setLabel(_:)):
            if projectFocused { return session.selectedAssetIDs.isEmpty ? "Select an item in the project panel first." : nil }
            return noClips
        case #selector(matchFrame(_:)), #selector(sequenceSettings(_:)), #selector(goToNextMarker(_:)),
             #selector(goToPreviousMarker(_:)), #selector(clearAllMarkers(_:)), #selector(clearCurrentMarker(_:)),
             #selector(exportMedia(_:)), #selector(exportFrame(_:)), #selector(exportInterchange(_:)):
            if let noSequence { return noSequence }
            if action == #selector(exportMedia(_:)) || action == #selector(exportFrame(_:)) || action == #selector(exportInterchange(_:)) {
                return c.timeline?.duration == .zero ? "The sequence is empty." : nil
            }
            if action == #selector(goToNextMarker(_:)) { return c.marker(after: true) == nil ? "There's no marker after the playhead." : nil }
            if action == #selector(goToPreviousMarker(_:)) { return c.marker(after: false) == nil ? "There's no marker before the playhead." : nil }
            if action == #selector(clearAllMarkers(_:)) { return c.timeline?.markers.isEmpty == true ? "The sequence has no markers." : nil }
            return nil
        case #selector(playInToOut(_:)):
            let (a, b) = c.marks(target)
            guard let a, let b, b > a else { return "Mark an In and an Out point first." }
            return nil
        case #selector(markIn(_:)), #selector(markOut(_:)), #selector(goToIn(_:)), #selector(goToOut(_:)),
             #selector(clearIn(_:)), #selector(clearOut(_:)), #selector(clearInAndOut(_:)):
            if target == .source, let noSource { return noSource }
            if target == .program, let noSequence { return noSequence }
            let (a, b) = c.marks(target)
            switch action {
            case #selector(goToIn(_:)), #selector(clearIn(_:)): return a == nil ? "There's no In point." : nil
            case #selector(goToOut(_:)), #selector(clearOut(_:)): return b == nil ? "There's no Out point." : nil
            case #selector(clearInAndOut(_:)): return a == nil && b == nil ? "There are no In or Out points." : nil
            default: return nil
            }
        case #selector(playPause(_:)), #selector(shuttleReverse(_:)), #selector(shuttleForward(_:)), #selector(shuttleStop(_:)),
             #selector(stepBack(_:)), #selector(stepForward(_:)), #selector(stepBackFive(_:)), #selector(stepForwardFive(_:)),
             #selector(goToStart(_:)), #selector(goToEnd(_:)), #selector(toggleLoop(_:)):
            return target == .source ? noSource : noSequence
        case #selector(newSequenceFromClip(_:)):
            return session.selectedAssetIDs.isEmpty && session.sourceAssetID == nil ? "Select a clip in the project panel first." : nil
        case #selector(revealInFinder(_:)), #selector(relinkMedia(_:)):
            return session.selectedAssetIDs.isEmpty ? "Select a clip in the project panel first." : nil
        case #selector(revertProject(_:)):
            return session.fileURL == nil ? "The project hasn't been saved yet." : (session.hasUnsavedChanges ? nil : "There are no changes to revert.")
        default:
            return nil
        }
    }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else { return true }
        updateTitleAndState(item, action)
        timelineCommands.updateTitle(of: item)
        let reason = problem(for: action)
        item.toolTip = reason
        return reason == nil
    }

    private func updateTitleAndState(_ item: NSMenuItem, _ action: Selector) {
        func on(_ value: Bool) { item.state = value ? .on : .off }
        switch action {
        case #selector(undoEdit(_:)): item.title = typingView != nil ? "Undo Typing" : session.undoName.map { "Undo \($0)" } ?? "Undo"
        case #selector(redoEdit(_:)): item.title = typingView != nil ? "Redo Typing" : session.redoName.map { "Redo \($0)" } ?? "Redo"
        case #selector(toggleSnapping(_:)): on(session.isSnappingEnabled)
        case #selector(toggleLinkedSelection(_:)): on(session.isLinkedSelectionEnabled)
        case #selector(toggleSafeMargins(_:)): on(state.showsSafeMargins)
        case #selector(toggleProxies(_:)): on(settings.usesProxies)
        case #selector(togglePlaybackStatistics(_:)): on(state.showsPlaybackStatistics)
        case #selector(toggleToolsPalette(_:)): on(state.showsToolsPalette)
        case #selector(toggleAudioMeters(_:)): on(state.showsAudioMeters)
        case #selector(toggleLoop(_:)): on(engine.loops)
        case #selector(setPlaybackResolution(_:)):
            let quality: PlaybackQuality = item.tag == 1 ? .half : item.tag == 2 ? .quarter : .full
            on(session.program.quality == quality)
        case #selector(setMonitorZoom(_:)): on(MonitorZoom.allCases.firstIndex(of: state.programZoom) == item.tag)
        case #selector(setWorkspace(_:)): on(WorkspacePreset.allCases.firstIndex(of: state.preset) == item.tag)
        case #selector(selectTool(_:)): on((item.representedObject as? String) == session.tool.rawValue)
        case #selector(playPause(_:)): item.title = engine.isPlaying ? "Pause" : "Play"
        default: break
        }
    }
}
