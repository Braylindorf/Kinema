// OWNER: App workstream (A1). Cut, copy, paste, paste insert, paste attributes and duplicate for clips,
// through Core's `copy`/`paste` (`TimelineClipboard` keeps transitions, links and groups) and
// `pasteAttributes`. The clipboard holds model values, so a paste is exact.
import AppKit
import Foundation
import KinemaCore

/// Which attributes Paste Attributes copies (the dialog's choices, mapped onto Core's `ClipAttributes`).
nonisolated public struct PasteAttributeOptions: Hashable, Sendable {
    public var motion = true
    public var opacity = true
    public var speed = false
    public var volume = true
    public var pan = true
    public var fades = false
    /// Effects to add, by index in the copied clip's effect list.
    public var effects: Set<Int> = []
    public var replacesEffects = false

    public init() {}

    /// The attributes for Core's `pasteAttributes`, apart from speed.
    public var attributes: ClipAttributes {
        var result: ClipAttributes = []
        if motion { result.insert(.motion) }
        if opacity { result.insert(.opacity) }
        if volume { result.insert(.volume) }
        if pan { result.insert(.pan) }
        if fades { result.insert(.fades) }
        if !effects.isEmpty { result.insert(.effects) }
        return result
    }
}

/// The app's clipboard: copied clips (Core's `TimelineClipboard`), keyframes and effects. In the app the
/// shared clipboard also writes copied clips to the system pasteboard, so copying anything else elsewhere
/// empties it as people expect; tests and diagnostics use ones with a private pasteboard or none, so they
/// never touch the user's clipboard.
@MainActor
public final class KinemaClipboard {
    /// The app's clipboard. `KinemaLauncher` points it at the general pasteboard for a normal launch.
    public static var shared = KinemaClipboard()

    /// The pasteboard copied clips also go to (nil keeps them in memory only).
    public let pasteboard: NSPasteboard?
    private var memory: TimelineClipboard?

    public init(pasteboard: NSPasteboard? = nil) { self.pasteboard = pasteboard }

    /// Copied timeline clips, with their transitions, links and track layout.
    public var clips: TimelineClipboard? {
        get {
            guard let pasteboard else { return memory }
            return KinemaPasteboard.clips(on: pasteboard)
        }
        set {
            memory = newValue
            guard let pasteboard else { return }
            if let newValue { KinemaPasteboard.write(newValue, to: pasteboard) } else { pasteboard.clearContents() }
        }
    }

    /// Copied keyframes, by time relative to the first, for the inspector's keyframe lanes.
    public var keyframes: [Keyframe]?
    /// Copied effects (the inspector's Copy on an effect), for Paste onto other clips.
    public var effects: [EffectInstance]?
}

extension SessionCommands {
    /// ⌘C: Core's `copy` of the selection (with its partners, unless ⌥-picked). Returns false when nothing
    /// is selected.
    @discardableResult
    public func copy() -> Bool {
        guard let timeline else { return false }
        let ids = session.selectedClipIDs
        guard let board = timeline.copy(linkedEditing(ids) ? timeline.selectionExpanded(ids, linked: true, grouped: false) : ids) else { return false }
        clipboard.clips = board
        session.statusMessage = "Copied \(board.items.count) \(board.items.count == 1 ? "clip" : "clips")"
        return true
    }

    /// ⌘X: copies, then removes the selection leaving a gap.
    public func cut() {
        guard copy() else { return }
        let ids = session.selectedClipIDs
        let linked = linkedEditing(ids)
        session.editTimeline("Cut") { $0.remove(ids, ripple: false, linked: linked) }
        session.selectedClipIDs = []
    }

    /// ⌘V / ⇧⌘V: Core's `paste` at the playhead onto the lowest targeted tracks; selects what was pasted
    /// and moves the playhead to its end (as Premiere does).
    public func paste(insert: Bool = false) {
        guard let timeline, let board = clipboard.clips, !board.isEmpty else { return }
        let time = timeline.frameRate.floor(playhead)
        var pasted: [UUID] = []
        session.editTimeline(insert ? "Paste Insert" : "Paste") { pasted = $0.paste(board, at: time, mode: insert ? .insert : .overwrite) }
        guard !pasted.isEmpty else { session.statusMessage = "There's no track to paste onto."; return }
        session.selectedClipIDs = Set(pasted)
        session.selectedTransitionID = nil
        session.program.seek(to: time + board.duration)
    }

    /// Duplicate: Core's `duplicate`, a copy of the selection placed right after it on the same tracks.
    public func duplicateSelection() {
        let clips = selectedClips
        guard let end = clips.map(\.end).max() else { return }
        let ids = Set(clips.map(\.id))
        var copies: [UUID] = []
        session.editTimeline("Duplicate") { copies = $0.duplicate(ids, to: end) }
        if !copies.isEmpty { session.selectedClipIDs = Set(copies) }
    }

    /// ⌥⌘V: Core's `pasteAttributes` from the first copied clip of each kind onto the selected clips of
    /// that kind (only the chosen effects), and its speed through Core's `setSpeed` when chosen.
    public func pasteAttributes(_ options: PasteAttributeOptions) {
        guard let items = clipboard.clips?.items, let timeline else { return }
        let sources: [TrackKind: Clip] = [.video: items.first { $0.kind == .video }?.clip, .audio: items.first { $0.kind == .audio }?.clip]
            .compactMapValues { $0 }
        let targets = Dictionary(grouping: selectedClips.compactMap { clip in timeline.locate(clip.id).map { ($0.address.kind, clip.id) } },
                                 by: \.0).mapValues { Set($0.map(\.1)) }
        guard !targets.isEmpty else { return }
        session.editTimeline("Paste Attributes") { timeline in
            for (kind, ids) in targets {
                guard var source = sources[kind] ?? sources.values.first else { continue }
                source.effects = source.effects.enumerated().filter { options.effects.contains($0.offset) }.map(\.element)
                if options.replacesEffects, !options.effects.isEmpty { timeline.removeAttributes(.effects, from: ids) }
                timeline.pasteAttributes(from: source, to: ids, options.attributes)
                if options.speed { timeline.setSpeed(ids, to: source.speed, reversed: source.isReversed, ripple: false) }
            }
        }
    }
}
