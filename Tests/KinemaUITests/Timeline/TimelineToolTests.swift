// OWNER: Timeline workstream. Each tool's mouse gesture as model changes: synthetic mouse events through the
// input layer against a headless session, asserting the timeline and the undo stack (one step per gesture,
// Escape restores).
import AppKit
import Foundation
import Testing
import KinemaCore
@testable import KinemaUI

@MainActor @Suite(.serialized) struct TimelineToolTests {
    /// V1/A1 (and V2/A2 when asked): clips at frames 0, 40, 80 (30 long, 10-frame gaps) or 0, 30, 60
    /// (adjacent). 10 points per frame unless `pps` says otherwise.
    static func make(tracks: Int = 2, gap: Int = 10, pps: Double = 300) throws -> (EditorSession, TimelinePanelView, NSWindow) {
        let session = try TL.session(TL.project(video: tracks, audio: tracks, perTrack: 3, length: 30, gap: gap))
        let (panel, window) = TL.panel(session)
        TL.setView(panel, pps: pps)
        return (session, panel, window)
    }

    static func v1(_ session: EditorSession) -> [Clip] { session.timeline!.videoTracks[0].clips }
    static func a1(_ session: EditorSession) -> [Clip] { session.timeline!.audioTracks[0].clips }

    // MARK: Selection tool

    @Test func dragMovesTheClipAndItsLinkedPartnerAsOneUndoStep() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let clip = Self.v1(session)[0]
        let start = TL.centre(of: clip.id, panel)
        TL.drag(panel, from: start, to: CGPoint(x: start.x + 50, y: start.y))
        #expect(Self.v1(session)[0].start == TL.frames(5))
        #expect(Self.a1(session)[0].start == TL.frames(5))
        #expect(session.undoName == "Move")
        session.undo()
        #expect(Self.v1(session)[0].start == .zero && !session.canUndo)
    }

    @Test func escapeDuringADragPutsEverythingBack() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let clip = Self.v1(session)[0]
        let original = session.timeline
        let start = TL.centre(of: clip.id, panel)
        TL.drag(panel, from: start, to: CGPoint(x: start.x + 120, y: start.y), release: false)
        #expect(Self.v1(session)[0].start != .zero)
        TL.escape(panel)
        #expect(Self.v1(session)[0].start == .zero && !session.canUndo && panel.gesture == nil)
        #expect(session.timeline == original)
    }

    @Test func dragsSnapToEdgesOnlyWhenSnappingIsOn() throws {
        // 2 points per frame: the 8-point snap distance is 4 frames.
        let (session, panel, window) = try Self.make(pps: 60)
        defer { window.close() }
        let clip = Self.v1(session)[0]
        let start = TL.centre(of: clip.id, panel)
        TL.drag(panel, from: start, to: CGPoint(x: start.x + 14, y: start.y), release: false)
        // Moved 7 frames, its end (37) snapped to the next clip's start (40).
        #expect(Self.v1(session)[0].start == TL.frames(10))
        #expect(panel.overlay.snapTime == TL.frames(40))
        panel.inputView.mouseUp(with: TL.mouse(.leftMouseUp, panel, CGPoint(x: start.x + 14, y: start.y)))
        #expect(panel.overlay.snapTime == nil)
        session.undo()
        session.isSnappingEnabled = false
        TL.drag(panel, from: start, to: CGPoint(x: start.x + 14, y: start.y))
        #expect(Self.v1(session)[0].start == TL.frames(7))
    }

    @Test func commandDragInsertsAndShiftsSyncLockedTracks() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let third = Self.v1(session)[2]
        let p = TL.centre(of: third.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x - 400, y: p.y), .command)
        let v1 = Self.v1(session)
        #expect(v1.map(\.start) == [0, 40, 70].map { TL.frames($0) })
        #expect(v1[1].id == third.id)
        #expect(session.timeline!.videoTracks[1].clips.map(\.start).contains(TL.frames(70)))
        #expect(session.undoName == "Insert")
    }

    @Test func optionDragDuplicatesOneClipOfALinkedPair() throws {
        let (session, panel, window) = try Self.make(pps: 60)
        defer { window.close() }
        let first = Self.v1(session)[0]
        let p = TL.centre(of: first.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x + 230, y: p.y), .option)
        let v1 = Self.v1(session)
        #expect(v1.count == 4 && v1[0].id == first.id && v1[3].start == TL.frames(115))
        #expect(Self.a1(session).count == 3)
        #expect(session.selectedClipIDs == [v1[3].id] && session.undoName == "Duplicate")
    }

    @Test func clickingSelectsWithLinksAndModifiers() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let v = Self.v1(session)
        let a = Self.a1(session)
        TL.click(panel, TL.centre(of: v[0].id, panel))
        #expect(session.selectedClipIDs == [v[0].id, a[0].id])
        TL.click(panel, TL.centre(of: v[1].id, panel), .shift)
        #expect(session.selectedClipIDs == [v[0].id, a[0].id, v[1].id, a[1].id])
        TL.click(panel, TL.centre(of: v[1].id, panel), .command)
        #expect(session.selectedClipIDs == [v[0].id, a[0].id])
        // ⌥-click picks one of a linked pair.
        TL.click(panel, TL.centre(of: v[2].id, panel), .option)
        #expect(session.selectedClipIDs == [v[2].id])
        // Clicking empty track deselects.
        TL.click(panel, CGPoint(x: TL.x(TL.frames(35), panel), y: TL.centre(of: v[0].id, panel).y))
        #expect(session.selectedClipIDs.isEmpty)
        // Clicking one clip of a multiple selection selects just it (on release, when no drag happened).
        session.selectedClipIDs = Set(session.timeline!.allClips.map(\.id))
        TL.click(panel, TL.centre(of: v[1].id, panel))
        #expect(session.selectedClipIDs == [v[1].id, a[1].id])
    }

    @Test func marqueeSelectsClipsItTouchesAndTheirPartners() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let v = Self.v1(session)
        let y = TL.centre(of: v[0].id, panel).y
        TL.drag(panel, from: CGPoint(x: TL.x(TL.frames(33), panel), y: y - 5), to: CGPoint(x: TL.x(TL.frames(85), panel), y: y + 5))
        #expect(session.selectedClipIDs == Set([v[1].id, v[2].id] + Self.a1(session)[1...2].map(\.id)))
        #expect(panel.overlay.marquee == nil && panel.liveSelection == nil && !session.canUndo)
    }

    @Test func trimmingAnEdgeTrimsLinedUpPartners() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let clip = Self.v1(session)[0]
        let p = TL.edge(.tail, of: clip.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x - 50, y: p.y))
        #expect(Self.v1(session)[0].duration == TL.frames(25) && Self.a1(session)[0].duration == TL.frames(25))
        #expect(Self.v1(session)[1].start == TL.frames(40))
        #expect(session.undoName == "Trim")
        // A normal trim stops at the neighbour.
        let p2 = TL.edge(.tail, of: clip.id, panel)
        TL.drag(panel, from: p2, to: CGPoint(x: p2.x + 300, y: p2.y))
        #expect(Self.v1(session)[0].end == TL.frames(40))
    }

    @Test func commandTrimRipplesAndCommandAgainRolls() throws {
        let (session, panel, window) = try Self.make(tracks: 1, gap: 0)
        defer { window.close() }
        let first = Self.v1(session)[0]
        let p = TL.edge(.tail, of: first.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x - 50, y: p.y), .command)
        #expect(Self.v1(session).map(\.start) == [0, 25, 55].map { TL.frames($0) })
        #expect(session.undoName == "Ripple Trim")
        session.undo()
        // ⌘-click the same edge again: roll.
        TL.drag(panel, from: p, to: CGPoint(x: p.x - 50, y: p.y), .command)
        let v1 = Self.v1(session)
        #expect(v1[0].end == TL.frames(25) && v1[1].start == TL.frames(25) && v1[1].end == TL.frames(60))
        #expect(session.undoName == "Roll Edit")
    }

    @Test func doubleClickOpensTheClipsMediaInTheSourceMonitor() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let clip = Self.v1(session)[1]
        TL.click(panel, TL.centre(of: clip.id, panel), clicks: 2)
        #expect(session.sourceAssetID == clip.assetID)
    }

    // MARK: Other tools

    @Test func razorCutsLinkedClipsOrEveryTrack() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.tool = .razor
        let clip = Self.v1(session)[0]
        let y = TL.centre(of: clip.id, panel).y
        TL.click(panel, CGPoint(x: TL.x(TL.frames(12), panel) + 2, y: y))
        #expect(Self.v1(session).count == 4 && Self.a1(session).count == 4)
        #expect(session.timeline!.videoTracks[1].clips.count == 3)
        #expect(Self.v1(session)[1].start == TL.frames(12) && session.undoName == "Razor")
        TL.click(panel, CGPoint(x: TL.x(TL.frames(50), panel), y: y), .shift)
        #expect(session.timeline!.videoTracks[1].clips.count == 4 && session.undoName == "Razor All Tracks")
    }

    @Test func razorShowsAPreviewLineThatFollowsThePointer() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.tool = .razor
        let p = CGPoint(x: TL.x(TL.frames(17), panel) + 1, y: TL.centre(of: Self.v1(session)[0].id, panel).y)
        panel.inputView.mouseMoved(with: TL.mouse(.mouseMoved, panel, p))
        #expect(panel.overlay.razor?.time == TL.frames(17))
        #expect(panel.overlay.razor?.addresses.count == 2)
    }

    @Test func slipShowsOtherSourceWithoutMovingTheClip() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.tool = .slip
        let clip = Self.v1(session)[1]
        let p = TL.centre(of: clip.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x + 40, y: p.y))
        let slipped = Self.v1(session)[1]
        #expect(slipped.start == clip.start && slipped.duration == clip.duration)
        #expect(slipped.sourceStart == clip.sourceStart - TL.frames(4))
        #expect(Self.a1(session)[1].sourceStart == clip.sourceStart - TL.frames(4))
        #expect(session.undoName == "Slip")
        #expect(panel.hud.isHidden)
    }

    @Test func slideMovesTheClipBetweenItsNeighbours() throws {
        let (session, panel, window) = try Self.make(tracks: 1, gap: 0)
        defer { window.close() }
        session.tool = .slide
        let middle = Self.v1(session)[1]
        let p = TL.centre(of: middle.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x + 40, y: p.y))
        let v1 = Self.v1(session)
        #expect(v1[0].end == TL.frames(34) && v1[1].start == TL.frames(34) && v1[2].start == TL.frames(64) && v1[2].end == TL.frames(90))
        #expect(session.undoName == "Slide")
    }

    @Test func rateStretchChangesSpeedToFitTheNewLength() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.tool = .rateStretch
        let clip = Self.v1(session)[0]
        let p = TL.edge(.tail, of: clip.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x + 300, y: p.y))
        let stretched = Self.v1(session)[0]
        // Stops at the next clip (frame 40): 30 frames of source over 40 = 75%.
        #expect(stretched.end == TL.frames(40) && abs(stretched.speed - 0.75) < 1e-9)
        #expect(stretched.sourceStart == clip.sourceStart && session.undoName == "Rate Stretch")
    }

    @Test func rippleAndRollingEditToolsGrabTheNearestEdit() throws {
        let (session, panel, window) = try Self.make(tracks: 1, gap: 0)
        defer { window.close() }
        let y = TL.centre(of: Self.v1(session)[0].id, panel).y
        let cut = TL.x(TL.frames(30), panel)
        session.tool = .rippleEdit
        TL.drag(panel, from: CGPoint(x: cut - 2, y: y), to: CGPoint(x: cut - 52, y: y))
        #expect(Self.v1(session).map(\.start) == [0, 25, 55].map { TL.frames($0) } && session.undoName == "Ripple Trim")
        session.undo()
        session.tool = .rollingEdit
        TL.drag(panel, from: CGPoint(x: cut + 1, y: y), to: CGPoint(x: cut + 51, y: y))
        let v1 = Self.v1(session)
        #expect(v1[0].end == TL.frames(35) && v1[1].start == TL.frames(35) && v1[1].end == TL.frames(60) && session.undoName == "Roll Edit")
    }

    @Test func trackSelectForwardSelectsEverythingAfterTheClick() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.tool = .trackSelectForward
        TL.click(panel, CGPoint(x: TL.x(TL.frames(35), panel), y: TL.centre(of: Self.v1(session)[0].id, panel).y))
        #expect(session.selectedClipIDs.count == 8)
        TL.click(panel, CGPoint(x: TL.x(TL.frames(35), panel), y: TL.centre(of: Self.v1(session)[0].id, panel).y), .shift)
        #expect(session.selectedClipIDs == Set(Self.v1(session)[1...2].map(\.id)))
    }

    @Test func penAddsAndDragsVolumeKeyframes() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.tool = .pen
        let clip = Self.a1(session)[0]
        let layout = panel.layoutModel
        let rect = layout.clipRect(start: clip.start, end: clip.end, on: .audio(0))
        let band = try #require(RubberBand(clip: clip, kind: .audio, rect: rect, layout: layout))
        let p = CGPoint(x: TL.x(TL.frames(10), panel), y: band.y(forValue: 0))
        TL.drag(panel, from: p, to: CGPoint(x: p.x, y: band.y(forValue: -12)))
        let keyframes = Self.a1(session)[0].volume.keyframes
        #expect(keyframes.count == 1)
        #expect(keyframes.first?.time == clip.sourceTime(at: TL.frames(10)))
        #expect(abs((keyframes.first?.value.number ?? 0) + 12) < 0.5)
        #expect(session.undoName == "Volume Keyframe")
        // ⌥-click the keyframe removes it.
        let kp = band.point(for: keyframes[0])
        TL.click(panel, CGPoint(x: kp.x, y: RubberBand(clip: Self.a1(session)[0], kind: .audio, rect: rect, layout: layout)!.point(for: keyframes[0]).y), .option)
        #expect(Self.a1(session)[0].volume.keyframes.isEmpty && session.undoName == "Delete Keyframe")
        _ = kp
    }

    @Test func fadeHandlesSetFadeLengths() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let clip = Self.a1(session)[0]
        let rect = panel.layoutModel.clipRect(start: clip.start, end: clip.end, on: .audio(0))
        TL.drag(panel, from: CGPoint(x: rect.minX + 3, y: rect.minY + 3), to: CGPoint(x: rect.minX + 60, y: rect.minY + 3))
        #expect(Self.a1(session)[0].fadeIn == TL.frames(6) && session.undoName == "Fade In")
        TL.drag(panel, from: CGPoint(x: rect.maxX - 3, y: rect.minY + 3), to: CGPoint(x: rect.maxX - 103, y: rect.minY + 3))
        #expect(Self.a1(session)[0].fadeOut == TL.frames(10) && session.undoName == "Fade Out")
    }

    @Test func transitionsMoveAndResizeWithinTheirClips() throws {
        let (session, panel, window) = try Self.make(tracks: 1, gap: 0)
        defer { window.close() }
        session.editTimeline("Add") { $0.addTransition(typeID: BuiltIn.crossDissolve, at: TL.frames(30), on: .video(0), duration: TL.frames(10)) }
        let transition = try #require(session.timeline?.videoTracks[0].transitions.first)
        #expect(transition.range == TimeRange(start: TL.frames(25), end: TL.frames(35)))
        let row = panel.layoutModel.rowRect(for: .video(0))
        let y = row.maxY - 8
        // Drag the tail edge out by 5 frames.
        TL.drag(panel, from: CGPoint(x: TL.x(TL.frames(35), panel) - 1, y: y), to: CGPoint(x: TL.x(TL.frames(40), panel) - 1, y: y))
        #expect(session.timeline?.videoTracks[0].transitions.first?.range == TimeRange(start: TL.frames(25), end: TL.frames(40)))
        #expect(session.undoName == "Trim Transition" && session.selectedTransitionID == transition.id)
        // Drag the body left 22 frames: it keeps its length and stops where its cut would leave it (Core's
        // `moveTransitionEdge` lets a side run past the incoming clip's 10-frame head handle, repeating the
        // edge frame, so the cut is what stops it now, not the handle).
        TL.drag(panel, from: CGPoint(x: TL.x(TL.frames(32), panel), y: y), to: CGPoint(x: TL.x(TL.frames(10), panel), y: y))
        let moved = try #require(session.timeline?.videoTracks[0].transitions.first)
        #expect(moved.range == TimeRange(start: TL.frames(15), end: TL.frames(30)) && session.undoName == "Move Transition")
        #expect(session.timeline?.isValid == true)
        // Delete removes the selected transition.
        TL.key(panel, "\u{7F}", keyCode: 51)
        #expect(session.timeline?.videoTracks[0].transitions.isEmpty == true)
    }

    @Test func handZoomRulerAndDivider() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.tool = .hand
        TL.drag(panel, from: CGPoint(x: 500, y: 100), to: CGPoint(x: 400, y: 100))
        #expect(abs(panel.startTime.seconds - 100.0 / 300) < 1e-6)
        #expect(!session.canUndo)
        session.tool = .zoom
        TL.click(panel, CGPoint(x: 200, y: 100))
        #expect(panel.pointsPerSecond == 600)
        TL.click(panel, CGPoint(x: 200, y: 100), .option)
        #expect(panel.pointsPerSecond == 300)
        // The ruler moves the playhead to the frame under the pointer.
        TL.setView(panel, pps: 300)
        let rulerPoint = CGPoint(x: TL.x(TL.frames(20), panel) + 3, y: 10)
        panel.ruler.mouseDown(with: TL.mouse(.leftMouseDown, panel, rulerPoint, in: panel.ruler))
        panel.ruler.mouseUp(with: TL.mouse(.leftMouseUp, panel, rulerPoint, in: panel.ruler))
        #expect(session.program.currentTime == TL.frames(20))
        #expect(abs((panel.playheadX ?? 0) - 0.5 - (panel.clipAreaFrame.minX + TL.x(TL.frames(20), panel))) <= 0.5)
        // Dragging the divider gives the video tracks more room.
        session.tool = .selection
        let before = panel.dividerFraction
        let divider = panel.layoutModel.dividerRect
        TL.drag(panel, from: CGPoint(x: 300, y: divider.midY), to: CGPoint(x: 300, y: divider.midY + 40))
        #expect(panel.dividerFraction > before)
    }

    @Test func dragAPastTheEdgeAutoscrolls() throws {
        let (session, panel, window) = try Self.make(pps: 60)
        defer { window.close() }
        let clip = Self.v1(session)[0]
        let p = TL.centre(of: clip.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: panel.clipAreaFrame.width + 40, y: p.y), release: false)
        #expect(panel.autoscrollTimer != nil)
        TL.escape(panel)
        #expect(panel.autoscrollTimer == nil)
    }

    @Test func trackHeightDragsFromTheHeaderEdge() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let row = try #require(panel.headers.rows[.audio(0)])
        let edge = CGPoint(x: 50, y: row.bounds.height - 2)
        row.mouseDown(with: TL.mouse(.leftMouseDown, panel, edge, in: row))
        row.mouseDragged(with: TL.mouse(.leftMouseDragged, panel, CGPoint(x: 50, y: edge.y + 20), in: row))
        row.mouseUp(with: TL.mouse(.leftMouseUp, panel, CGPoint(x: 50, y: edge.y + 20), in: row))
        #expect(session.timeline?.audioTracks[0].height == 68 && session.undoName == "Track Height")
        // The header buttons are undoable switches.
        row.lock.performClick(nil)
        #expect(session.timeline?.audioTracks[0].isLocked == true && session.undoName == "Lock Track")
        panel.headers.rows[.video(0)]?.eye.performClick(nil)
        #expect(session.timeline?.videoTracks[0].isEnabled == false)
        // Renaming in place goes through Core's `renameTrack`.
        let video = try #require(panel.headers.rows[.video(0)])
        video.beginRename()
        video.name.stringValue = "  Interviews "
        video.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        #expect(session.timeline?.videoTracks[0].name == "Interviews" && session.undoName == "Rename Track")
    }

    @Test func trimShowsAReadoutAndTellsTheMonitorWhichFrames() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        var previews: [TimelineTrimPreview?] = []
        panel.onTrimPreview = { previews.append($0) }
        let clip = Self.v1(session)[0]
        let p = TL.edge(.tail, of: clip.id, panel)
        TL.drag(panel, from: p, to: CGPoint(x: p.x - 50, y: p.y), release: false)
        #expect(!panel.hud.isHidden)
        #expect(panel.hud.text == "−00:00:00:05   00:00:00:25")
        #expect(panel.overlay.highlightCut?.time == TL.frames(25))
        let last = try #require(previews.last ?? nil)
        #expect(last.incomingFrame == TL.frames(25) && last.outgoingFrame == TL.frames(24) && last.duration == TL.frames(25))
        panel.inputView.mouseUp(with: TL.mouse(.leftMouseUp, panel, CGPoint(x: p.x - 50, y: p.y)))
        #expect(panel.hud.isHidden && previews.last! == nil && panel.overlay.highlightCut == nil)
    }

    static func scroll(_ panel: TimelinePanelView, dx: Int32, dy: Int32, at point: CGPoint, _ flags: CGEventFlags = []) -> NSEvent {
        let location = panel.inputView.convert(point, to: nil)
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)!
        cg.flags = flags
        let screen = panel.window!.convertPoint(toScreen: location)
        cg.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.height ?? 0) - screen.y)
        return NSEvent(cgEvent: cg)!
    }

    @Test func trackpadScrollsTimeAndTracksAndOptionScrollZooms() throws {
        let (session, panel, window) = try Self.make(tracks: 3, pps: 300)
        defer { window.close() }
        _ = session
        let point = CGPoint(x: 300, y: panel.layoutModel.dividerY + 20)
        // Two-finger swipe left: content moves left, later time comes into view.
        panel.inputView.scrollWheel(with: Self.scroll(panel, dx: -60, dy: 0, at: point))
        #expect(panel.startTime > .zero)
        let start = panel.startTime
        panel.inputView.scrollWheel(with: Self.scroll(panel, dx: 30, dy: 0, at: point))
        #expect(panel.startTime < start)
        // ⌥-scroll zooms about the pointer.
        let pps = panel.pointsPerSecond
        let anchor = panel.layoutModel.time(atX: point.x)
        panel.inputView.scrollWheel(with: Self.scroll(panel, dx: 0, dy: 20, at: point, .maskAlternate))
        #expect(panel.pointsPerSecond != pps)
        #expect(abs(panel.layoutModel.time(atX: point.x).seconds - anchor.seconds) < 0.05 || panel.startTime == .zero)
    }

    @Test func contextMenusOfferWhatEachPlaceCanDo() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let clip = Self.v1(session)[0]
        let clipMenu = try #require(panel.contextMenu(at: TL.centre(of: clip.id, panel)))
        #expect(["Cut", "Copy", "Paste", "Delete", "Ripple Delete", "Group", "Ungroup", "Speed/Duration…", "Add Frame Hold",
                 "Insert Frame Hold Segment", "Join Through Edits", "Label"].allSatisfy { title in clipMenu.items.contains { $0.title == title } })
        #expect(session.selectedClipIDs.contains(clip.id))
        let gapMenu = try #require(panel.contextMenu(at: CGPoint(x: TL.x(TL.frames(35), panel), y: TL.centre(of: clip.id, panel).y)))
        #expect(gapMenu.items.map(\.title) == ["Close Gap", "Close All Gaps"])
        gapMenu.items[0].target.map { _ = ($0 as AnyObject).perform(gapMenu.items[0].action) }
        #expect(Self.v1(session)[1].start == TL.frames(30) && session.undoName == "Ripple Delete")
        let trackMenu = panel.trackMenu(for: .audio(0))
        #expect(trackMenu.items.contains { $0.title == "Add Audio Track" })
        let heights = try #require(trackMenu.items.first { $0.title == "Track Height" }?.submenu)
        let large = try #require(heights.items.first { $0.title == "Large" })
        _ = (large.target as AnyObject).perform(large.action)
        #expect(session.timeline?.audioTracks[0].height == Double(Theme.Timeline.trackHeightLarge))
        #expect(panel.rulerMenu(atX: 10).items.contains { $0.title == "Playback Auto-Scrolling" })
    }
}
