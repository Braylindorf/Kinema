import Foundation
import Testing
@testable import KinemaCore

@Suite struct EasingAndKeyframeTests {
    @Test func cubicBezierSolvesExactly() {
        // Parametric check: for any t, the solver given x(t) must return y(t).
        let curves: [(Double, Double, Double, Double)] = [(0.25, 0.1, 0.25, 1), (0.42, 0, 1, 1), (0, 0, 0.58, 1), (0.42, 0, 0.58, 1),
                                                          (0.68, -0.55, 0.265, 1.55), (1, 0, 0, 1), (0.05, 0.9, 0.95, 0.1)]
        for (x1, y1, x2, y2) in curves {
            for step in 1..<200 {
                let t = Double(step) / 200
                let u = 1 - t
                let x = 3 * u * u * t * x1 + 3 * u * t * t * x2 + t * t * t
                let y = 3 * u * u * t * y1 + 3 * u * t * t * y2 + t * t * t
                // (1, 0, 0, 1) is flat at its middle (x′ = 0), where a double can't pin t closer than ~1e-6:
                // the best any solver can do there is a few 1e-9 in y.
                let tolerance = x1 == 1 && x2 == 0 ? 1e-8 : 1e-9
                #expect(abs(Interpolation.cubicBezier(x1, y1, x2, y2, x) - y) < tolerance, "(\(x1),\(y1),\(x2),\(y2)) at \(x): \(Interpolation.cubicBezier(x1, y1, x2, y2, x)) vs \(y)")
            }
        }
        // CSS "ease" at its midpoint (the W3C/WebKit reference value) and the symmetric ease-in-out.
        #expect(abs(Interpolation.cubicBezier(0.25, 0.1, 0.25, 1, 0.5) - 0.8024033877399112) < 1e-9)
        #expect(abs(Interpolation.easeInOut.progress(0.5)! - 0.5) < 1e-12)
        for x in stride(from: 0.0, through: 1.0, by: 0.05) {
            #expect(abs(Interpolation.easeInOut.progress(x)! + Interpolation.easeInOut.progress(1 - x)! - 1) < 1e-9)
        }
        #expect(Interpolation.easeIn.progress(0) == 0 && Interpolation.easeIn.progress(1) == 1)
        #expect(Interpolation.hold.progress(0.5) == nil)
    }

    @Test func keyframeEditingHelpers() {
        var value = AnimatedValue(.number(3))
        value.setAnimated(true, at: F.t(10))
        #expect(value.keyframes.count == 1 && value.keyframes[0].value == .number(3))
        value.setKeyframe(Keyframe(time: F.t(20), value: .number(5)))
        value.setKeyframe(Keyframe(time: F.t(30), value: .number(9)))
        #expect(value.nextKeyframeTime(after: F.t(10)) == F.t(20) && value.previousKeyframeTime(before: F.t(20)) == F.t(10))
        #expect(value.nextKeyframeTime(after: F.t(30)) == nil)
        let movedOne = value.moveKeyframe(from: F.t(20), to: F.t(30))
        #expect(movedOne)
        #expect(value.keyframes.map(\.time) == [F.t(10), F.t(30)] && value.keyframes[1].value == .number(5))
        let missing = value.moveKeyframe(from: F.t(99), to: F.t(1))
        #expect(missing == false)
        value.setKeyframe(Keyframe(time: F.t(40), value: .number(7)))
        value.moveKeyframes(at: [F.t(30), F.t(40)], by: F.t(-20))
        #expect(value.keyframes.map(\.time) == [F.t(10), F.t(20)] && value.keyframes.map(\.value) == [.number(5), .number(7)])
        value.scaleKeyframes(about: F.t(10), by: 3)
        #expect(value.keyframes.map(\.time) == [F.t(10), F.t(40)])
        value.setInterpolation(.hold, at: F.t(10))
        #expect(value.value(at: F.t(30)) == .number(5))
        value.setAnimated(false, at: F.t(40))
        #expect(!value.isAnimated && value.base == .number(7))
        var marquee = AnimatedValue(.number(0), keyframes: [Keyframe(time: F.t(1), value: .number(1)), Keyframe(time: F.t(5), value: .number(2))])
        marquee.removeKeyframes(in: TimeRange(start: .zero, end: F.t(10)))
        #expect(!marquee.isAnimated && marquee.base == .number(1))
    }

    @Test func spatialBezierPathsTravelByArcLength() {
        var position = AnimatedValue(.point(0, 0), keyframes: [Keyframe(time: .zero, value: .point(0, 0)),
                                                                Keyframe(time: F.t(30), value: .point(1, 0))])
        // Straight: linear.
        #expect(position.value(at: F.t(15)) == .point(0.5, 0))
        // An arch: both handles point up by 0.5.
        position.setSpatialTangents(at: .zero, in: nil, out: CurvePoint(x: 0, y: -0.5))
        position.setSpatialTangents(at: F.t(30), in: CurvePoint(x: 0, y: -0.5), out: nil)
        guard let mid = position.value(at: F.t(15)).point else { Issue.record("no point"); return }
        #expect(abs(mid.x - 0.5) < 1e-6 && abs(mid.y - (-0.375)) < 1e-3)
        // Constant speed along the curve: equal times cover equal distances.
        var points: [(Double, Double)] = []
        for frame in stride(from: 0, through: 30, by: 3) { points.append(position.value(at: F.t(frame)).point!) }
        let steps = zip(points, points.dropFirst()).map { hypot($1.0 - $0.0, $1.1 - $0.1) }
        #expect((steps.max()! - steps.min()!) < 0.01 * steps.max()!)
        // Auto Bézier through three points curves through the middle one.
        var smooth = AnimatedValue(.point(0, 0), keyframes: [Keyframe(time: .zero, value: .point(0, 0)), Keyframe(time: F.t(10), value: .point(0.5, 0.5)),
                                                             Keyframe(time: F.t(20), value: .point(1, 0))])
        smooth.makeSpatialPathSmooth()
        #expect(smooth.keyframes[1].spatialOut == CurvePoint(x: 1.0 / 6, y: 0) && smooth.keyframes[0].spatialIn == nil)
        #expect(smooth.value(at: F.t(10)) == .point(0.5, 0.5))
    }
}

@Suite struct TimecodeTests {
    @Test func dropFrameRoundTripsForAFullDay() {
        for rate in [FrameRate.fps29_97, .fps59_94] {
            let day = Timecode.frameIndex(from: "24:00:00;00", rate: rate)!
            var previous: Timecode.Components?
            for frame in 0..<day {
                let c = Timecode.components(forFrame: frame, rate: rate)
                #expect(Timecode.frameIndex(of: c, rate: rate) == frame)
                if let p = previous {
                    // Strictly increasing, never naming a skipped number.
                    let a = ((p.hours * 60 + p.minutes) * 60 + p.seconds) * 100 + p.frames
                    let b = ((c.hours * 60 + c.minutes) * 60 + c.seconds) * 100 + c.frames
                    if b <= a { Issue.record("\(rate) frame \(frame) does not increase"); break }
                }
                previous = c
            }
            #expect(Timecode.string(forFrame: day, rate: rate) == "24:00:00;00")
            for frame in stride(from: 0, to: day, by: 997) {
                #expect(Timecode.parse(Timecode.string(forFrame: frame, rate: rate), rate: rate) == frame)
            }
        }
        #expect(Timecode.string(forFrame: 3600, rate: .fps59_94) == "00:01:00;04")
        #expect(Timecode.string(forFrame: 3599, rate: .fps59_94) == "00:00:59;59")
        #expect(Timecode.string(forFrame: 35_964, rate: .fps59_94) == "00:10:00;00")
        #expect(Timecode.string(forFrame: 2_589_408, rate: .fps29_97) == "24:00:00;00")
    }

    @Test func nonDropRoundTripsForEveryCommonRate() {
        for rate in FrameRate.common {
            for frame in stride(from: 0, to: rate.timecodeBase * 3600 * 24, by: 101) {
                let text = Timecode.string(forFrame: frame, rate: rate, dropFrame: false)
                #expect(Timecode.parse(text, rate: rate) == frame, "\(rate) \(text)")
                #expect(Timecode.frameIndex(from: text, rate: rate) == frame)
            }
        }
        #expect(Timecode.string(forFrame: 24 * 3600, rate: .fps23_976) == "01:00:00:00")
    }

    @Test func strictParsingOffsetsAndFeet() {
        #expect(Timecode.parse("00:01:00;00", rate: .fps29_97) == nil)   // skipped by drop-frame
        #expect(Timecode.parse("00:10:00;00", rate: .fps29_97) == 17_982)
        #expect(Timecode.parse("00:00:00:30", rate: .fps30) == nil)
        #expect(Timecode.parse("00:60:00:00", rate: .fps30) == nil)
        #expect(Timecode.parse("12:00", rate: .fps30) == nil)
        #expect(Timecode.parse("-00:00:01:00", rate: .fps25) == -25)
        let hour = MediaTime(seconds: 3600)
        #expect(Timecode.string(for: F.t(45), rate: .fps30, start: hour) == "01:00:01:15")
        var asset = F.asset("Cam")
        asset.info.startTimecode = hour
        #expect(asset.sourceTimecode(at: F.t(30)) == "01:00:01:00")
        #expect(Timecode.feetAndFrames(forFrame: 35) == "2+03" && Timecode.frameIndex(fromFeetAndFrames: "2+03") == 35)
        #expect(Timecode.frameIndex(fromFeetAndFrames: "2+16") == nil)
    }
}

@Suite struct ProjectTests {
    func sample() -> (Project, MediaAsset, MediaAsset) {
        var project = Project(name: "P")
        let a = F.asset("A"), b = F.asset("B")
        project.assets = [a, b]
        var timeline = F.timeline()
        timeline.place([PlacedClip(F.media(a, 0, 30), on: .video(0)), PlacedClip(F.media(a, 30, 30), on: .audio(0))], mode: .overwrite)
        project.timelines = [timeline]
        return (project, a, b)
    }

    @Test func binsNestMoveAndDeleteWithContents() {
        var (project, a, b) = sample()
        let footage = project.addBin(named: "Footage")
        let day1 = project.addBin(named: "Day 1", in: footage)
        project.moveAssets([a.id], toBin: day1)
        project.moveAssets([b.id], toBin: footage)
        #expect(project.assetIDs(inBin: footage) == [a.id, b.id] && project.descendantBinIDs(of: footage) == [day1])
        let refused = project.moveBin(footage, into: day1)
        #expect(refused == false)
        let moved = project.moveBin(day1, into: nil)
        #expect(moved && project.assetIDs(inBin: footage) == [b.id])
        project.renameBin(day1, to: "Day One")
        let removed = project.deleteBin(day1)
        #expect(removed == [a.id] && project.timelines[0].allClips.isEmpty && project.bins.count == 1)
        #expect(project.validate().isEmpty)
    }

    @Test func unusedRelinkAndConsolidate() {
        var (project, a, b) = sample()
        #expect(project.unusedAssetIDs() == [b.id])
        var copy = F.asset("A again")
        copy.url = a.url
        project.assets.append(copy)
        var timeline = project.timelines[0]
        timeline.place([PlacedClip(F.media(copy, 100, 30), on: .video(1))], mode: .overwrite)
        project.timelines[0] = timeline
        let merged = project.consolidateDuplicates()
        #expect(merged == [copy.id: a.id] && project.assets.count == 2)
        #expect(project.timelines[0].allClips.allSatisfy { $0.assetID == a.id })
        let shorter = MediaInfo(duration: F.t(100), video: a.info.video, audio: a.info.audio)
        let relinked = project.relink(a.id, to: URL(fileURLWithPath: "/new/A.mov"), info: shorter)
        #expect(relinked && project.asset(a.id)?.url.path == "/new/A.mov")
        #expect(project.timelines[0].allClips.allSatisfy { $0.sourceLimit == TimeRange(start: .zero, duration: F.t(100)) })
        project.removeAssets(project.unusedAssetIDs())
        #expect(project.assets.map(\.id) == [a.id])
    }

    @Test func validateFindsBrokenProjects() {
        var (project, a, _) = sample()
        project.bins.append(Bin(name: "Orphan", parentID: UUID()))
        let loopA = UUID(), loopB = UUID()
        project.bins += [Bin(id: loopA, name: "x", parentID: loopB), Bin(id: loopB, name: "y", parentID: loopA)]
        project.assets.append(a)
        project.timelines[0].videoTracks[0].clips.append(F.clip("Overlap", 10, 30))
        project.formatVersion = 99
        let issues = project.validate()
        #expect(issues.contains(.newerFormat(99)) && issues.contains(.duplicateAssetID(a.id)))
        #expect(issues.contains { if case .binParentMissing = $0 { true } else { false } })
        #expect(issues.contains(.binCycle(loopA)))
        #expect(issues.contains { if case .timeline(_, .overlap) = $0 { true } else { false } })
    }

    @Test func olderAndNewerProjectFilesStillOpen() throws {
        var (project, _, _) = sample()
        project.timelines[0].updateClip(project.timelines[0].allClips[0].id) { $0.groupID = UUID(); $0.frameHold = F.t(3) }
        let data = try JSONEncoder().encode(project)
        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        // An older file: no bins, no markers, clips without the newer fields; a newer one: extra keys
        // and a blend mode this version doesn't know.
        json.removeValue(forKey: "bins")
        json["futureSetting"] = ["anything": 1]
        var timelines = json["timelines"] as! [[String: Any]]
        timelines[0].removeValue(forKey: "markers")
        var tracks = timelines[0]["videoTracks"] as! [[String: Any]]
        tracks[0].removeValue(forKey: "height")
        tracks[0].removeValue(forKey: "isSolo")
        var clips = tracks[0]["clips"] as! [[String: Any]]
        clips[0].removeValue(forKey: "groupID")
        clips[0].removeValue(forKey: "frameHold")
        clips[0].removeValue(forKey: "fadeIn")
        clips[0]["blendMode"] = "plasma"
        clips[0]["label"] = "chartreuse"
        clips[0]["hologram"] = true
        var effects = clips[0]["effects"] as? [[String: Any]] ?? []
        effects.append(["typeID": "future.effect", "params": ["p": ["base": ["quaternion": [1, 2, 3, 4]]]]])
        effects.append(["typeID": "kept.effect"])
        clips[0]["effects"] = effects
        tracks[0]["clips"] = clips
        timelines[0]["videoTracks"] = tracks
        json["timelines"] = timelines
        let edited = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(Project.self, from: edited)
        let clip = decoded.timelines[0].videoTracks[0].clips[0]
        #expect(decoded.bins.isEmpty && decoded.timelines[0].markers.isEmpty)
        #expect(clip.groupID == nil && clip.frameHold == nil && clip.fadeIn == .zero && clip.blendMode == .normal && clip.label == nil)
        #expect(decoded.timelines[0].videoTracks[0].height == 56 && decoded.timelines[0].videoTracks[0].isSolo == false)
        // The effect with an unreadable parameter keeps its place, without that parameter.
        #expect(clip.effects.map(\.typeID) == ["future.effect", "kept.effect"] && clip.effects[0].params.isEmpty)
        #expect(decoded.timelines[0].audioTracks == project.timelines[0].audioTracks)
        // A file from before groups existed opens with every default.
        let minimal = #"{"id":"\#(UUID().uuidString)","name":"Old","assets":[],"timelines":[{"name":"S","videoTracks":[{"kind":"video","clips":[{"name":"c","content":{"solid":{"_0":{"red":1,"green":0,"blue":0}}},"start":0,"duration":254016000000}]}]}]}"#
        let old = try JSONDecoder().decode(Project.self, from: Data(minimal.utf8))
        let oldClip = try #require(old.timelines.first?.videoTracks.first?.clips.first)
        #expect(oldClip.speed == 1 && oldClip.isEnabled && oldClip.transform == .identity && oldClip.content == .solid(RGBAColor(red: 1, green: 0, blue: 0)))
        #expect(old.formatVersion == 1 && old.timelines[0].settings == TimelineSettings() && old.timelines[0].audioTracks.isEmpty)
    }
}
