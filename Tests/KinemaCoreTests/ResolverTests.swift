import Foundation
import Testing
@testable import KinemaCore

@Suite struct ResolverTests {
    func project(_ timelines: [Timeline], assets: [MediaAsset]) -> Project {
        var project = Project()
        project.timelines = timelines
        project.assets = assets
        return project
    }

    func layers(_ frame: FrameComposition) -> [CompositionLayer] {
        frame.items.compactMap { if case .layer(let layer) = $0 { layer } else { nil } }
    }

    func request(_ layer: CompositionLayer?) -> MediaTime? {
        if case .media(let request)? = layer?.source { request.time } else { nil }
    }

    @Test func speedReverseAndHoldsPickTheRightSourceFrame() {
        let asset = F.asset("M", frames: 300)
        var timeline = F.timeline()
        var fast = F.media(asset, 0, 30, source: 10)
        fast.speed = 2
        var back = F.media(asset, 0, 30, source: 60)
        back.isReversed = true
        var held = F.media(asset, 0, 30, source: 0)
        held.frameHold = F.t(42)
        timeline.place([PlacedClip(fast, on: .video(0)), PlacedClip(back, on: .video(1)), PlacedClip(held, on: .video(2))], mode: .overwrite)
        let p = project([timeline], assets: [asset])
        let frame = FrameComposition(timeline: timeline, project: p, time: F.t(5))
        let found = layers(frame)
        #expect(request(found[0]) == F.t(20))      // 10 + 5 × 2
        #expect(request(found[1]) == F.t(54))      // reversed from 60: frame 59 first, frame 54 five frames in
        #expect(request(found[2]) == F.t(42))
        // The reversed clip's first frame is source frame 59, never 60.
        #expect(request(layers(FrameComposition(timeline: timeline, project: p, time: .zero))[1]) == F.t(59))
        // Half-speed source times land on frame starts, so two timeline frames share one request.
        var slow = F.timeline()
        var half = F.media(asset, 0, 30)
        half.speed = 0.5
        slow.place([PlacedClip(half, on: .video(0))], mode: .overwrite)
        let a = request(layers(FrameComposition(timeline: slow, project: p, time: F.t(2))).first)
        let b = request(layers(FrameComposition(timeline: slow, project: p, time: F.t(3))).first)
        #expect(a == F.t(1) && b == F.t(1))
    }

    @Test func transitionSidesHoldAtTheSourceLimitsAndFreeEdges() {
        let asset = F.asset("M", frames: 60)
        var timeline = F.timeline()
        let a = F.media(asset, 0, 60, source: 0)
        let b = F.media(asset, 60, 30, source: 0)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0))], mode: .overwrite)
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(10))
        let p = project([timeline], assets: [asset])
        let before = FrameComposition(timeline: timeline, project: p, time: F.t(56))
        guard case .transition(let t) = before.items.first else { Issue.record("expected a transition"); return }
        #expect(request(t.from) == F.t(56))
        #expect(request(t.to) == .zero)            // B has no head handle: its first frame holds
        let after = FrameComposition(timeline: timeline, project: p, time: F.t(63))
        guard case .transition(let u) = after.items.first else { Issue.record("expected a transition"); return }
        #expect(request(u.from) == F.t(59))        // A's last frame holds
        #expect(abs(u.progress - 0.8) < 1e-9)

        // A fade-in at a free head has no outgoing side; a disabled side is transparent.
        var fade = F.timeline()
        var lone = F.media(asset, 10, 30)
        fade.place([PlacedClip(lone, on: .video(0))], mode: .overwrite)
        fade.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(10), on: .video(0), duration: F.t(10))
        let fadeFrame = FrameComposition(timeline: fade, project: p, time: F.t(12))
        guard case .transition(let f) = fadeFrame.items.first else { Issue.record("expected a fade"); return }
        #expect(f.from == nil && f.to?.clipID == lone.id && abs(f.progress - 0.2) < 1e-9)
        lone.isEnabled = false
        fade.updateClip(lone.id) { $0.isEnabled = false }
        #expect(FrameComposition(timeline: fade, project: p, time: F.t(12)).items.isEmpty)
    }

    @Test func hiddenTracksDisabledClipsAndMissingMediaAreLeftOut() {
        let asset = F.asset("M")
        var silent = F.asset("Sound only")
        silent.info.video = nil
        var timeline = F.timeline(video: 4)
        var disabled = F.clip("Off", 0, 30)
        disabled.isEnabled = false
        let ghost = Clip(name: "Ghost", content: .media(assetID: UUID()), start: .zero, duration: F.t(30))
        timeline.place([PlacedClip(F.media(asset, 0, 30), on: .video(0)), PlacedClip(disabled, on: .video(1)),
                        PlacedClip(ghost, on: .video(2)), PlacedClip(F.media(silent, 0, 30), on: .video(3))], mode: .overwrite)
        let p = project([timeline], assets: [asset, silent])
        #expect(layers(FrameComposition(timeline: timeline, project: p, time: F.t(5))).count == 1)
        timeline.mutateTrack(.video(0)) { $0.isEnabled = false }
        #expect(FrameComposition(timeline: timeline, project: p, time: F.t(5)).items.isEmpty)
        let offline = p.offlineClips()
        #expect(offline.count == 1 && offline[0].clipID == ghost.id)
        let missingFiles = p.offlineClips { $0.id != asset.id }
        #expect(missingFiles.contains { $0.reason == .fileMissing(asset.id) })
        #expect(p.missingAssets { _ in false }.count == 2)
    }

    @Test func effectsAndKeyframesResolveAtSourceTime() {
        var timeline = F.timeline()
        var clip = F.clip("A", 100, 60, source: 20)
        clip.effects = [EffectInstance(typeID: "blur", params: ["radius": AnimatedValue(.number(0), keyframes: [
            Keyframe(time: F.t(20), value: .number(0)), Keyframe(time: F.t(40), value: .number(10))])]),
            EffectInstance(typeID: "off", isEnabled: false)]
        clip.transform.position = AnimatedValue(.point(0.5, 0.5), keyframes: [Keyframe(time: F.t(30), value: .point(0.2, 0.7))])
        clip.blendMode = .screen
        timeline.place([PlacedClip(clip, on: .video(0))], mode: .overwrite)
        let p = project([timeline], assets: [])
        let layer = layers(FrameComposition(timeline: timeline, project: p, time: F.t(110))).first!
        #expect(layer.effects.count == 1 && layer.effects[0].params["radius"] == .number(5))
        #expect(layer.geometry.positionX == 0.2 && layer.geometry.positionY == 0.7 && layer.blendMode == .screen)
        // Slipping moves which source is under the playhead, and the keyframes stay with the picture.
        timeline.slip(clip.id, by: F.t(10))
        let slipped = layers(FrameComposition(timeline: timeline, project: p, time: F.t(110))).first!
        #expect(slipped.effects[0].params["radius"] == .number(10))
    }

    @Test func adjustmentLayersAndNestingWithCycles() {
        var inner = F.timeline()
        inner.name = "Inner"
        var outer = F.timeline()
        outer.name = "Outer"
        inner.place([PlacedClip(F.clip("Solid", 0, 60), on: .video(0)),
                     PlacedClip(Clip(name: "Back", content: .nested(timelineID: outer.id), start: .zero, duration: F.t(60)), on: .video(1))],
                    mode: .overwrite)
        var adjustment = Clip(name: "Adj", content: .adjustment, start: .zero, duration: F.t(60))
        adjustment.effects = [EffectInstance(typeID: "color")]
        var nest = Clip(name: "Nest", content: .nested(timelineID: inner.id), start: .zero, duration: F.t(60), sourceStart: F.t(10))
        nest.isReversed = false
        outer.place([PlacedClip(nest, on: .video(0)), PlacedClip(adjustment, on: .video(1))], mode: .overwrite)
        let p = project([outer, inner], assets: [])
        let frame = FrameComposition(timeline: outer, project: p, time: F.t(5))
        let found = layers(frame)
        #expect(found.count == 2)
        guard case .nested(let innerFrame) = found[0].source else { Issue.record("expected a nest"); return }
        // The inner timeline's own clip shows; its clip that nests the outer timeline is a cycle and is left out.
        #expect(innerFrame.time == F.t(15) && innerFrame.items.count == 1)
        #expect(found[1].source == .adjustment && found[1].effects.map(\.typeID) == ["color"])
        #expect(p.offlineClips().contains { $0.reason == .nestingCycle(outer.id) })
        // No nesting allowed: the nested clip is left out.
        #expect(layers(FrameComposition(timeline: outer, project: p, time: F.t(5), maxNesting: 0)).count == 1)
    }

    @Test func frameResolverMatchesTheOneOffResolver() {
        let assets = (0..<20).map { F.asset("A\($0)") }
        var timeline = F.timeline(video: 6)
        for track in 0..<6 {
            var cursor = 0
            for index in 0..<40 {
                let length = 10 + (index * 7 + track * 3) % 25
                timeline.place([PlacedClip(F.media(assets[(index + track) % assets.count], cursor, length, source: index % 50), on: .video(track))],
                               mode: .overwrite)
                cursor += length + (index % 3 == 0 ? 5 : 0)
            }
            for clip in timeline[.video(track)]!.clips.dropFirst().prefix(10) {
                timeline.addTransition(typeID: BuiltIn.crossDissolve, at: clip.start, on: .video(track), duration: F.t(6))
            }
        }
        let p = project([timeline], assets: assets)
        let resolver = FrameResolver(project: p)
        for frame in stride(from: 0, to: 1200, by: 7) {
            let time = F.t(frame)
            #expect(resolver.composition(timeline: timeline, time: time) == FrameComposition(timeline: timeline, project: p, time: time))
        }
        #expect(resolver.composition(timelineID: timeline.id, time: .zero) != nil)
        expectValid(timeline)
    }

    @Test func stillImagesUseTimeZero() {
        var still = F.asset("Photo")
        still.kind = .image
        var timeline = F.timeline()
        timeline.place([PlacedClip(Clip(asset: still, start: .zero), on: .video(0))], mode: .overwrite)
        let layer = layers(FrameComposition(timeline: timeline, project: project([timeline], assets: [still]), time: F.t(40))).first
        #expect(request(layer) == .zero)
    }
}
