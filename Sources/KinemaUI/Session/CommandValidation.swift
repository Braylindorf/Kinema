// OWNER: App workstream (A1). Whether each timeline command can run now, and if not why, in one sentence
// (Aurora: a disabled control says why). One validation for every place a command can be reached: the
// timeline panel answers its menu items with it while it has focus, and the workspace with it otherwise.
import AppKit
import KinemaCore

extension SessionCommands {
    /// Keeps the titles of toggling items true to the selection ("Disable", "Unlink").
    public func updateTitle(of item: NSMenuItem) {
        switch item.action {
        case #selector(TimelineCommands.toggleClipEnabled(_:))?:
            item.title = selectedClips.contains(where: { !$0.isEnabled }) || selectedClips.isEmpty ? "Enable" : "Disable"
        case #selector(TimelineCommands.linkUnlink(_:))?:
            item.title = selectionIsLinked ? "Unlink" : "Link"
        default:
            break
        }
    }

    /// Why the `TimelineCommands` action `action` can't run, or nil when it can (nil for other actions).
    public func problem(for action: Selector) -> String? {
        guard let timeline else {
            return TimelineCommandSelectors.all.contains(action) && action != #selector(TimelineCommands.deselectAll(_:))
                ? "Open a sequence first." : nil
        }
        let noClips = hasClipSelection ? nil : "Select a clip in the timeline first."
        let noCopy = clipboard.clips == nil ? "Copy a clip first." : nil
        let empty = timeline.allClips.isEmpty ? "The sequence is empty." : nil
        switch action {
        case #selector(TimelineCommands.cut(_:)), #selector(TimelineCommands.copy(_:)), #selector(TimelineCommands.duplicate(_:)),
             #selector(TimelineCommands.toggleClipEnabled(_:)), #selector(TimelineCommands.markSelection(_:)),
             #selector(TimelineCommands.applyDefaultTransitionsToSelection(_:)), #selector(TimelineCommands.moveSelectionUp(_:)),
             #selector(TimelineCommands.moveSelectionDown(_:)):
            return noClips
        case #selector(TimelineCommands.linkUnlink(_:)):
            return noClips ?? (selectedClips.count < 2 ? "Select two or more clips to link." : nil)
        case #selector(TimelineCommands.groupClips(_:)):
            return noClips ?? (selectedClips.count < 2 ? "Select two or more clips to group." : nil)
        case #selector(TimelineCommands.ungroupClips(_:)):
            return noClips ?? (selectedClips.contains { $0.groupID != nil } ? nil : "The selection isn't grouped.")
        case #selector(TimelineCommands.nudgeLeft(_:)), #selector(TimelineCommands.nudgeRight(_:)),
             #selector(TimelineCommands.nudgeLeftFive(_:)), #selector(TimelineCommands.nudgeRightFive(_:)):
            return context.edits.isEmpty ? noClips : nil
        case #selector(TimelineCommands.delete(_:)):
            return session.selectedTransitionID != nil || context.gap != nil ? nil : noClips
        case #selector(TimelineCommands.rippleDelete(_:)):
            return context.gap != nil ? nil : noClips
        case #selector(TimelineCommands.paste(_:)), #selector(TimelineCommands.pasteInsert(_:)):
            return noCopy
        case #selector(TimelineCommands.pasteAttributes(_:)):
            return noClips ?? noCopy
        case #selector(TimelineCommands.selectAll(_:)), #selector(TimelineCommands.addEditToAllTracks(_:)):
            return empty
        case #selector(TimelineCommands.addEdit(_:)):
            return empty ?? (clipsUnderPlayhead().isEmpty && !selectedClips.contains { $0.range.contains(playhead) }
                ? "There's no clip under the playhead on a targeted track." : nil)
        case #selector(TimelineCommands.selectClipAtPlayhead(_:)), #selector(TimelineCommands.markClip(_:)):
            return empty
        case #selector(TimelineCommands.rippleTrimPreviousEditToPlayhead(_:)):
            return editPoints().contains { $0 < playhead } ? nil : "There's no edit before the playhead."
        case #selector(TimelineCommands.rippleTrimNextEditToPlayhead(_:)), #selector(TimelineCommands.goToNextEdit(_:)):
            return editPoints().contains { $0 > playhead } ? nil : "There's no edit after the playhead."
        case #selector(TimelineCommands.goToPreviousEdit(_:)):
            return editPoints().contains { $0 < playhead } ? nil : "There's no edit before the playhead."
        case #selector(TimelineCommands.applyVideoTransition(_:)), #selector(TimelineCommands.applyAudioTransition(_:)):
            return empty
        case #selector(TimelineCommands.lift(_:)), #selector(TimelineCommands.extract(_:)):
            return canLift(timeline) ? nil : "Mark an In and an Out point, or select clips, first."
        case #selector(TimelineCommands.deleteTargetedTracks(_:)):
            return timeline.targetedAddresses.isEmpty ? "Target a track first." : nil
        default:
            return nil
        }
    }
}
