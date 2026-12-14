import Foundation
import Testing
@testable import KinemaCore

@Suite struct TransitionTests {
    /// A (0–60, source 0, 300 frames) | B (60–120, source 100) on V1 with a 20-frame centred dissolve.
    func dissolve() -> (Timeline, Clip, Clip, UUID) {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 60)
        let b = F.clip("B", 60, 60, source: 100)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0))], mode: .overwrite)
        let id = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(20))!
        return (timeline, a, b, id)
    }

    func range(_ timeline: Timeline, _ id: UUID) -> (Int, Int, Int)? {
        timeline.transition(id).map { (F.rate.frameIndex(at: $0.transition.range.start), F.rate.frameIndex(at: $0.transition.cut),
                                       F.rate.frameIndex(at: $0.transition.range.end)) }
    }

    @Test func alignmentAndHandles() {
        var (timeline, _, _, id) = dissolve()
        #expect(range(timeline, id)! == (50, 60, 70))
        #expect(timeline.alignment(ofTransition: id) == .center)
        let start = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(20), alignment: .startAtCut)!
        #expect(range(timeline, start)! == (60, 60, 80) && timeline.transition(id) == nil)
        let end = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(20), alignment: .endAtCut)!
        #expect(range(timeline, end)! == (40, 60, 60))

        // Short handles: B has only 4 frames before its first frame, so a centred 20 moves its weight after the cut.
        var short = F.timeline()
        let a = F.clip("A", 0, 60)
        let b = F.clip("B", 60, 60, source: 4)
        short.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0))], mode: .overwrite)
        let fitted = short.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(20))!
        #expect(range(short, fitted)! == (56, 60, 76))
        expectValid(short)
    }

    @Test func noHandlesRepeatsFramesAsPremiereDoes() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 60, limit: 60)
        let b = F.clip("B", 60, 60, source: 0)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0))], mode: .overwrite)
        let id = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(20))!
        #expect(range(timeline, id)! == (50, 60, 70))
        // The resolver holds the edge frames.
        let frame = FrameComposition(timeline: timeline, project: Project(), time: F.t(65))
        guard case .transition(let t) = frame.items.first else { Issue.record("no transition"); return }
        #expect(t.from != nil && t.to != nil)
        expectValid(timeline)
    }

    @Test func freeEdgeFadesLieInsideTheClip() {
        var timeline = F.timeline()
        let a = F.clip("A", 30, 60)
        timeline.place([PlacedClip(a, on: .video(0))], mode: .overwrite)
        let fadeIn = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(30), on: .video(0), duration: F.t(10), alignment: .endAtCut)!
        let fadeOut = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(90), on: .video(0), duration: F.t(10))!
        #expect(range(timeline, fadeIn)! == (30, 30, 40) && range(timeline, fadeOut)! == (80, 90, 90))
        let result1 = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(5), on: .video(0), duration: F.t(10))
        #expect(result1 == nil)
        expectValid(timeline)
    }

    @Test func transitionsFollowRollRippleAndSlide() {
        var (timeline, a, b, id) = dissolve()
        timeline.trim(a.id, edge: .tail, to: F.t(70), mode: .roll)
        #expect(range(timeline, id)! == (60, 70, 80))
        timeline.trim(a.id, edge: .tail, to: F.t(50), mode: .ripple)
        #expect(range(timeline, id)! == (40, 50, 60))
        #expect(timeline.clip(b.id)?.start == F.t(50))
        expectValid(timeline)

        var (moved, _, _, movedID) = dissolve()
        moved.place([PlacedClip(F.clip("Before", 0, 10), on: .video(1))], mode: .overwrite)
        moved.place([PlacedClip(F.clip("Ins", 0, 10), on: .video(0))], mode: .insert)
        #expect(range(moved, movedID)! == (60, 70, 80))
        expectValid(moved)
    }

    @Test func transitionsShrinkWithHandlesAndClips() {
        var (timeline, a, b, id) = dissolve()
        // Slip B so only 4 frames remain before its first frame: the part before the cut shrinks to 4.
        timeline.slip(b.id, by: F.t(-96))
        #expect(range(timeline, id)! == (56, 60, 70))
        // Trim A to 5 frames: the part before the cut can't exceed A.
        timeline.trim(a.id, edge: .head, to: F.t(57), mode: .normal)
        #expect(range(timeline, id)! == (57, 60, 70))
        expectValid(timeline)
    }

    @Test func transitionsGoWhenTheirCutGoes() {
        var (timeline, a, b, id) = dissolve()
        timeline.remove([b.id], ripple: false)
        #expect(timeline.transition(id) == nil)
        expectValid(timeline)

        var (moved, _, b2, id2) = dissolve()
        moved.move([b2.id], by: F.t(30))
        #expect(moved.transition(id2) == nil)
        expectValid(moved)

        var (overwritten, _, _, id3) = dissolve()
        overwritten.place([PlacedClip(F.clip("X", 55, 10), on: .video(0))], mode: .overwrite)
        #expect(overwritten.transition(id3) == nil)
        expectValid(overwritten)
        _ = a
    }

    @Test func splittingFollowsTheTailAndFadesTravelWithClips() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 60)
        timeline.place([PlacedClip(a, on: .video(0))], mode: .overwrite)
        let fade = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(10))!
        let right = timeline.split(at: F.t(30))
        #expect(range(timeline, fade)! == (50, 60, 60))
        #expect(timeline.transition(fade)?.address == .video(0))
        // The fade-out belongs to the right piece now: moving that piece up a track takes it along.
        timeline.move(Set(right), by: F.t(100), videoTrackDelta: 1)
        #expect(timeline.transition(fade)?.address == .video(1))
        #expect(range(timeline, fade)! == (150, 160, 160))
        expectValid(timeline)
    }

    @Test func dragEdgesAndSetDuration() {
        var (timeline, _, _, id) = dissolve()
        let result2 = timeline.moveTransitionEdge(id, edge: .start, to: F.t(30))
        #expect(result2 == F.t(30))
        #expect(range(timeline, id)! == (30, 60, 70))
        // Not past the outgoing clip's start.
        let result3 = timeline.moveTransitionEdge(id, edge: .start, to: F.t(-30))
        #expect(result3 == .zero)
        let result4 = timeline.moveTransitionEdge(id, edge: .end, to: F.t(500))
        #expect(result4 == F.t(120))
        let result5 = timeline.setTransitionDuration(id, to: F.t(30), alignment: .center)
        #expect(result5 == F.t(30))
        #expect(range(timeline, id)! == (45, 60, 75))
        expectValid(timeline)
    }

    @Test func neighbouringTransitionsNeverOverlap() {
        var timeline = F.timeline()
        let clips = [F.clip("A", 0, 30), F.clip("B", 30, 10, source: 100), F.clip("C", 40, 30, source: 100)]
        timeline.place(clips.map { PlacedClip($0, on: .video(0)) }, mode: .overwrite)
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(30), on: .video(0), duration: F.t(16))
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(40), on: .video(0), duration: F.t(16))
        expectValid(timeline)
        let list = timeline[.video(0)]!.transitions
        #expect(list.count == 2 && list[0].range.end <= list[1].range.start)
    }
}
