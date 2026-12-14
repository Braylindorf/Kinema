import Foundation
import Testing
@testable import KinemaCore

/// Release-build measurements of the Core paths the brief names. Skipped unless KINEMA_CORE_BENCH=1:
///
///     KINEMA_CORE_BENCH=1 swift test -c release -Xswiftc -enable-testing -j 3 --filter CoreBenchmarks
///
/// Each edit runs on a fresh copy of the same 2,000-clip, 12-track timeline (so it pays the copy-on-write
/// cost of the tracks it touches, as an edit after an undo snapshot does in the app).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["KINEMA_CORE_BENCH"] == "1"))
struct CoreBenchmarks {
    static let assets = (0..<200).map { F.asset("Asset \($0)", frames: 9000) }

    /// 6 video + 6 audio tracks, ~167 clips each (2,004 clips), linked pairs on V1–V3/A1–A3, a dissolve at
    /// every fourth cut on V1–V3, effects with keyframes on the video clips.
    static func bigTimeline() -> Timeline {
        var timeline = Timeline(name: "Big", settings: TimelineSettings(frameRate: .fps30), videoTrackCount: 6, audioTrackCount: 6)
        var rng = SeededGenerator(seed: 2000)
        for pair in 0..<3 {
            var placed: [PlacedClip] = []
            var cursor = 0
            for index in 0..<167 {
                let length = Int.random(in: 30...120, using: &rng)
                let asset = assets[(index + pair * 50) % assets.count]
                let link = UUID()
                var video = F.media(asset, cursor, length, source: Int.random(in: 10...3000, using: &rng))
                video.linkID = link
                video.effects = [EffectInstance(typeID: "color.lumetri", params: ["exposure": AnimatedValue(.number(0), keyframes: [
                    Keyframe(time: video.sourceStart, value: .number(0)), Keyframe(time: video.sourceStart + F.t(20), value: .number(1))])])]
                var audio = video
                audio.id = UUID()
                audio.effects = []
                placed.append(PlacedClip(video, on: .video(pair)))
                placed.append(PlacedClip(audio, on: .audio(pair)))
                cursor += length + (index % 9 == 0 ? 15 : 0)
            }
            timeline.place(placed, mode: .overwrite)
            for (index, clip) in timeline[.video(pair)]!.clips.enumerated() where index % 4 == 1 {
                timeline.addTransition(typeID: BuiltIn.crossDissolve, at: clip.start, on: .video(pair), duration: F.t(12))
            }
        }
        for track in 3..<6 {
            for kind in [TrackKind.video, .audio] {
                var placed: [PlacedClip] = []
                var cursor = 0
                for index in 0..<(track == 5 ? 168 : 167) {
                    let length = Int.random(in: 30...120, using: &rng)
                    placed.append(PlacedClip(F.media(assets[(index * 7) % assets.count], cursor, length, source: 100), on: TrackAddress(kind, track)))
                    cursor += length
                }
                timeline.place(placed, mode: .overwrite)
            }
        }
        return timeline
    }

    struct Stats { var median: Double; var max: Double }

    /// Runs `body` on a fresh copy `runs` times; microseconds.
    func measure(_ base: Timeline, runs: Int = 60, _ body: (inout Timeline) -> Void) -> Stats {
        var samples: [Double] = []
        samples.reserveCapacity(runs)
        let clock = ContinuousClock()
        for _ in 0..<runs {
            var copy = base
            let elapsed = clock.measure { body(&copy) }
            samples.append(Double(elapsed.components.attoseconds) / 1e12 + Double(elapsed.components.seconds) * 1e6)
            withExtendedLifetime(copy) {}
        }
        samples.sort()
        return Stats(median: samples[samples.count / 2], max: samples.last!)
    }

    func report(_ name: String, _ stats: Stats) {
        print(String(format: "BENCH %-34@ median %8.1f µs   max %8.1f µs", name as NSString, stats.median, stats.max))
    }

    static func bytesInUse() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return stats.size_in_use
    }

    @Test func editingOperations() throws {
        let base = Self.bigTimeline()
        #expect(base.allClips.count >= 2000 && base.isValid)
        let middle = base[.video(0)]!.clips[83]
        let middleAudio = base[.audio(0)]!.clips[83]
        let other = base[.video(4)]!.clips[80]
        let at = middle.start + MediaTime(ticks: middle.duration.ticks / 2)
        let board = base.copy(base.linkedClipIDs(middle.id))!
        print("BENCH timeline: \(base.allClips.count) clips, \(base.videoTracks.count + base.audioTracks.count) tracks, "
              + "\(base.videoTracks.reduce(0) { $0 + $1.transitions.count }) transitions; Clip stride \(MemoryLayout<Clip>.stride) bytes")
        report("(cost) empty edit: anchors + reattach", measure(base) { $0.performEdit { _, _ in } })
        report("(cost) copy-on-write of one track", measure(base) { $0.mutateTrack(.video(4)) { $0.clips[0].name = "x" } })
        report("(cost) clipIndex()", measure(base) { timeline in _ = timeline.clipIndex() })
        report("(cost) transitionAnchors()", measure(base) { timeline in _ = timeline.transitionAnchors() })
        report("(cost) clearDanglingLinks()", measure(base) { $0.clearDanglingLinks() })
        report("place overwrite (1 clip)", measure(base) { $0.place([PlacedClip(F.clip("N", 2000, 40), on: .video(0))], mode: .overwrite) })
        report("place insert (linked pair)", measure(base) { $0.place(F.linkedPair("N", 2000, 40), mode: .insert) })
        report("ripple delete (linked)", measure(base) { $0.remove([middle.id], ripple: true, linked: true) })
        report("extract range (all tracks)", measure(base) { $0.removeRange(TimeRange(start: at, duration: F.t(30)), on: $0.trackAddresses, ripple: true) })
        report("razor all tracks", measure(base) { $0.split(at: at) })
        report("trim normal", measure(base) { $0.trim(middle.id, edge: .tail, to: middle.end - F.t(5), mode: .normal) })
        // Lengthening, so every sync-locked track shifts (and the full tracks split at the point).
        report("ripple trim linked", measure(base) { $0.trim(middle.id, edge: .tail, to: middle.end + F.t(5), mode: .ripple, linked: true) })
        report("roll linked", measure(base) { $0.trim(middle.id, edge: .tail, to: middle.end - F.t(5), mode: .roll, linked: true) })
        report("multi-edit ripple (3 points)", measure(base) {
            $0.trim([EditPoint(middle.id, .tail), EditPoint(middleAudio.id, .tail), EditPoint(other.id, .tail)], by: F.t(3), mode: .ripple)
        })
        report("slip linked", measure(base) { $0.slip([middle.id], by: F.t(4), linked: true) })
        report("slide linked", measure(base) { $0.slide([middle.id], by: F.t(4), linked: true) })
        report("move linked to other track", measure(base) { $0.move([middle.id], by: F.t(7), videoTrackDelta: 3, audioTrackDelta: 3, linked: true) })
        report("rearrange (swap insert)", measure(base) { $0.rearrange($0.linkedClipIDs(middle.id), to: F.t(300)) })
        report("add transition", measure(base) { $0.addTransition(typeID: BuiltIn.crossDissolve, at: other.start, on: .video(4), duration: F.t(10)) })
        report("speed 50% rippled (linked)", measure(base) { $0.setSpeed([middle.id], to: 0.5, ripple: true, linked: true) })
        report("paste insert (linked pair)", measure(base) { $0.paste(board, at: F.t(900), mode: .insert, videoTrack: 0, audioTrack: 0) })
        report("close gap", measure(base) { $0.closeGap(at: $0[.video(0)]!.clips[9].end + F.t(1), on: .video(0)) })
        report("join through edits (scan)", measure(base) { $0.joinThroughEdits() })
        report("validate (whole timeline)", measure(base) { timeline in _ = timeline.validate() })
        report("snap (2 edges)", measure(base, runs: 200) { timeline in
            _ = timeline.snap(edges: [middle.start, middle.end], delta: F.t(3), tolerance: F.t(4), excluding: [middle.id], playhead: at)
        })
    }

    @Test func historyCostAndMemoryPerUndoStep() {
        var project = Project()
        project.assets = Self.assets
        project.timelines = [Self.bigTimeline()]
        let id = project.timelines[0].id
        var history = History(project, limit: 1000)
        let clock = ContinuousClock()
        var rng = SeededGenerator(seed: 9)
        // Warm-up so allocator pools exist.
        for _ in 0..<5 { var p = history.current; p.name += "."; history.commit("w", p) }
        for (label, edit) in [("trim (touches 1 track)", 0), ("linked ripple trim (touches 12 tracks)", 1), ("rename (touches no track)", 2)] {
            var commitTime = Duration.zero
            let steps = 100
            let before = Self.bytesInUse()
            for _ in 0..<steps {
                var next = history.current
                next.updateTimeline(id) { timeline in
                    let clips = timeline[.video(Int.random(in: 0...2, using: &rng))]!.clips
                    let clip = clips[Int.random(in: 1..<(clips.count - 1), using: &rng)]
                    switch edit {
                    case 0: timeline.trim(clip.id, edge: .tail, to: clip.end - F.t(1), mode: .normal)
                    case 1: timeline.trim(clip.id, edge: .tail, to: clip.end + F.t(1), mode: .ripple, linked: true)
                    default: timeline.name += "x"
                    }
                }
                commitTime += clock.measure { history.commit("Edit", next) }
            }
            let perStep = Double(Self.bytesInUse() - before) / Double(steps)
            let commitMicros = (Double(commitTime.components.attoseconds) / 1e12 + Double(commitTime.components.seconds) * 1e6) / Double(steps)
            print(String(format: "BENCH history %-40@ commit %.2f µs, memory %.1f KB per undo step", label as NSString, commitMicros, perStep / 1024))
        }
        // The whole project, for scale: what a full copy would cost.
        let before = Self.bytesInUse()
        var deep = project
        deep.timelines[0] = try! JSONDecoder().decode(Timeline.self, from: JSONEncoder().encode(project.timelines[0]))
        print(String(format: "BENCH history full timeline (a deep copy, for scale): %.0f KB", Double(Self.bytesInUse() - before) / 1024))
        withExtendedLifetime(deep) {}
        #expect(history.undoStack.count > 300)
    }

    @Test func resolverPerFrame() {
        // A 10-layer frame: every layer a media clip with a keyframed transform and two effects (one
        // keyframed), a transition on two of the tracks, out of 2,000 clips.
        var project = Project()
        project.assets = Self.assets
        var timeline = Timeline(name: "Layers", settings: TimelineSettings(frameRate: .fps30), videoTrackCount: 10, audioTrackCount: 0)
        var rng = SeededGenerator(seed: 10)
        for track in 0..<10 {
            var placed: [PlacedClip] = []
            var cursor = 0
            for index in 0..<200 {
                let length = Int.random(in: 30...120, using: &rng)
                var clip = F.media(Self.assets[(index * 3 + track) % Self.assets.count], cursor, length, source: 500)
                clip.transform.position = AnimatedValue(.point(0.5, 0.5), keyframes: [Keyframe(time: F.t(500), value: .point(0.4, 0.5)),
                                                                                       Keyframe(time: F.t(560), value: .point(0.6, 0.5))])
                clip.transform.opacity = .number(0.9)
                clip.effects = [EffectInstance(typeID: "color.lumetri", params: ["exposure": .number(0.2), "contrast": .number(10),
                                                                                 "saturation": AnimatedValue(.number(100), keyframes: [
                                                                                    Keyframe(time: F.t(500), value: .number(80)),
                                                                                    Keyframe(time: F.t(600), value: .number(120))])]),
                                EffectInstance(typeID: "blur.gaussian", params: ["radius": .number(4)])]
                placed.append(PlacedClip(clip, on: .video(track)))
                cursor += length
            }
            timeline.place(placed, mode: .overwrite)
            if track < 2 {
                for clip in timeline[.video(track)]!.clips.dropFirst() {
                    timeline.addTransition(typeID: BuiltIn.crossDissolve, at: clip.start, on: .video(track), duration: F.t(20))
                }
            }
        }
        project.timelines = [timeline]
        let resolver = FrameResolver(project: project)
        let clock = ContinuousClock()
        let frames = 20_000
        var layers = 0
        let indexed = clock.measure {
            for frame in 0..<frames { layers += resolver.composition(timeline: timeline, time: F.t(frame % 6000)).items.count }
        }
        let oneOff = clock.measure {
            for frame in 0..<frames { layers += FrameComposition(timeline: timeline, project: project, time: F.t(frame % 6000)).items.count }
        }
        func micros(_ d: Duration) -> Double { (Double(d.components.attoseconds) / 1e12 + Double(d.components.seconds) * 1e6) / Double(frames) }
        print(String(format: "BENCH resolver, 10 layers of 2,000 clips: FrameResolver %.2f µs/frame, FrameComposition.init %.2f µs/frame (200 assets)",
                     micros(indexed), micros(oneOff)))
        #expect(layers > frames * 9)
    }

    @Test func projectJSON() throws {
        var project = Project()
        project.assets = Self.assets
        project.timelines = [Self.bigTimeline()]
        let clock = ContinuousClock()
        var data = Data()
        let encode = clock.measure { data = try! JSONEncoder().encode(project) }
        var decoded = Project()
        let decode = clock.measure { decoded = try! JSONDecoder().decode(Project.self, from: data) }
        #expect(decoded == project)
        func millis(_ d: Duration) -> Double { Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1e3 }
        print(String(format: "BENCH project JSON (2,004 clips, 200 assets): %.1f MB, encode %.1f ms, decode %.1f ms",
                     Double(data.count) / 1_048_576, millis(encode), millis(decode)))
    }
}
