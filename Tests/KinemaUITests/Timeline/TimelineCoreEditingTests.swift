// OWNER: Timeline workstream. The panel's gestures and commands as Core edits: linked picture and sound
// stay aligned through every trim tool, groups select and move together, multi-edit trims, copy and paste
// keep transitions, and the commands Core made possible (frame holds, gaps, through edits, alignment).
import AppKit
import Foundation
import Testing
import KinemaCore
@testable import KinemaUI

@MainActor @Suite(.serialized) struct TimelineCoreEditingTests {
    /// V1/A1 (and V2/A2 when asked), clips linked pairwise: at frames 0, 30, 60 (adjacent) or 0, 40, 80
    /// with `gap` 10. 10 points per frame.
    static func make(tracks: Int = 1, gap: Int = 0) throws -> (EditorSession, TimelinePanelView, NSWindow) {
        let session = try TL.session(TL.project(video: tracks, audio: tracks, perTrack: 3, length: 30, gap: gap))
        let (panel, window) = TL.panel(session)
        TL.setView(panel, pps: 300)
        return (session, panel, window)
    }

    static func v1(_ session: EditorSession) -> [Clip] { session.timeline!.videoTracks[0].clips }
    static func a1(_ session: EditorSession) -> [Clip] { session.timeline!.audioTracks[0].clips }

    /// Every V1 clip has an A1 partner at the same place playing the same source.
    static func pictureAndSoundAligned(_ session: EditorSession) -> Bool {
        let video = v1(session)
        let audio = a1(session)
        return video.count == audio.count && zip(video, audio).allSatisfy { v, a in
            v.start == a.start && v.duration == a.duration && v.sourceStart == a.sourceStart && v.linkID == a.linkID
        }
    }

    // MARK: Linked editing

    @Test func rippleRollSlipAndSlideKeepLinkedPictureAndSoundAligned() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let original = session.timeline
        let first = Self.v1(session)[0]
        let middle = Self.v1(session)[1]

        // ⌘-drag an edge: a ripple trim of the picture and its sound together.
        let tail = TL.edge(.tail, of: first.id, panel)
        TL.drag(panel, from: tail, to: CGPoint(x: tail.x - 50, y: tail.y), .command)
        #expect(Self.a1(session).map(\.start) == [0, 25, 55].map { TL.frames($0) })
        #expect(Self.pictureAndSoundAligned(session) && session.undoName == "Ripple Trim")
        session.undo()
        #expect(session.timeline == original)

        // Rolling Edit tool on the cut.
        session.tool = .rollingEdit
        let y = TL.centre(of: first.id, panel).y
        TL.drag(panel, from: CGPoint(x: TL.x(TL.frames(30), panel) + 1, y: y), to: CGPoint(x: TL.x(TL.frames(35), panel) + 1, y: y))
        #expect(Self.a1(session)[0].end == TL.frames(35) && Self.a1(session)[1].start == TL.frames(35))
        #expect(Self.pictureAndSoundAligned(session) && session.undoName == "Roll Edit")
        session.undo()

        // Slip: the sound shows the same new source as the picture.
        session.tool = .slip
        let body = TL.centre(of: middle.id, panel)
        TL.drag(panel, from: body, to: CGPoint(x: body.x + 40, y: body.y))
        #expect(Self.a1(session)[1].sourceStart == middle.sourceStart - TL.frames(4))
        #expect(Self.pictureAndSoundAligned(session) && session.undoName == "Slip")
        session.undo()

        // Slide: both move between their neighbours.
        session.tool = .slide
        TL.drag(panel, from: body, to: CGPoint(x: body.x + 40, y: body.y))
        #expect(Self.a1(session)[1].start == TL.frames(34) && Self.a1(session)[0].end == TL.frames(34) && Self.a1(session)[2].start == TL.frames(64))
        #expect(Self.pictureAndSoundAligned(session) && session.undoName == "Slide")
        session.undo()
        #expect(session.timeline == original && !session.canUndo)
    }

    @Test func optionTrimsOneClipAndSyncLocksDecideWhatRipples() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let first = Self.v1(session)[0]
        let tail = TL.edge(.tail, of: first.id, panel)
        // ⌥⌘: ripple the picture alone. Its sound still fills that time on the sync-locked A1, so Core
        // closes nothing (a ripple never slides one track against another) and no undo step is recorded.
        TL.drag(panel, from: tail, to: CGPoint(x: tail.x - 50, y: tail.y), [.command, .option])
        #expect(Self.v1(session).map(\.start) == [0, 30, 60].map { TL.frames($0) } && !session.canUndo)
        // With A1's sync lock off, the picture ripples and the sound stays. (A click on a clip body first,
        // so this ⌘ on the same edge is a ripple again rather than the ⌘-twice roll.)
        session.editTimeline("Sync Lock") { $0.audioTracks[0].isSyncLocked = false }
        TL.click(panel, TL.centre(of: Self.v1(session)[2].id, panel))
        TL.drag(panel, from: tail, to: CGPoint(x: tail.x - 50, y: tail.y), [.command, .option])
        #expect(Self.v1(session).map(\.start) == [0, 25, 55].map { TL.frames($0) })
        #expect(Self.a1(session).map(\.start) == [0, 30, 60].map { TL.frames($0) })
    }

    @Test func optionClickPicksOneClipThatEditsTreatAlone() throws {
        let (session, panel, window) = try Self.make(gap: 10)
        defer { window.close() }
        let video = Self.v1(session)[1]
        TL.click(panel, TL.centre(of: video.id, panel), .option)
        #expect(session.selectedClipIDs == [video.id])
        TL.key(panel, "\u{7F}", keyCode: 51)
        #expect(Self.v1(session).count == 2 && Self.a1(session).count == 3 && session.undoName == "Delete")
        // A plain click selects the pair again, and Delete takes both.
        let next = Self.v1(session)[1]
        TL.click(panel, TL.centre(of: next.id, panel))
        TL.key(panel, "\u{7F}", keyCode: 51)
        #expect(Self.v1(session).count == 1 && Self.a1(session).count == 2)
    }

    // MARK: Groups

    @Test func groupedClipsSelectAndMoveTogether() throws {
        let (session, panel, window) = try Self.make(tracks: 2, gap: 10)
        defer { window.close() }
        let first = Self.v1(session)[0]
        let other = session.timeline!.videoTracks[1].clips[1]
        session.selectedClipIDs = [first.id, other.id]
        TL.key(panel, "g", .command)
        #expect(session.undoName == "Group")
        let group = try #require(session.timeline?.clip(first.id)?.groupID)
        #expect(session.timeline?.clip(other.id)?.groupID == group)

        // Clicking one member selects the group and every member's linked sound.
        TL.click(panel, CGPoint(x: TL.x(TL.frames(35), panel), y: TL.centre(of: first.id, panel).y))
        TL.click(panel, TL.centre(of: first.id, panel))
        let otherSound = session.timeline!.audioTracks[1].clips[1].id
        #expect(session.selectedClipIDs == [first.id, Self.a1(session)[0].id, other.id, otherSound])

        // Dragging it moves them all.
        let p = TL.centre(of: first.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x + 50, y: p.y))
        #expect(session.timeline?.clip(first.id)?.start == TL.frames(5) && session.timeline?.clip(other.id)?.start == TL.frames(45))
        #expect(session.timeline?.clip(otherSound)?.start == TL.frames(45) && Self.a1(session)[0].start == TL.frames(5))
        #expect(session.undoName == "Move")

        // ⇧⌘G ungroups; then a click selects one linked pair again.
        TL.key(panel, "g", [.command, .shift])
        #expect(session.undoName == "Ungroup" && session.timeline?.clip(first.id)?.groupID == nil && session.timeline?.clip(other.id)?.groupID == nil)
        TL.click(panel, TL.centre(of: first.id, panel))
        #expect(session.selectedClipIDs == [first.id, Self.a1(session)[0].id])
    }

    // MARK: Multi-edit trims

    @Test func shiftPickedEditPointsTrimTogether() throws {
        let (session, panel, window) = try Self.make(tracks: 2, gap: 10)
        defer { window.close() }
        let first = Self.v1(session)[0]
        let other = session.timeline!.videoTracks[1].clips[1]
        // ⇧-click one edge, then ⇧-drag another: both edges move by the same amount, with their sound.
        TL.click(panel, TL.edge(.tail, of: first.id, panel), .shift)
        #expect(panel.selectedEdits == [EditPoint(first.id, .tail)] && !session.canUndo)
        let p = TL.edge(.tail, of: other.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x - 50, y: p.y), .shift)
        #expect(panel.selectedEdits == [EditPoint(first.id, .tail), EditPoint(other.id, .tail)])
        #expect(session.timeline?.clip(first.id)?.end == TL.frames(25) && session.timeline?.clip(other.id)?.end == TL.frames(65))
        #expect(Self.a1(session)[0].end == TL.frames(25) && session.timeline?.audioTracks[1].clips[1].end == TL.frames(65))
        #expect(session.undoName == "Multi-Edit Trim")
        // ⌥→ trims the picked edges a frame.
        TL.key(panel, String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)), [.option, .numericPad, .function])
        #expect(session.timeline?.clip(first.id)?.end == TL.frames(26) && session.timeline?.clip(other.id)?.end == TL.frames(66))
        // One undo puts each step back; ⇧-clicking a picked edge drops it; clicking a clip drops them all.
        session.undo()
        session.undo()
        #expect(session.timeline?.clip(first.id)?.end == TL.frames(30) && session.timeline?.clip(other.id)?.end == TL.frames(70))
        TL.click(panel, TL.edge(.tail, of: first.id, panel), .shift)
        #expect(panel.selectedEdits == [EditPoint(other.id, .tail)])
        TL.click(panel, TL.centre(of: first.id, panel))
        #expect(panel.selectedEdits.isEmpty)
    }

    @Test func multiEditRippleShiftsWhatFollowsEachPickedEdge() throws {
        let (session, panel, window) = try Self.make(tracks: 2)
        defer { window.close() }
        session.tool = .rippleEdit
        // Ripple Edit tool: ⇧-pick V1's first cut and V2's second, then drag one of them.
        let first = Self.v1(session)[0]
        let other = session.timeline!.videoTracks[1].clips[1]
        TL.click(panel, TL.edge(.tail, of: first.id, panel), .shift)
        let p = TL.edge(.tail, of: other.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x - 40, y: p.y), .shift)
        // Both tails rippled 4 frames earlier; everything after each shifted with it, picture and sound.
        #expect(Self.v1(session).map(\.start) == [0, 26, 56].map { TL.frames($0) })
        #expect(session.timeline!.videoTracks[1].clips.map(\.end) == [30, 56, 86].map { TL.frames($0) })
        #expect(Self.pictureAndSoundAligned(session) && session.undoName == "Multi-Edit Ripple Trim")
    }

    // MARK: Clipboard

    @Test func copyAndPasteKeepTheTransitionBetweenTheClips() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.editTimeline("Add") { $0.addTransition(typeID: BuiltIn.crossDissolve, at: TL.frames(30), on: .video(0), duration: TL.frames(10)) }
        session.selectedClipIDs = [Self.v1(session)[0].id, Self.v1(session)[1].id]
        TL.key(panel, "c", .command)
        // Paste at the end of the sequence (the playhead can't go further).
        session.program.seek(to: TL.frames(90))
        TL.key(panel, "v", .command)
        let transitions = session.timeline!.videoTracks[0].transitions
        #expect(transitions.map(\.cut) == [TL.frames(30), TL.frames(120)])
        #expect(transitions.last?.range == TimeRange(start: TL.frames(115), end: TL.frames(125)))
        #expect(transitions.last?.id != transitions.first?.id)
        // The sound came along with its picture (linked selection), linked to the new pictures.
        #expect(Self.a1(session).count == 5 && Self.pictureAndSoundAligned(session))
        #expect(session.program.currentTime == TL.frames(150) && session.selectedClipIDs.count == 4)
    }

    // MARK: Commands Core made possible

    @Test func frameHoldCommandsFromTheClipMenu() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let first = Self.v1(session)[0]
        session.program.seek(to: TL.frames(10))
        let menu = try #require(panel.contextMenu(at: TL.centre(of: first.id, panel)))
        try Self.perform("Add Frame Hold", in: menu)
        #expect(Self.v1(session).count == 4 && Self.v1(session)[1].start == TL.frames(10) && Self.v1(session)[1].frameHold != nil)
        #expect(Self.v1(session)[0].frameHold == nil && session.undoName == "Add Frame Hold")
        #expect(session.selectedClipIDs == [Self.v1(session)[1].id])
        let held = Self.v1(session)[1].id
        let clear = try #require(panel.contextMenu(at: TL.centre(of: held, panel)))
        try Self.perform("Clear Frame Hold", in: clear)
        #expect(session.timeline?.clip(held)?.frameHold == nil)
        session.undo()
        session.undo()

        // Insert Frame Hold Segment: two seconds of the frame, rippling the picture and the sound after it.
        let insert = try #require(panel.contextMenu(at: TL.centre(of: first.id, panel)))
        try Self.perform("Insert Frame Hold Segment", in: insert)
        let v1 = Self.v1(session)
        #expect(v1[1].start == TL.frames(10) && v1[1].duration == TL.frames(60) && v1[1].frameHold != nil)
        #expect(v1.last?.end == TL.frames(150) && Self.a1(session).last?.end == TL.frames(150))
        // Audio clips have no frame hold commands.
        let audioMenu = try #require(panel.contextMenu(at: TL.centre(of: Self.a1(session)[2].id, panel)))
        #expect(!audioMenu.items.contains { $0.title == "Add Frame Hold" })
    }

    @Test func closeAllGapsFromTheGapMenu() throws {
        let (session, panel, window) = try Self.make(gap: 10)
        defer { window.close() }
        let menu = try #require(panel.contextMenu(at: CGPoint(x: TL.x(TL.frames(35), panel), y: TL.centre(of: Self.v1(session)[0].id, panel).y)))
        try Self.perform("Close All Gaps", in: menu)
        #expect(Self.v1(session).map(\.start) == [0, 30, 60].map { TL.frames($0) } && Self.pictureAndSoundAligned(session))
        #expect(session.undoName == "Close All Gaps")
    }

    @Test func joinThroughEditsMendsARazorCut() throws {
        let (session, panel, window) = try Self.make(gap: 10)
        defer { window.close() }
        let original = session.timeline
        session.tool = .razor
        let first = Self.v1(session)[0]
        TL.click(panel, CGPoint(x: TL.x(TL.frames(12), panel) + 2, y: TL.centre(of: first.id, panel).y))
        #expect(Self.v1(session).count == 4 && Self.a1(session).count == 4)
        session.tool = .selection
        let menu = try #require(panel.contextMenu(at: TL.centre(of: first.id, panel)))
        #expect(menu.items.first { $0.title == "Join Through Edits" }?.isEnabled == true)
        try Self.perform("Join Through Edits", in: menu)
        #expect(Self.v1(session).count == 3 && Self.a1(session).count == 3 && session.undoName == "Join Through Edits")
        #expect(session.timeline?.videoTracks == original?.videoTracks && session.timeline?.audioTracks == original?.audioTracks)
        // Nothing to join: the item is disabled.
        let none = try #require(panel.contextMenu(at: TL.centre(of: first.id, panel)))
        #expect(none.items.first { $0.title == "Join Through Edits" }?.isEnabled == false)
    }

    @Test func transitionAlignmentFromItsMenu() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.editTimeline("Add") { $0.addTransition(typeID: BuiltIn.crossDissolve, at: TL.frames(30), on: .video(0), duration: TL.frames(10)) }
        let id = try #require(session.timeline?.videoTracks[0].transitions.first?.id)
        let point = CGPoint(x: TL.x(TL.frames(31), panel), y: panel.layoutModel.rowRect(for: .video(0)).maxY - 8)
        let menu = try #require(panel.contextMenu(at: point))
        let alignment = try #require(menu.items.first { $0.title == "Alignment" }?.submenu)
        #expect(alignment.items.first { $0.title == "Center at Cut" }?.state == .on)
        try Self.perform("Start at Cut", in: alignment)
        #expect(session.timeline?.transition(id)?.transition.range == TimeRange(start: TL.frames(30), end: TL.frames(40)))
        #expect(session.timeline?.alignment(ofTransition: id) == .startAtCut && session.undoName == "Transition Alignment")
        let again = try #require(panel.contextMenu(at: CGPoint(x: TL.x(TL.frames(35), panel), y: point.y))?.items.first { $0.title == "Alignment" }?.submenu)
        #expect(again.items.first { $0.title == "Start at Cut" }?.state == .on)
    }

    @Test func speedDurationGoesThroughCoreWithTheLinkedSound() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let pair: Set<UUID> = [Self.v1(session)[0].id, Self.a1(session)[0].id]
        session.selectedClipIDs = [Self.v1(session)[0].id]
        panel.commands.setSpeed(0.5, reversed: false, ripple: true)
        #expect(Self.v1(session)[0].duration == TL.frames(60) && Self.v1(session)[1].start == TL.frames(60))
        #expect(Self.pictureAndSoundAligned(session) && Self.a1(session)[0].speed == 0.5 && session.undoName == "Speed/Duration")
        session.undo()
        // Without ripple a longer clip stops at the next one.
        session.selectedClipIDs = pair
        panel.commands.setSpeed(0.5, reversed: false, ripple: false)
        #expect(Self.v1(session)[0].duration == TL.frames(30) && Self.v1(session)[0].speed == 0.5 && Self.v1(session)[1].start == TL.frames(30))
    }

    // MARK: Helpers

    /// Runs the menu item titled `title` the way AppKit does.
    static func perform(_ title: String, in menu: NSMenu) throws {
        let item = try #require(menu.items.first { $0.title == title }, "no \(title) in \(menu.items.map(\.title))")
        #expect(item.isEnabled, "\(title) is disabled")
        _ = (item.target as AnyObject).perform(item.action)
    }
}
