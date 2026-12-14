import Foundation
import Testing
@testable import KinemaCore

@Suite struct PlaceAndRemoveTests {
    @Test func insertSplitsStraddlersOnSyncLockedTracksOnly() {
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.clip("A", 0, 100), on: .video(0)), PlacedClip(F.clip("Music", 0, 200), on: .audio(2)),
                        PlacedClip(F.clip("VO", 0, 200), on: .audio(1))], mode: .overwrite)
        timeline.mutateTrack(.audio(1)) { $0.isSyncLocked = false }
        timeline.place([PlacedClip(F.clip("B", 40, 10), on: .video(0))], mode: .insert)
        #expect(F.names(timeline, .video(0)) == ["A", "B", "A"])
        #expect(F.starts(timeline, .video(0)) == [0, 40, 50])
        // The sync-locked music is split and its tail shifts; the unlocked voice-over is untouched.
        #expect(F.starts(timeline, .audio(2)) == [0, 50])
        #expect(F.ends(timeline, .audio(2)) == [40, 210])
        #expect(timeline[.audio(2)]!.clips[1].sourceStart == F.t(40))
        #expect(F.starts(timeline, .audio(1)) == [0] && F.ends(timeline, .audio(1)) == [200])
        expectValid(timeline)
    }

    @Test func insertOnATrackWithoutSyncLockStillOpensTheGapThere() {
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.clip("A", 0, 100), on: .video(0))], mode: .overwrite)
        timeline.mutateTrack(.video(0)) { $0.isSyncLocked = false }
        timeline.place([PlacedClip(F.clip("B", 50, 10), on: .video(0))], mode: .insert)
        #expect(F.starts(timeline, .video(0)) == [0, 50, 60])
        expectValid(timeline)
    }

    @Test func lockedTracksNeverChange() {
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.clip("A", 0, 100), on: .video(0)), PlacedClip(F.clip("L", 0, 100), on: .video(1))], mode: .overwrite)
        timeline.mutateTrack(.video(1)) { $0.isLocked = true }
        let locked = timeline[.video(1)]
        timeline.place([PlacedClip(F.clip("B", 50, 10), on: .video(0)), PlacedClip(F.clip("X", 0, 10), on: .video(1))], mode: .insert)
        timeline.split(at: F.t(20))
        timeline.removeRange(TimeRange(start: F.t(0), end: F.t(30)), on: [.video(0), .video(1)], ripple: true)
        let lockedID = locked!.clips[0].id
        let result1 = timeline.trim(lockedID, edge: .tail, to: F.t(10), mode: .normal)
        #expect(result1 == F.t(10))
        let result2 = timeline.slip(lockedID, by: F.t(5))
        #expect(result2 == .zero)
        let result3 = timeline.move([lockedID], by: F.t(5))
        #expect(result3 == false)
        #expect(timeline[.video(1)] == locked)
        expectValid(timeline)
    }

    @Test func rippleDeleteClosesOnlyTimeEmptyOnEverySyncLockedTrack() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30), b = F.clip("B", 30, 30), c = F.clip("C", 60, 30)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0)), PlacedClip(c, on: .video(0)),
                        PlacedClip(F.clip("Under", 50, 40), on: .audio(0))], mode: .overwrite)
        // B covers 30–60; the sound under it starts at 50, so only 30–50 can close without breaking sync.
        timeline.remove([b.id], ripple: true)
        #expect(F.starts(timeline, .video(0)) == [0, 40])
        #expect(F.starts(timeline, .audio(0)) == [30])
        // Sync holds: C still starts 10 frames after the sound, as before.
        expectValid(timeline)
    }

    @Test func rippleDeleteOfLinkedPairClosesEverything() {
        var timeline = F.timeline()
        let first = F.linkedPair("A", 0, 30)
        let second = F.linkedPair("B", 30, 30)
        let third = F.linkedPair("C", 60, 30)
        timeline.place(first + second + third, mode: .overwrite)
        timeline.remove([second[0].clip.id], ripple: true, linked: true)
        #expect(F.starts(timeline, .video(0)) == [0, 30] && F.starts(timeline, .audio(0)) == [0, 30])
        #expect(timeline.duration == F.t(60))
        expectValid(timeline)
    }

    @Test func removingOneSideOfALinkUnlinksTheOther() {
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 0, 30)
        timeline.place(pair, mode: .overwrite)
        timeline.remove([pair[1].clip.id], ripple: false)
        #expect(timeline.clip(pair[0].clip.id)?.linkID == nil)
        expectValid(timeline)
    }

    @Test func jCutRippleDeleteClosesTheCommonSpan() {
        var timeline = F.timeline()
        var video = F.clip("V", 0, 40)
        var audio = F.clip("A", 0, 50)
        let link = UUID()
        video.linkID = link
        audio.linkID = link
        let next = F.clip("Next", 40, 40)
        let nextSound = F.clip("NextSound", 50, 30)
        timeline.place([PlacedClip(video, on: .video(0)), PlacedClip(audio, on: .audio(0)), PlacedClip(next, on: .video(0)),
                        PlacedClip(nextSound, on: .audio(0))], mode: .overwrite)
        timeline.remove([video.id, audio.id], ripple: true)
        // 0–40 is empty everywhere; 40–50 still has the next picture, so it stays.
        #expect(F.starts(timeline, .video(0)) == [0])
        #expect(F.starts(timeline, .audio(0)) == [10])
        expectValid(timeline)
    }

    @Test func extractRemovesTheRangeFromSyncLockedTracksToo() {
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.clip("A", 0, 100), on: .video(0)), PlacedClip(F.clip("Music", 0, 100), on: .audio(2))], mode: .overwrite)
        timeline.removeRange(TimeRange(start: F.t(20), end: F.t(50)), on: [.video(0)], ripple: true)
        #expect(F.ends(timeline, .video(0)) == [20, 70])
        #expect(F.ends(timeline, .audio(2)) == [20, 70])
        #expect(timeline[.audio(2)]!.clips[1].sourceStart == F.t(50))
        expectValid(timeline)

        // Lift leaves the gap and other tracks alone.
        var lifted = F.timeline()
        lifted.place([PlacedClip(F.clip("A", 0, 100), on: .video(0)), PlacedClip(F.clip("Music", 0, 100), on: .audio(2))], mode: .overwrite)
        lifted.inPoint = F.t(20)
        lifted.outPoint = F.t(50)
        let result4 = lifted.liftInOut(on: [.video(0)])
        #expect(result4)
        #expect(F.starts(lifted, .video(0)) == [0, 50] && F.ends(lifted, .audio(2)) == [100])
        let result5 = lifted.extractInOut(on: [.video(0)])
        #expect(result5 && lifted.inPoint == nil)
        expectValid(lifted)
    }

    @Test func markersRippleWithInsertAndExtract() {
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.clip("A", 0, 100), on: .video(0))], mode: .overwrite)
        let early = timeline.addMarker(Marker(time: F.t(10)))
        let inside = timeline.addMarker(Marker(time: F.t(30)))
        let late = timeline.addMarker(Marker(time: F.t(80)))
        timeline.place([PlacedClip(F.clip("B", 20, 10), on: .video(0))], mode: .insert)
        let times = { (id: UUID) in timeline.markers.first { $0.id == id }.map { F.rate.frameIndex(at: $0.time) } }
        #expect(times(early) == 10 && times(inside) == 40 && times(late) == 90)
        timeline.removeRange(TimeRange(start: F.t(35), end: F.t(60)), on: [.video(0)], ripple: true)
        #expect(times(inside) == 35 && times(late) == 65)
        expectValid(timeline)
    }

    @Test func splitKeepsLinksPerSideAndFades() {
        var timeline = F.timeline()
        var pair = F.linkedPair("A", 0, 60)
        pair[1].clip.fadeIn = F.t(5)
        pair[1].clip.fadeOut = F.t(5)
        timeline.place(pair, mode: .overwrite)
        let right = timeline.split(at: F.t(20), clipIDs: [pair[0].clip.id], linked: true)
        #expect(right.count == 2)
        let rightClips = right.compactMap { timeline.clip($0) }
        #expect(rightClips[0].linkID != nil && rightClips[0].linkID == rightClips[1].linkID)
        #expect(rightClips[0].linkID != pair[0].clip.linkID)
        #expect(timeline[.audio(0)]!.clips[0].fadeIn == F.t(5) && timeline[.audio(0)]!.clips[0].fadeOut == .zero)
        #expect(timeline[.audio(0)]!.clips[1].fadeOut == F.t(5))
        // A cut outside a clip or exactly at its start does nothing.
        let result6 = timeline.split(at: F.t(20))
        #expect(result6.isEmpty)
        let result7 = timeline.split(at: F.t(500))
        #expect(result7.isEmpty)
        expectValid(timeline)
    }
}

@Suite struct TrimTests {
    @Test func linkedTrimKeepsSoundInSync() {
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 0, 60, limit: 100)
        timeline.place(pair, mode: .overwrite)
        let result8 = timeline.trim(pair[0].clip.id, edge: .tail, to: F.t(90), mode: .normal, linked: true)
        #expect(result8 == F.t(90))
        #expect(F.ends(timeline, .video(0)) == [90] && F.ends(timeline, .audio(0)) == [90])
        // The source runs out at 100 frames for both.
        let result9 = timeline.trim(pair[1].clip.id, edge: .tail, to: F.t(500), mode: .normal, linked: true)
        #expect(result9 == F.t(100))
        #expect(F.ends(timeline, .video(0)) == [100])
        expectValid(timeline)
    }

    @Test func multiEditTrimTakesTheMostEveryPointAllows() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30, limit: 40)   // 10 frames of tail handle
        let b = F.clip("B", 0, 30, limit: 300)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(1)), PlacedClip(F.clip("Wall", 35, 10), on: .video(1))],
                       mode: .overwrite)
        // B can go 5 frames before it hits the wall, A 10 before its source ends: both get 5.
        let applied = timeline.trim([EditPoint(a.id, .tail), EditPoint(b.id, .tail)], by: F.t(20), mode: .normal)
        #expect(applied == F.t(5))
        #expect(F.ends(timeline, .video(0)) == [35] && F.ends(timeline, .video(1)) == [35, 45])
        expectValid(timeline)
    }

    @Test func rippleTrimShiftsEverythingAfterAndStopsAtASyncTracksClip() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(F.clip("B", 30, 30), on: .video(0)),
                        PlacedClip(F.clip("S", 20, 5), on: .audio(0)), PlacedClip(F.clip("S2", 40, 10), on: .audio(0))], mode: .overwrite)
        // Lengthen: the sound after the edit point shifts too.
        let result10 = timeline.trim(a.id, edge: .tail, to: F.t(40), mode: .ripple)
        #expect(result10 == F.t(40))
        #expect(F.starts(timeline, .video(0)) == [0, 40] && F.starts(timeline, .audio(0)) == [20, 50])
        // Shorten: the sound at 20–25 sits before the point; the trim may close only down to 25.
        let result11 = timeline.trim(a.id, edge: .tail, to: F.t(10), mode: .ripple)
        #expect(result11 == F.t(25))
        #expect(F.starts(timeline, .video(0)) == [0, 25] && F.starts(timeline, .audio(0)) == [20, 35])
        expectValid(timeline)
    }

    @Test func rippleTrimLengtheningSplitsAStraddlingSyncClip() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(F.clip("Music", 0, 100), on: .audio(1))], mode: .overwrite)
        timeline.trim(a.id, edge: .tail, to: F.t(40), mode: .ripple)
        #expect(F.starts(timeline, .audio(1)) == [0, 40] && F.ends(timeline, .audio(1)) == [30, 110])
        // Closing again is refused on that track: the music now covers 0–30 right up to the point.
        let result12 = timeline.trim(a.id, edge: .tail, to: F.t(20), mode: .ripple)
        #expect(result12 == F.t(30))
        expectValid(timeline)
    }

    @Test func rippleHeadKeepsTheStartAndMovesTheEnd() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30, source: 10)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(F.clip("B", 30, 30), on: .video(0))], mode: .overwrite)
        let result13 = timeline.trim(a.id, edge: .head, to: F.t(5), mode: .ripple)
        #expect(result13 == F.t(5))
        #expect(timeline.clip(a.id)?.start == .zero && timeline.clip(a.id)?.sourceStart == F.t(15))
        #expect(F.starts(timeline, .video(0)) == [0, 25])
        // Revealing earlier source: only 15 frames exist before.
        let result14 = timeline.trim(a.id, edge: .head, to: F.t(-40), mode: .ripple)
        #expect(result14 == F.t(-15))
        #expect(timeline.clip(a.id)?.sourceStart == .zero && F.starts(timeline, .video(0)) == [0, 40])
        expectValid(timeline)
    }

    @Test func rollMovesTheCutWithinBothClipsLimits() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30, limit: 35)
        let b = F.clip("B", 30, 30, source: 20)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0))], mode: .overwrite)
        let result15 = timeline.trim(a.id, edge: .tail, to: F.t(50), mode: .roll)
        #expect(result15 == F.t(35))
        #expect(F.ends(timeline, .video(0)) == [35, 60] && timeline.clip(b.id)?.sourceStart == F.t(25))
        let result16 = timeline.trim(b.id, edge: .head, to: F.t(-50), mode: .roll)
        #expect(result16 == F.t(10))
        #expect(timeline.clip(b.id)?.sourceStart == .zero)
        expectValid(timeline)
    }

    @Test func trimLimitsRespectSpeedAndReverse() {
        var timeline = F.timeline()
        var fast = F.clip("Fast", 0, 30, source: 0, limit: 120)   // 2× speed: 60 source frames used, 60 left = 30 timeline frames
        fast.speed = 2
        var back = F.clip("Back", 100, 30, source: 60, limit: 120) // reversed from 60 down to 30: 30 frames left before, 60 after
        back.isReversed = true
        timeline.place([PlacedClip(fast, on: .video(0)), PlacedClip(back, on: .video(1))], mode: .overwrite)
        let result17 = timeline.trim(fast.id, edge: .tail, to: F.t(200), mode: .normal)
        #expect(result17 == F.t(60))
        let result18 = timeline.trim(back.id, edge: .tail, to: F.t(500), mode: .normal)
        #expect(result18 == F.t(160))
        let result19 = timeline.trim(back.id, edge: .head, to: F.t(0), mode: .normal)
        #expect(result19 == F.t(40))
        #expect(timeline.clip(back.id)?.sourceStart == F.t(120))
        expectValid(timeline)
    }

    @Test func slipAndSlideWithLinksAndLimits() {
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 30, 30, source: 10, limit: 50)
        timeline.place(pair + [PlacedClip(F.clip("L", 0, 30), on: .video(0)), PlacedClip(F.clip("R", 60, 30, source: 20), on: .video(0))],
                       mode: .overwrite)
        // Slip: 10 frames before, 10 after.
        let result20 = timeline.slip([pair[0].clip.id], by: F.t(25), linked: true)
        #expect(result20 == F.t(10))
        #expect(timeline.clip(pair[0].clip.id)?.sourceStart == F.t(20) && timeline.clip(pair[1].clip.id)?.sourceStart == F.t(20))
        // Slide right: L's tail grows (it has media), R's head shrinks to its one-frame minimum.
        let right = timeline.slide([pair[0].clip.id], by: F.t(50), linked: true)
        #expect(right == F.t(29))
        #expect(F.ends(timeline, .video(0)) == [59, 89, 90] && F.starts(timeline, .audio(0)) == [59])
        // Slide left: R's head can reveal only the 49 frames of source before it.
        let left = timeline.slide([pair[0].clip.id], by: F.t(-100), linked: true)
        #expect(left == F.t(-49))
        #expect(timeline[.video(0)]!.clips[2].sourceStart == .zero)
        expectValid(timeline)
    }

    @Test func trimsStayOnTheFrameGrid() {
        var timeline = F.timeline()
        var slow = F.clip("Slow", 0, 30, limit: 40)
        slow.speed = 0.7
        timeline.place([PlacedClip(slow, on: .video(0))], mode: .overwrite)
        let reached = timeline.trim(slow.id, edge: .tail, to: F.t(1000), mode: .normal)
        #expect(F.rate.floor(reached) == reached)
        #expect(timeline.clip(slow.id)!.sourceRange.end <= F.t(40))
    }
}

@Suite struct MoveTests {
    @Test func moveBetweenTracksOverwriteAndInsert() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(F.clip("B", 10, 60), on: .video(1))], mode: .overwrite)
        let result22 = timeline.move([a.id], by: F.t(20), videoTrackDelta: 1, mode: .overwrite)
        #expect(result22)
        #expect(F.names(timeline, .video(1)) == ["B", "A", "B"] && F.starts(timeline, .video(1)) == [10, 20, 50])
        #expect(timeline[.video(0)]!.clips.isEmpty)
        expectValid(timeline)

        var inserting = F.timeline()
        let c = F.clip("C", 0, 30)
        inserting.place([PlacedClip(c, on: .video(0)), PlacedClip(F.clip("D", 10, 60), on: .video(1))], mode: .overwrite)
        let result23 = inserting.move([c.id], by: F.t(20), videoTrackDelta: 1, mode: .insert)
        #expect(result23)
        #expect(F.names(inserting, .video(1)) == ["D", "C", "D"] && F.starts(inserting, .video(1)) == [10, 20, 50])
        #expect(F.ends(inserting, .video(1)) == [20, 50, 100])
        expectValid(inserting)
        let result24 = inserting.move([c.id], by: .zero, videoTrackDelta: 5)
        #expect(result24 == false)
    }

    @Test func linkedMoveTakesTheSoundAndGroupMembers() {
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 0, 30)
        let other = F.clip("G", 0, 30)
        timeline.place(pair + [PlacedClip(other, on: .video(2))], mode: .overwrite)
        timeline.group([pair[0].clip.id, other.id])
        let result25 = timeline.move([pair[0].clip.id], by: F.t(10), linked: true)
        #expect(result25)
        #expect(F.starts(timeline, .audio(0)) == [10] && F.starts(timeline, .video(2)) == [10])
        expectValid(timeline)
    }

    @Test func rearrangeSwapsClipsAndClosesTheGap() {
        var timeline = F.timeline()
        let clips = ["A", "B", "C", "D"].enumerated().map { F.clip($1, $0 * 30, 30) }
        timeline.place(clips.map { PlacedClip($0, on: .video(0)) }, mode: .overwrite)
        // Drag B to the cut between C and D (frame 90 on the timeline as shown).
        let result26 = timeline.rearrange([clips[1].id], to: F.t(90))
        #expect(result26)
        #expect(F.names(timeline, .video(0)) == ["A", "C", "B", "D"])
        #expect(F.starts(timeline, .video(0)) == [0, 30, 60, 90])
        // And back to the front.
        let result27 = timeline.rearrange([clips[1].id], to: .zero)
        #expect(result27)
        #expect(F.names(timeline, .video(0)) == ["B", "A", "C", "D"])
        expectValid(timeline)
    }

    @Test func nudgeAndDuplicate() {
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 10, 30)
        timeline.place(pair, mode: .overwrite)
        let result28 = timeline.nudge([pair[0].clip.id], frames: -3, linked: true)
        #expect(result28)
        #expect(F.starts(timeline, .video(0)) == [7] && F.starts(timeline, .audio(0)) == [7])
        let copies = timeline.duplicate([pair[0].clip.id, pair[1].clip.id], to: F.t(100))
        #expect(copies.count == 2)
        let copied = copies.compactMap { timeline.clip($0) }
        #expect(copied.allSatisfy { $0.start == F.t(100) } && copied[0].linkID != nil && copied[0].linkID == copied[1].linkID)
        #expect(copied[0].linkID != pair[0].clip.linkID)
        expectValid(timeline)
    }
}
