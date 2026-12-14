// OWNER: App workstream (A1). The app's one vocabulary of timeline commands: the selectors the menu bar,
// the keyboard and the timeline panel's context menus send. Menu items for these have no target, so AppKit
// offers them to the first responder first: when the timeline panel is focused it handles the command
// (with its picked gap, edit points and ⌥-picked clip). Otherwise the main window's fallback
// (`WorkspaceActions`) forwards it to the hosted panel, or with no panel runs `SessionCommands` itself.
// Both paths run the same `SessionCommands` code and validate with `SessionCommands.problem(for:)`.
//
// The selector names are stable.
import AppKit

/// Commands the timeline panel may implement. Every method is optional; implement the ones the panel
/// does better than the session-level fallback (anything that depends on the panel's view state: zoom,
/// the clip under the pointer, the selected edit point).
@MainActor @objc public protocol TimelineCommands {
    // MARK: Edit
    @objc optional func cut(_ sender: Any?)
    @objc optional func copy(_ sender: Any?)
    @objc optional func paste(_ sender: Any?)
    /// ⇧⌘V: paste, shifting later clips to make room.
    @objc optional func pasteInsert(_ sender: Any?)
    /// ⌥⌘V: copy the effects and settings of the copied clip onto the selection.
    @objc optional func pasteAttributes(_ sender: Any?)
    @objc optional func duplicate(_ sender: Any?)
    /// Delete: removes the selection and leaves a gap.
    @objc optional func delete(_ sender: Any?)
    /// ⌥⌫: removes the selection and closes the gap.
    @objc optional func rippleDelete(_ sender: Any?)
    @objc optional func selectAll(_ sender: Any?)
    @objc optional func deselectAll(_ sender: Any?)

    // MARK: Clip
    @objc optional func toggleClipEnabled(_ sender: Any?)
    @objc optional func linkUnlink(_ sender: Any?)
    @objc optional func groupClips(_ sender: Any?)
    @objc optional func ungroupClips(_ sender: Any?)
    @objc optional func selectClipAtPlayhead(_ sender: Any?)

    // MARK: Sequence
    /// ⌘K: cut the clips under the playhead on targeted tracks (the selected clips, when any).
    @objc optional func addEdit(_ sender: Any?)
    /// ⇧⌘K: cut every clip under the playhead.
    @objc optional func addEditToAllTracks(_ sender: Any?)
    /// Q: ripple-trims the clip under the playhead so it starts at the playhead.
    @objc optional func rippleTrimPreviousEditToPlayhead(_ sender: Any?)
    /// W: ripple-trims the clip under the playhead so it ends at the playhead.
    @objc optional func rippleTrimNextEditToPlayhead(_ sender: Any?)
    /// ⌘D: the default video transition at the selected edit point or the one nearest the playhead.
    @objc optional func applyVideoTransition(_ sender: Any?)
    /// ⇧⌘D: the default audio transition.
    @objc optional func applyAudioTransition(_ sender: Any?)
    /// ⇧D: default transitions on both ends of each selected clip.
    @objc optional func applyDefaultTransitionsToSelection(_ sender: Any?)
    /// `;`: removes In to Out on targeted tracks, leaving a gap.
    @objc optional func lift(_ sender: Any?)
    /// `'`: removes In to Out on targeted tracks and closes the gap.
    @objc optional func extract(_ sender: Any?)
    @objc optional func zoomIn(_ sender: Any?)
    @objc optional func zoomOut(_ sender: Any?)
    /// `\`: fits the whole sequence in the panel.
    @objc optional func zoomToSequence(_ sender: Any?)
    @objc optional func goToNextEdit(_ sender: Any?)
    @objc optional func goToPreviousEdit(_ sender: Any?)
    /// ⌥← / ⌥→: moves the selection one frame; with ⇧ five.
    @objc optional func nudgeLeft(_ sender: Any?)
    @objc optional func nudgeRight(_ sender: Any?)
    @objc optional func nudgeLeftFive(_ sender: Any?)
    @objc optional func nudgeRightFive(_ sender: Any?)
    /// ⌥↑ / ⌥↓: moves the selection to the track above or below.
    @objc optional func moveSelectionUp(_ sender: Any?)
    @objc optional func moveSelectionDown(_ sender: Any?)
    @objc optional func addVideoTrack(_ sender: Any?)
    @objc optional func addAudioTrack(_ sender: Any?)
    @objc optional func deleteTargetedTracks(_ sender: Any?)

    // MARK: Markers
    @objc optional func addMarker(_ sender: Any?)
    @objc optional func markClip(_ sender: Any?)
    @objc optional func markSelection(_ sender: Any?)
}

/// The selectors in `TimelineCommands`, so the menu, the fallback and tests name them once.
public enum TimelineCommandSelectors {
    public static let all: [Selector] = [
        #selector(TimelineCommands.cut(_:)), #selector(TimelineCommands.copy(_:)), #selector(TimelineCommands.paste(_:)),
        #selector(TimelineCommands.pasteInsert(_:)), #selector(TimelineCommands.pasteAttributes(_:)),
        #selector(TimelineCommands.duplicate(_:)), #selector(TimelineCommands.delete(_:)),
        #selector(TimelineCommands.rippleDelete(_:)), #selector(TimelineCommands.selectAll(_:)),
        #selector(TimelineCommands.deselectAll(_:)), #selector(TimelineCommands.toggleClipEnabled(_:)),
        #selector(TimelineCommands.linkUnlink(_:)), #selector(TimelineCommands.groupClips(_:)),
        #selector(TimelineCommands.ungroupClips(_:)), #selector(TimelineCommands.selectClipAtPlayhead(_:)),
        #selector(TimelineCommands.addEdit(_:)), #selector(TimelineCommands.addEditToAllTracks(_:)),
        #selector(TimelineCommands.rippleTrimPreviousEditToPlayhead(_:)),
        #selector(TimelineCommands.rippleTrimNextEditToPlayhead(_:)),
        #selector(TimelineCommands.applyVideoTransition(_:)), #selector(TimelineCommands.applyAudioTransition(_:)),
        #selector(TimelineCommands.applyDefaultTransitionsToSelection(_:)),
        #selector(TimelineCommands.lift(_:)), #selector(TimelineCommands.extract(_:)),
        #selector(TimelineCommands.zoomIn(_:)), #selector(TimelineCommands.zoomOut(_:)),
        #selector(TimelineCommands.zoomToSequence(_:)), #selector(TimelineCommands.goToNextEdit(_:)),
        #selector(TimelineCommands.goToPreviousEdit(_:)), #selector(TimelineCommands.nudgeLeft(_:)),
        #selector(TimelineCommands.nudgeRight(_:)), #selector(TimelineCommands.nudgeLeftFive(_:)),
        #selector(TimelineCommands.nudgeRightFive(_:)), #selector(TimelineCommands.moveSelectionUp(_:)),
        #selector(TimelineCommands.moveSelectionDown(_:)), #selector(TimelineCommands.addVideoTrack(_:)),
        #selector(TimelineCommands.addAudioTrack(_:)), #selector(TimelineCommands.deleteTargetedTracks(_:)),
        #selector(TimelineCommands.addMarker(_:)), #selector(TimelineCommands.markClip(_:)),
        #selector(TimelineCommands.markSelection(_:)),
    ]

    /// Commands only the timeline panel can do (they depend on its view state); without a panel the
    /// fallback reports that rather than doing something else.
    public static let panelOnly: Set<Selector> = [
        #selector(TimelineCommands.zoomIn(_:)), #selector(TimelineCommands.zoomOut(_:)),
        #selector(TimelineCommands.zoomToSequence(_:)),
    ]
}
