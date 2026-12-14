import Foundation
import Testing
@testable import KinemaCore

@Suite struct ClipOperationTests {
    @Test func speedChangeWithAndWithoutRipple() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 60)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(F.clip("B", 60, 30), on: .video(0)),
                        PlacedClip(F.clip("S", 70, 10), on: .audio(0))], mode: .overwrite)
        var rippled = timeline
        rippled.setSpeed([a.id], to: 0.5, ripple: true)
        #expect(F.ends(rippled, .video(0)) == [120, 150] && F.starts(rippled, .audio(0)) == [130])
        #expect(rippled.clip(a.id)?.sourceRange == TimeRange(start: .zero, duration: F.t(60)))
        expectValid(rippled)
        // Without ripple a slower clip stops at the next one; a faster one leaves a gap.
        var plain = timeline
        plain.setSpeed([a.id], to: 0.5, ripple: false)
        #expect(F.ends(plain, .video(0)) == [60, 90])
        // It now plays 30 frames of source (the slow clip was cut off at B); at 2× that is 15 frames.
        plain.setSpeed([a.id], to: 2, ripple: false)
        #expect(F.ends(plain, .video(0)) == [15, 90])
        expectValid(plain)
        // Faster with ripple closes up, as far as the sound on A1 allows (it starts at 70).
        var faster = timeline
        faster.setSpeed([a.id], to: 3, ripple: true)
        #expect(F.ends(faster, .video(0)) == [20, 50] && F.starts(faster, .audio(0)) == [30])
        expectValid(faster)
    }

    @Test func durationAndReverseKeepTheSourceSpan() {
        var timeline = F.timeline()
        var a = F.clip("A", 0, 60, source: 30)
        a.transform.opacity = AnimatedValue(.number(1), keyframes: [Keyframe(time: F.t(40), value: .number(0))])
        timeline.place([PlacedClip(a, on: .video(0))], mode: .overwrite)
        timeline.setDuration(a.id, to: F.t(30), ripple: true)
        #expect(timeline.clip(a.id)?.speed == 2 && timeline.clip(a.id)?.duration == F.t(30))
        timeline.setReversed([a.id], true)
        let reversed = timeline.clip(a.id)!
        #expect(reversed.isReversed && reversed.sourceStart == F.t(90) && reversed.sourceRange == TimeRange(start: F.t(30), duration: F.t(60)))
        // The keyframe at source 40 stays on that picture: 50 source frames from the reversed start at 2× is 25 timeline frames.
        #expect(reversed.timelineTime(ofSourceTime: F.t(40)) == F.t(25))
        timeline.setReversed([a.id], false)
        #expect(timeline.clip(a.id)?.sourceStart == F.t(30))
        expectValid(timeline)
    }

    @Test func frameHolds() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 60, source: 10)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(F.clip("B", 60, 30), on: .video(0))], mode: .overwrite)
        let held = timeline.addFrameHold(a.id, at: F.t(20))!
        #expect(held != a.id && timeline.clip(held)?.frameHold == F.t(30) && timeline.clip(held)?.start == F.t(20))
        #expect(timeline.clip(held)?.sourceTime(at: F.t(55)) == F.t(30))
        // A held clip trims like a still.
        let reached = timeline.trim(held, edge: .tail, to: F.t(80), mode: .ripple)
        #expect(reached == F.t(80) && F.starts(timeline, .video(0)) == [0, 20, 80])
        expectValid(timeline)

        var segment = F.timeline()
        let c = F.clip("C", 0, 60)
        segment.place([PlacedClip(c, on: .video(0)), PlacedClip(F.clip("Music", 0, 90), on: .audio(0))], mode: .overwrite)
        let id = segment.insertFrameHoldSegment(c.id, at: F.t(30), duration: F.t(15))!
        #expect(F.starts(segment, .video(0)) == [0, 30, 45] && segment.clip(id)?.frameHold == F.t(30))
        #expect(F.starts(segment, .audio(0)) == [0, 45])
        segment.setFrameHold([c.id], at: .outPoint)
        #expect(segment.clip(c.id)?.frameHold == F.t(29))
        segment.clearFrameHold([c.id])
        #expect(segment.clip(c.id)?.frameHold == nil)
        expectValid(segment)
    }

    @Test func replaceKeepsEffectsAndShortensToTheMedia() {
        var timeline = F.timeline()
        let original = F.asset("Old", frames: 300)
        var clip = F.media(original, 0, 100, source: 50)
        clip.effects = [EffectInstance(typeID: "blur.gaussian")]
        timeline.place([PlacedClip(clip, on: .video(0))], mode: .overwrite)
        var replacement = F.asset("New", frames: 60)
        replacement.markIn = F.t(10)
        let result1 = timeline.replaceClip(clip.id, with: replacement)
        #expect(result1)
        let replaced = timeline.clip(clip.id)!
        #expect(replaced.assetID == replacement.id && replaced.effects == clip.effects && replaced.sourceStart == F.t(10))
        #expect(replaced.duration == F.t(50))
        var silent = F.asset("Silent")
        silent.info.video = nil
        let result2 = timeline.replaceClip(clip.id, with: silent)
        #expect(result2 == false)
        expectValid(timeline)
    }

    @Test func groupsLinksAndEnable() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30), b = F.clip("B", 40, 30)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(1))], mode: .overwrite)
        let result3 = timeline.group([a.id])
        #expect(result3 == nil)
        let group = timeline.group([a.id, b.id])
        #expect(group != nil && timeline.selectionExpanded([a.id]) == [a.id, b.id])
        timeline.ungroup([b.id])
        #expect(timeline.clip(a.id)?.groupID == nil && timeline.selectionExpanded([a.id]) == [a.id])
        timeline.setEnabled([a.id], false)
        #expect(timeline.clip(a.id)?.isEnabled == false)
        timeline.link([a.id, b.id])
        #expect(timeline.linkedClipIDs(a.id) == [a.id, b.id])
        timeline.unlink([a.id])
        #expect(timeline.clip(b.id)?.linkID == nil)
        expectValid(timeline)
    }

    @Test func pasteAndRemoveAttributesKeepKeyframesRelativeToTheClip() {
        var timeline = F.timeline()
        var source = F.clip("S", 0, 60, source: 100)
        source.transform.opacity = AnimatedValue(.number(1), keyframes: [Keyframe(time: F.t(100), value: .number(0)),
                                                                        Keyframe(time: F.t(110), value: .number(1))])
        source.effects = [EffectInstance(typeID: "color.lumetri", params: ["exposure": .number(1)])]
        source.volume = .number(-6)
        let target = F.clip("T", 100, 60, source: 20)
        timeline.place([PlacedClip(source, on: .video(0)), PlacedClip(target, on: .video(1))], mode: .overwrite)
        timeline.pasteAttributes(from: source, to: [target.id], [.opacity, .effects, .volume])
        let pasted = timeline.clip(target.id)!
        #expect(pasted.transform.opacity.keyframes.map(\.time) == [F.t(20), F.t(30)])
        #expect(pasted.effects.count == 1 && pasted.effects[0].id != source.effects[0].id && pasted.volume == .number(-6))
        timeline.removeAttributes([.opacity, .effects], from: [target.id])
        #expect(timeline.clip(target.id)?.transform.opacity == .number(1) && timeline.clip(target.id)?.effects.isEmpty == true)
        #expect(timeline.clip(target.id)?.volume == .number(-6))
    }

    @Test func addEditAndJoinThroughEdits() {
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 0, 90)
        timeline.place(pair + [PlacedClip(F.clip("Up", 0, 90), on: .video(1))], mode: .overwrite)
        timeline.mutateTrack(.video(1)) { $0.isTargeted = false }
        let result4 = timeline.addEdit(at: F.t(30))
        #expect(result4.count == 2)
        #expect(timeline[.video(1)]!.clips.count == 1)
        let result5 = timeline.addEditToAllTracks(at: F.t(60))
        #expect(result5.count == 3)
        #expect(timeline.throughEdits().count == 5)
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(30), on: .video(0), duration: F.t(10))
        let joined = timeline.joinThroughEdits()
        #expect(joined == 5)
        #expect(timeline[.video(0)]!.clips.count == 1 && timeline[.video(0)]!.clips[0].duration == F.t(90))
        #expect(timeline[.video(0)]!.transitions.isEmpty)
        #expect(timeline.clip(pair[0].clip.id)?.linkID == timeline.clip(pair[1].clip.id)?.linkID)
        expectValid(timeline)
        // A slipped piece is not a through edit.
        let right = timeline.split(at: F.t(45), clipIDs: [pair[0].clip.id])
        timeline.slip(right[0], by: F.t(3))
        #expect(timeline.throughEdits(on: [.video(0)]).isEmpty)
    }
}

@Suite struct ArrangementTests {
    @Test func gapsAndCloseGap() {
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.clip("A", 10, 20), on: .video(0)), PlacedClip(F.clip("B", 50, 20), on: .video(0)),
                        PlacedClip(F.clip("S", 40, 20), on: .audio(0))], mode: .overwrite)
        #expect(timeline.gap(at: F.t(5), on: .video(0)) == TimeRange(start: .zero, end: F.t(10)))
        #expect(timeline.gap(at: F.t(35), on: .video(0)) == TimeRange(start: F.t(30), end: F.t(50)))
        #expect(timeline.gap(at: F.t(20), on: .video(0)) == nil && timeline.gap(at: F.t(90), on: .video(0)) == nil)
        // The sound occupies 40–60, so only 30–40 of the picture gap closes.
        let closed = timeline.closeGap(at: F.t(35), on: .video(0))
        #expect(closed == F.t(10) && F.starts(timeline, .video(0)) == [10, 40] && F.starts(timeline, .audio(0)) == [30])
        let all = timeline.closeAllGaps()
        #expect(all == F.t(10) && F.starts(timeline, .video(0)) == [0, 30])
        expectValid(timeline)
    }

    @Test func trackSelectForwardAndBackward() {
        var timeline = F.timeline()
        let a = F.clip("A", 0, 30), b = F.clip("B", 30, 30), c = F.clip("C", 25, 10)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0)), PlacedClip(c, on: .audio(0))], mode: .overwrite)
        #expect(timeline.clipIDs(from: F.t(20)) == [a.id, b.id, c.id])
        #expect(timeline.clipIDs(from: F.t(30)) == [b.id, c.id])
        #expect(timeline.clipIDs(from: F.t(30), on: [.video(0)]) == [b.id])
        #expect(timeline.clipIDs(through: F.t(26)) == [a.id, c.id])
    }

    @Test func copyAndPasteKeepRelativeTimesTracksAndTransitions() {
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 10, 30)
        let b = F.clip("B", 40, 30, source: 100)
        timeline.place(pair + [PlacedClip(b, on: .video(0)), PlacedClip(F.clip("Top", 20, 10), on: .video(2))], mode: .overwrite)
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(40), on: .video(0), duration: F.t(10))
        let board = timeline.copy([pair[0].clip.id, pair[1].clip.id, b.id])!
        #expect(board.duration == F.t(60) && board.transitions.count == 1)
        timeline.mutateTrack(.video(0)) { $0.isTargeted = false }
        let pasted = timeline.paste(board, at: F.t(200))
        #expect(pasted.count == 3)
        // The lowest targeted video track is V2; A1 is the lowest targeted audio track.
        #expect(F.starts(timeline, .video(1)) == [200, 230] && F.starts(timeline, .audio(0)) == [10, 200])
        #expect(timeline[.video(1)]!.transitions.count == 1 && timeline[.video(1)]!.transitions[0].cut == F.t(230))
        let newPair = pasted.compactMap { timeline.clip($0) }.filter { $0.linkID != nil }
        #expect(newPair.count == 2 && newPair[0].linkID != pair[0].clip.linkID)
        // Paste insert ripples.
        let inserted = timeline.paste(board, at: .zero, mode: .insert, videoTrack: 0, audioTrack: 0)
        #expect(inserted.count == 3 && F.starts(timeline, .video(2)) == [80])
        expectValid(timeline)
        // Pasting onto tracks that don't exist adds them.
        let high = timeline.paste(board, at: F.t(500), videoTrack: 4, audioTrack: 0)
        #expect(high.count == 3 && timeline.videoTracks.count == 5)
    }

    @Test func nestReplacesClipsWithOneNestedClip() {
        var project = Project()
        var timeline = F.timeline()
        let pair = F.linkedPair("A", 30, 30)
        let b = F.clip("B", 60, 30, source: 100)
        let top = F.clip("Top", 40, 10)
        timeline.place(pair + [PlacedClip(b, on: .video(0)), PlacedClip(top, on: .video(2))], mode: .overwrite)
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(10))
        project.timelines = [timeline]
        let nestedID = project.nest([pair[0].clip.id, pair[1].clip.id, b.id, top.id], in: timeline.id, name: "Nest")!
        let outer = project.timeline(timeline.id)!
        let nested = project.timeline(nestedID)!
        #expect(nested.videoTracks.count == 3 && nested.audioTracks.count == 1)
        #expect(F.starts(nested, .video(0)) == [0, 30] && F.starts(nested, .video(2)) == [10] && nested[.video(0)]!.transitions.count == 1)
        #expect(outer.allClips.count == 2 && outer[.video(0)]!.clips[0].content == .nested(timelineID: nestedID))
        #expect(outer[.video(0)]!.clips[0].range == TimeRange(start: F.t(30), duration: F.t(60)))
        #expect(outer[.video(0)]!.clips[0].linkID != nil && outer[.video(0)]!.clips[0].linkID == outer[.audio(0)]!.clips[0].linkID)
        expectValid(outer)
        expectValid(nested)
        #expect(project.validate().isEmpty)
        // The nest resolves to the same picture.
        let frame = FrameComposition(timeline: outer, project: project, time: F.t(45))
        guard case .layer(let layer) = frame.items.first, case .nested(let inner) = layer.source else { Issue.record("no nest"); return }
        #expect(inner.items.count == 2)
    }

    @Test func tracksInsertMoveRenameRemove() {
        var timeline = F.timeline(video: 2, audio: 1)
        timeline.place([PlacedClip(F.clip("A", 0, 30), on: .video(0))], mode: .overwrite)
        let inserted = timeline.insertTrack(.video, at: 0)
        #expect(inserted == .video(0) && timeline.videoTracks.map(\.name) == ["V1", "V2", "V3"])
        #expect(F.names(timeline, .video(1)) == ["A"])
        timeline.renameTrack(.video(1), to: "Interviews")
        let result6 = timeline.moveTrack(.video(1), to: 2)
        #expect(result6)
        #expect(timeline.videoTracks.map(\.name) == ["V1", "V2", "Interviews"] && F.names(timeline, .video(2)) == ["A"])
        timeline.renameTrack(.video(2), to: "  ")
        #expect(timeline.videoTracks[2].name == "V3")
        timeline.removeTrack(.audio(0))
        #expect(timeline.audioTracks.count == 1)
        timeline.mutateTrack(.video(0)) { $0.isLocked = true }
        timeline.removeTrack(.video(0))
        #expect(timeline.videoTracks.count == 3)
    }

    @Test func markers() {
        var timeline = F.timeline()
        let b = timeline.addMarker(Marker(time: F.t(20), name: "B"))
        let a = timeline.addMarker(Marker(time: F.t(10), name: "A"))
        timeline.addMarker(Marker(time: F.t(-5), duration: F.t(-1)))
        #expect(timeline.markers.map(\.name) == ["", "A", "B"] && timeline.markers[0].time == .zero)
        timeline.moveMarker(a, to: F.t(30))
        #expect(timeline.markers.map(\.name) == ["", "B", "A"])
        #expect(timeline.nextMarker(after: F.t(20))?.id == a && timeline.previousMarker(before: F.t(20))?.time == .zero)
        timeline.updateMarker(b) { $0.duration = F.t(15); $0.comment = "note" }
        #expect(timeline.markers(in: TimeRange(start: F.t(25), duration: F.t(2))).map(\.id) == [b])
        timeline.removeMarker(b)
        #expect(timeline.markers.count == 2)
        expectValid(timeline)
    }
}

@Suite struct PointEditTests {
    func setup() -> (Timeline, MediaAsset) {
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.clip("Base", 0, 300), on: .video(0)), PlacedClip(F.clip("BaseA", 0, 300), on: .audio(0))], mode: .overwrite)
        return (timeline, F.asset("Src", frames: 600))
    }

    @Test func threePointOverwriteAtTimelineIn() throws {
        var (timeline, asset) = setup()
        timeline.inPoint = F.t(100)
        let ids = try timeline.perform(PointEdit(asset: asset, sourceIn: F.t(50), sourceOut: F.t(80)), mode: .overwrite)
        #expect(ids.count == 2)
        let clip = timeline.clip(ids[0])!
        #expect(clip.start == F.t(100) && clip.duration == F.t(30) && clip.sourceStart == F.t(50))
        #expect(timeline.clip(ids[0])?.linkID == timeline.clip(ids[1])?.linkID)
        #expect(F.ends(timeline, .video(0)) == [100, 130, 300])
        expectValid(timeline)
    }

    @Test func backtimedToTimelineOut() throws {
        var (timeline, asset) = setup()
        timeline.outPoint = F.t(100)
        let placed = try timeline.clips(for: PointEdit(asset: asset, sourceIn: F.t(50), sourceOut: F.t(80)))
        #expect(placed[0].clip.start == F.t(70) && placed[0].clip.end == F.t(100))
        // Timeline In/Out with only a source Out: backtime the source.
        timeline.inPoint = F.t(40)
        let back = try timeline.clips(for: PointEdit(asset: asset, sourceOut: F.t(200)))
        #expect(back[0].clip.sourceStart == F.t(140) && back[0].clip.duration == F.t(60))
    }

    @Test func fourPointFitToFillAndRules() throws {
        var (timeline, asset) = setup()
        timeline.inPoint = F.t(100)
        timeline.outPoint = F.t(130)
        let fit = try timeline.clips(for: PointEdit(asset: asset, sourceIn: F.t(0), sourceOut: F.t(60)))
        #expect(fit[0].clip.speed == 2 && fit[0].clip.duration == F.t(30))
        let ignoreOut = try timeline.clips(for: PointEdit(asset: asset, sourceIn: F.t(0), sourceOut: F.t(60), fourPointRule: .ignoreSourceOut))
        #expect(ignoreOut[0].clip.speed == 1 && ignoreOut[0].clip.duration == F.t(30))
        let ignoreTimelineOut = try timeline.clips(for: PointEdit(asset: asset, sourceIn: F.t(0), sourceOut: F.t(60), fourPointRule: .ignoreTimelineOut))
        #expect(ignoreTimelineOut[0].clip.end == F.t(160))
    }

    @Test func insertWithPatchingAndErrors() throws {
        var (timeline, asset) = setup()
        let ids = try timeline.perform(PointEdit(asset: asset, sourceIn: F.t(0), sourceOut: F.t(30), playhead: F.t(50),
                                                 patching: SourcePatching(videoTrack: 1, audioTrack: nil)), mode: .insert)
        #expect(ids.count == 1 && timeline.locate(ids[0])?.address == .video(1))
        // Sync-locked V1 and A1 were split and pushed.
        #expect(F.starts(timeline, .video(0)) == [0, 80] && F.starts(timeline, .audio(0)) == [0, 80])
        expectValid(timeline)
        #expect(throws: KinemaError.self) { try timeline.clips(for: PointEdit(asset: asset, sourceIn: F.t(590), sourceOut: F.t(700))) }
        timeline.outPoint = F.t(10)
        timeline.inPoint = nil
        #expect(throws: KinemaError.self) { try timeline.clips(for: PointEdit(asset: asset, sourceIn: F.t(0), sourceOut: F.t(30))) }
        #expect(throws: KinemaError.self) {
            try timeline.clips(for: PointEdit(asset: asset, playhead: .zero, patching: SourcePatching(videoTrack: nil, audioTrack: nil)))
        }
    }
}

@Suite struct SnappingTests {
    @Test func snapsToNearestTargetWithinTolerance() {
        var timeline = F.timeline()
        var keyed = F.clip("K", 200, 60, source: 0)
        keyed.transform.opacity = AnimatedValue(.number(1), keyframes: [Keyframe(time: F.t(15), value: .number(0))])
        let dragged = F.clip("D", 0, 10)
        timeline.place([PlacedClip(F.clip("A", 0, 50), on: .video(0)), PlacedClip(keyed, on: .video(1)),
                        PlacedClip(dragged, on: .video(2))], mode: .overwrite)
        timeline.addMarker(Marker(time: F.t(100), duration: F.t(20)))
        timeline.inPoint = F.t(150)
        // Dragging D (0–10) by 38 frames: its start lands at 38, its end at 48 — 2 frames from A's end.
        let toClip = timeline.snap(edges: [F.t(0), F.t(10)], delta: F.t(38), tolerance: F.t(3), excluding: [dragged.id])
        #expect(toClip?.delta == F.t(40) && toClip?.line == F.t(50) && toClip?.edge == F.t(10))
        #expect(timeline.snap(edges: [F.t(0)], delta: F.t(118), tolerance: F.t(3))?.line == F.t(120))
        #expect(timeline.snap(edges: [F.t(0)], delta: F.t(151), tolerance: F.t(3))?.line == F.t(150))
        #expect(timeline.snap(edges: [F.t(0)], delta: F.t(301), tolerance: F.t(3), playhead: F.t(300))?.delta == F.t(300))
        #expect(timeline.snap(edges: [F.t(0)], delta: F.t(214), tolerance: F.t(3), keyframeClips: [keyed.id])?.line == F.t(215))
        #expect(timeline.snap(edges: [F.t(0)], delta: F.t(214), tolerance: F.t(3), targets: [.clipEdges]) == nil)
        #expect(timeline.snap(edges: [F.t(0)], delta: F.t(80), tolerance: F.t(3)) == nil)
    }

    @Test func snapPointsIncludeMarkerEnds() {
        var timeline = F.timeline()
        timeline.addMarker(Marker(time: F.t(10), duration: F.t(5)))
        #expect(timeline.snapPoints() == [.zero, F.t(10), F.t(15)])
    }
}
