// OWNER: App workstream (A1; built from the Timeline workstream's panel). The timeline's keyboard map and
// its responder-chain actions. The actions carry the `TimelineCommands` selectors (the app's one command
// vocabulary), so a menu item reaches the panel first when it has focus and the workspace forwards to it
// otherwise. Each action is one line: `SessionCommands` (the one implementation, on Core's operations)
// run with what only the panel knows — a picked gap, picked edit points, an ⌥-picked clip.
import AppKit
import KinemaCore

extension TimelinePanelView: TimelineCommands {}

extension TimelinePanelView {
    // MARK: Commands

    /// The session's commands with this panel's picks and clipboard.
    var commands: SessionCommands {
        SessionCommands(session, transitionDuration: transitionDuration(rate),
                        context: TimelineContext(gap: selectedGap, edits: selectedEdits, singlePick: singlePick), clipboard: clipboard)
    }

    /// Runs a command, then lets the panel's own picks follow: a changed selection resets them, and an
    /// edit forgets a picked gap.
    func perform(_ body: (SessionCommands) -> Void) {
        let selection = session.selectedClipIDs
        let before = session.project
        body(commands)
        if session.selectedClipIDs != selection { select(session.selectedClipIDs) }
        else if session.project != before { selectedGap = nil }
        clipView.requestFrame()
    }

    // MARK: Key map

    /// Handles a key pressed while the timeline has focus. Returns false for keys it doesn't use. In the
    /// app most of these keys are menu shortcuts and arrive as the same actions through the menu bar;
    /// this map covers the rest and keeps the panel whole on its own (tests, no menu bar).
    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let special = event.specialKey
        if event.keyCode == 53 { if !cancelGesture() { deselectAll(nil) }; return true }

        switch special {
        case .delete?, .deleteForward?, .backspace?:
            flags.contains(.shift) || flags.contains(.option) ? rippleDelete(nil) : delete(nil)
            return true
        case .leftArrow?, .rightArrow?:
            let direction = special == .leftArrow ? -1 : 1
            if flags.contains(.option) { perform { $0.nudge(frames: direction * (flags.contains(.shift) ? 5 : 1)) } }
            else { session.program.step(frames: direction * (flags.contains(.shift) ? 5 : 1)) }
            return true
        case .upArrow?, .downArrow?:
            if flags.contains(.option) { special == .upArrow ? moveSelectionUp(nil) : moveSelectionDown(nil) }
            else { special == .upArrow ? goToPreviousEdit(nil) : goToNextEdit(nil) }
            return true
        default:
            break
        }

        switch (key, flags) {
        case ("v", []): setTool(.selection)
        case ("a", []): setTool(.trackSelectForward)
        case ("b", []): setTool(.rippleEdit)
        case ("n", []): setTool(.rollingEdit)
        case ("r", []): setTool(.rateStretch)
        case ("c", []): setTool(.razor)
        case ("y", []): setTool(.slip)
        case ("u", []): setTool(.slide)
        case ("p", []): setTool(.pen)
        case ("h", []): setTool(.hand)
        case ("z", []): setTool(.zoom)
        case ("t", []): setTool(.text)
        case ("s", []): commands.toggleSnapping(); headerCorner.refresh()
        case ("=", []), ("+", [.shift]), ("=", [.shift]): zoomIn(nil)
        case ("-", []): zoomOut(nil)
        case ("\\", []): zoomToSequence(nil)
        case (" ", []): session.program.togglePlayback()
        case ("k", [.command]): addEdit(nil)
        case ("k", [.command, .shift]): addEditToAllTracks(nil)
        case ("q", []): rippleTrimPreviousEditToPlayhead(nil)
        case ("w", []): rippleTrimNextEditToPlayhead(nil)
        case ("i", []): commands.markIn(.program)
        case ("o", []): commands.markOut(.program)
        case ("i", [.shift]): commands.goToMark(.program, out: false)
        case ("o", [.shift]): commands.goToMark(.program, out: true)
        case ("x", []): markClip(nil)
        case (";", []): lift(nil)
        case ("'", []): extract(nil)
        case ("d", [.command]): applyVideoTransition(nil)
        case ("d", [.command, .shift]): applyAudioTransition(nil)
        case ("d", [.shift]): applyDefaultTransitionsToSelection(nil)
        case ("m", []): addMarker(nil)
        case ("c", [.command]): copy(nil)
        case ("x", [.command]): cut(nil)
        case ("v", [.command]): paste(nil)
        case ("v", [.command, .shift]): pasteInsert(nil)
        case ("a", [.command]): selectAll(nil)
        case ("a", [.command, .shift]): deselectAll(nil)
        case ("l", [.command]): linkUnlink(nil)
        case ("g", [.command]): groupClips(nil)
        case ("g", [.command, .shift]): ungroupClips(nil)
        case ("e", [.shift]): toggleClipEnabled(nil)
        case ("d", []): selectClipAtPlayhead(nil)
        case ("r", [.command]): showSpeedDuration()
        default: return false
        }
        return true
    }

    func setTool(_ tool: EditTool) {
        session.tool = tool
        toolDidChange()
    }

    func toolDidChange() {
        toolsPalette.refresh()
        overlay.razor = nil
        overlay.highlightCut = nil
        if let point = lastPointer { inputView.updateCursor(at: point) }
        clipView.requestFrame()
    }

    /// ⌘R: the app's Speed/Duration dialog, up the responder chain to the workspace.
    func showSpeedDuration() {
        NSApp.sendAction(#selector(WorkspaceActions.speedDuration(_:)), to: nil, from: self)
    }

    // MARK: Edit

    @objc public func cut(_ sender: Any?) { perform { $0.cut() } }
    @objc public func copy(_ sender: Any?) { perform { $0.copy() } }
    @objc public func paste(_ sender: Any?) { perform { $0.paste() } }
    @objc public func pasteInsert(_ sender: Any?) { perform { $0.paste(insert: true) } }
    @objc public func duplicate(_ sender: Any?) { perform { $0.duplicateSelection() } }
    /// Delete: the selected transition, the selected clips (with their partners), or a picked gap.
    @objc public func delete(_ sender: Any?) { perform { $0.deleteSelection(ripple: false) } }
    @objc public func rippleDelete(_ sender: Any?) { perform { $0.deleteSelection(ripple: true) } }
    @objc public override func selectAll(_ sender: Any?) { perform { $0.selectAll() } }
    @objc public func deselectAll(_ sender: Any?) {
        select([])
        if session.selectedTransitionID != nil { session.selectedTransitionID = nil }
    }

    // MARK: Clip

    @objc public func toggleClipEnabled(_ sender: Any?) { perform { $0.toggleEnabled() } }
    @objc public func linkUnlink(_ sender: Any?) { perform { $0.linkUnlink() } }
    @objc public func groupClips(_ sender: Any?) { perform { $0.group(true) } }
    @objc public func ungroupClips(_ sender: Any?) { perform { $0.group(false) } }
    @objc public func selectClipAtPlayhead(_ sender: Any?) { perform { $0.selectClipAtPlayhead() } }

    // MARK: Sequence

    @objc public func addEdit(_ sender: Any?) { perform { $0.addEdit() } }
    @objc public func addEditToAllTracks(_ sender: Any?) { perform { $0.addEdit(allTracks: true) } }
    @objc public func rippleTrimPreviousEditToPlayhead(_ sender: Any?) { perform { $0.rippleTrimToPlayhead(.head) } }
    @objc public func rippleTrimNextEditToPlayhead(_ sender: Any?) { perform { $0.rippleTrimToPlayhead(.tail) } }
    @objc public func applyVideoTransition(_ sender: Any?) { perform { $0.applyDefaultTransition(.video) } }
    @objc public func applyAudioTransition(_ sender: Any?) { perform { $0.applyDefaultTransition(.audio) } }
    @objc public func applyDefaultTransitionsToSelection(_ sender: Any?) { perform { $0.applyDefaultTransitionsToSelection() } }
    @objc public func lift(_ sender: Any?) { perform { $0.liftOrExtract(ripple: false) } }
    @objc public func extract(_ sender: Any?) { perform { $0.liftOrExtract(ripple: true) } }
    @objc public func zoomIn(_ sender: Any?) { zoomIn() }
    @objc public func zoomOut(_ sender: Any?) { zoomOut() }
    @objc public func zoomToSequence(_ sender: Any?) { zoomToFit() }
    @objc public func goToNextEdit(_ sender: Any?) { commands.goToEdit(next: true) }
    @objc public func goToPreviousEdit(_ sender: Any?) { commands.goToEdit(next: false) }
    @objc public func nudgeLeft(_ sender: Any?) { perform { $0.nudge(frames: -1) } }
    @objc public func nudgeRight(_ sender: Any?) { perform { $0.nudge(frames: 1) } }
    @objc public func nudgeLeftFive(_ sender: Any?) { perform { $0.nudge(frames: -5) } }
    @objc public func nudgeRightFive(_ sender: Any?) { perform { $0.nudge(frames: 5) } }
    @objc public func moveSelectionUp(_ sender: Any?) { perform { $0.moveSelection(tracks: 1) } }
    @objc public func moveSelectionDown(_ sender: Any?) { perform { $0.moveSelection(tracks: -1) } }
    @objc public func addVideoTrack(_ sender: Any?) { perform { $0.addTrack(.video) } }
    @objc public func addAudioTrack(_ sender: Any?) { perform { $0.addTrack(.audio) } }
    @objc public func deleteTargetedTracks(_ sender: Any?) { perform { $0.deleteTargetedTracks() } }

    // MARK: Markers

    @objc public func addMarker(_ sender: Any?) { perform { $0.addMarker() } }
    @objc public func markClip(_ sender: Any?) { perform { $0.markClip() } }
    @objc public func markSelection(_ sender: Any?) { perform { $0.markSelection() } }
}

extension TimelinePanelView: NSMenuItemValidation {
    /// Menu items reach the panel first while it has focus: their enabled state and the reason they're
    /// off come from the same validation the workspace uses, with this panel's picks.
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else { return true }
        let commands = commands
        commands.updateTitle(of: item)
        let reason = commands.problem(for: action)
        item.toolTip = reason
        return reason == nil
    }
}
