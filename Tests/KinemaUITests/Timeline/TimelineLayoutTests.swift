// OWNER: Timeline workstream. The shared geometry: time ↔ x at every zoom, track ↔ y with resized and
// scrolled tracks, visible-clip search, ruler tick selection (drop-frame included), and hit-testing.
import CoreGraphics
import Foundation
import Testing
import KinemaCore
@testable import KinemaUI

@MainActor @Suite struct TimelineLayoutTests {
    static func layout(pps: Double = 30, start: MediaTime = .zero, dividerY: CGFloat = 200, video: [CGFloat] = [56, 80, 32],
                       audio: [CGFloat] = [48, 48], videoOffset: CGFloat = 0, audioOffset: CGFloat = 0) -> TimelineLayout {
        TimelineLayout(size: CGSize(width: 1000, height: 400), pointsPerSecond: pps, start: start, dividerY: dividerY,
                       videoOffset: videoOffset, audioOffset: audioOffset, videoHeights: video, audioHeights: audio)
    }

    @Test(arguments: [0.002, 0.5, 30.0, 1_000.0, 18_000.0])
    func frameBoundariesRoundTripAtEveryZoom(pps: Double) {
        for rate in [FrameRate.fps23_976, .fps29_97, .fps30, .fps59_94, FrameRate(12_000, 1001)] {
            // A start hours into a long sequence: the offset arithmetic must stay exact there too.
            let start = rate.time(ofFrame: 3 * 3600 * rate.timecodeBase)
            let layout = Self.layout(pps: pps, start: start)
            let span = max(Int(1000 / pps * rate.fps), 3)
            for n in stride(from: 0, through: span, by: max(span / 37, 1)) {
                let time = start + rate.time(ofFrame: n)
                let x = layout.x(for: time)
                #expect(abs(x - CGFloat(Double(n) / rate.fps * pps)) < 1e-6 * max(1, x))
                if pps * rate.frameDuration.seconds >= 1e-3 { #expect(layout.frameTime(atX: x, rate: rate) == time) }
            }
            #expect(layout.time(atX: 0) == start)
        }
    }

    @Test func widthAndDurationAreInverse() {
        let layout = Self.layout(pps: 47.5)
        let duration = FrameRate.fps25.time(ofFrame: 1234)
        #expect(abs(layout.duration(ofWidth: layout.width(of: duration)).ticks - duration.ticks) <= 1)
    }

    @Test func zoomKeepsTheTimeUnderTheAnchor() {
        let layout = Self.layout(pps: 20, start: MediaTime(seconds: 10))
        let anchorTime = layout.time(atX: 600)
        let zoomed = layout.zoomed(to: 160, about: 600)
        #expect(abs(zoomed.time(atX: 600).ticks - anchorTime.ticks) < MediaTime.ticksPerSecond / 1000)
        // Zooming out past time zero clamps the start at zero.
        #expect(layout.zoomed(to: 0.5, about: 600).start == .zero)
    }

    @Test func rowsStackFromTheDividerWithTheirOwnHeights() {
        let layout = Self.layout()
        #expect(layout.rowRect(for: .video(0)) == CGRect(x: 0, y: 144, width: 1000, height: 56))
        #expect(layout.rowRect(for: .video(1)) == CGRect(x: 0, y: 64, width: 1000, height: 80))
        #expect(layout.rowRect(for: .video(2)) == CGRect(x: 0, y: 32, width: 1000, height: 32))
        let audioTop = 200 + TimelineLayout.dividerHeight
        #expect(layout.rowRect(for: .audio(0)) == CGRect(x: 0, y: audioTop, width: 1000, height: 48))
        #expect(layout.rowRect(for: .audio(1)).minY == audioTop + 48)
        #expect(layout.rowRect(for: .video(3)).isNull)
        for address in [TrackAddress.video(0), .video(1), .video(2), .audio(0), .audio(1)] {
            #expect(layout.address(atY: layout.rowRect(for: address).midY) == address)
        }
        #expect(layout.address(atY: 10) == nil)            // above the top video track
        #expect(layout.address(atY: 203) == nil)           // the divider
        #expect(layout.address(atY: 399) == nil)           // below the last audio track
    }

    @Test func scrolledGroupsHideRowsOutsideTheirRegion() {
        // Video content (168) taller than its region (100): it can scroll by 68.
        let layout = Self.layout(dividerY: 100, videoOffset: 68, audioOffset: 30)
        #expect(layout.maxOffset(.video) == 68)
        #expect(layout.rowRect(for: .video(2)).minY == 0)
        // V1 is pushed below the divider: no longer hit in the video region.
        #expect(layout.rowRect(for: .video(0)).minY >= 100)
        #expect(layout.address(atY: layout.rowRect(for: .video(0)).midY) == nil || layout.address(atY: layout.rowRect(for: .video(0)).midY)?.kind == .audio)
        #expect(layout.rowRect(for: .audio(0)).minY == 100 + TimelineLayout.dividerHeight - 30)
        #expect(layout.address(atY: 100 + TimelineLayout.dividerHeight + 1) == .audio(0))
    }

    @Test func nearestTrackReportsDropsBeyondTheStacks() {
        let layout = Self.layout()
        #expect(layout.nearestTrack(of: .video, atY: 5)! == (.video(2), true))
        #expect(layout.nearestTrack(of: .video, atY: 150)! == (.video(0), false))
        #expect(layout.nearestTrack(of: .audio, atY: 390)! == (.audio(1), true))
        #expect(TimelineLayout(size: CGSize(width: 10, height: 10), pointsPerSecond: 1, dividerY: 5, videoHeights: [], audioHeights: [])
            .nearestTrack(of: .video, atY: 1) == nil)
    }

    @Test func visibleClipSearchMatchesALinearScan() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            var track = Track(kind: .video, name: "V1")
            var cursor = Int.random(in: 0...5, using: &generator)
            for _ in 0..<Int.random(in: 0...60, using: &generator) {
                let length = Int.random(in: 1...20, using: &generator)
                track.clips.append(Clip(name: "", content: .solid(.black), start: TL.frames(cursor), duration: TL.frames(length)))
                cursor += length + Int.random(in: 0...4, using: &generator)
            }
            let a = Int.random(in: 0...cursor + 5, using: &generator)
            let range = TimeRange(start: TL.frames(a), end: TL.frames(a + Int.random(in: 1...40, using: &generator)))
            let expected = track.clips.indices.filter { track.clips[$0].range.overlaps(range) }
            #expect(Array(TimelineLayout.visibleClipIndices(track, in: range)) == expected)
        }
        #expect(TimelineLayout.visibleClipIndices(Track(kind: .audio, name: ""), in: TimeRange(start: .zero, duration: TL.frames(9))).isEmpty)
    }

    @Test func edgeToleranceShrinksForShortClips() {
        #expect(TimelineLayout.edgeTolerance(forWidth: 400) == Theme.Timeline.edgeTolerance)
        #expect(TimelineLayout.edgeTolerance(forWidth: 8) == 2)
        #expect(TimelineLayout.edgeTolerance(forWidth: 1) == 1)
    }

    // MARK: Ruler

    @Test func rulerStepsKeepLabelsApartAtEveryZoom() {
        for rate in [FrameRate.fps23_976, .fps25, .fps29_97, .fps30, .fps59_94] {
            for pps in [0.002, 0.05, 1, 10, 60, 300, 3_000, 30_000] {
                let (major, minor) = RulerScale.steps(pointsPerSecond: pps, rate: rate)
                let spacing = Double(major) / Double(rate.timecodeBase) * pps
                // The largest step (96 hours) may be closer at the most extreme zoom-out; everything else is ≥ the minimum.
                #expect(spacing >= Double(RulerScale.minMajorSpacing) || major == 96 * 3600 * rate.timecodeBase)
                #expect(major % minor == 0)
            }
        }
        #expect(RulerScale.steps(pointsPerSecond: 3_000, rate: .fps30).major == 1)       // single frames
        #expect(RulerScale.steps(pointsPerSecond: 60, rate: .fps30).major == 60)         // two seconds
        #expect(RulerScale.steps(pointsPerSecond: 0.05, rate: .fps30).major == 30 * 3600) // an hour
    }

    @Test func dropFrameNominalCountsRoundTrip() {
        for rate in [FrameRate.fps29_97, .fps59_94] {
            for frame in stride(from: 0, through: 200_000, by: 7) {
                #expect(RulerScale.frame(forNominal: RulerScale.nominal(forFrame: frame, rate: rate), rate: rate) == frame)
            }
            // The count a minute starts on doesn't exist except every tenth minute: it maps to ;02 (;04 at 59.94).
            let base = rate.timecodeBase
            let dropped = base / 15
            let minuteOne = RulerScale.frame(forNominal: 60 * base, rate: rate)
            #expect(Timecode.string(forFrame: minuteOne, rate: rate).hasSuffix(String(format: "01:00;%02d", dropped)))
            let minuteTen = RulerScale.frame(forNominal: 600 * base, rate: rate)
            #expect(Timecode.string(forFrame: minuteTen, rate: rate) == "00:10:00;00")
        }
        #expect(RulerScale.nominal(forFrame: 1234, rate: .fps25) == 1234)
    }

    @Test func ticksAreLabelledWithTheirTimecode() {
        let rate = FrameRate.fps29_97
        // About two minutes in view at 8 points per second.
        let ticks = RulerScale.ticks(frames: 0...3700, pointsPerSecond: 8, rate: rate)
        let majors = ticks.filter(\.isMajor)
        #expect(!majors.isEmpty)
        for tick in majors { #expect(tick.label == Timecode.string(forFrame: tick.frame, rate: rate)) }
        #expect(majors.contains { $0.label == "00:01:00;02" })
        #expect(zip(ticks, ticks.dropFirst()).allSatisfy { $0.frame < $1.frame })
        #expect(RulerScale.ticks(frames: 0...0, pointsPerSecond: 30, rate: .fps30).first?.label == "00:00:00:00")
    }
}

@MainActor @Suite struct TimelineHitTestTests {
    /// V1: [0,30) [30,60) gap [90,120); A1 the same, linked. 10 points per frame.
    static func fixture() -> (TimelineHitTester, Timeline) {
        var timeline = Timeline(name: "T", settings: TimelineSettings(frameRate: .fps30), videoTrackCount: 1, audioTrackCount: 1)
        for (start, length) in [(0, 30), (30, 30), (90, 30)] {
            let link = UUID()
            for kind in [TrackKind.video, .audio] {
                var clip = Clip(name: "c\(start)", content: .solid(.black), start: TL.frames(start), duration: TL.frames(length))
                clip.linkID = link
                if kind == .video { timeline.videoTracks[0].clips.append(clip) } else { clip.id = UUID(); timeline.audioTracks[0].clips.append(clip) }
            }
        }
        let layout = TimelineLayout(timeline: timeline, size: CGSize(width: 2000, height: 300), pointsPerSecond: 300, dividerY: 120)
        return (TimelineHitTester(layout: layout, timeline: timeline), timeline)
    }

    @Test func bodiesEdgesCutsAndGaps() {
        let (tester, timeline) = Self.fixture()
        let v = timeline.videoTracks[0].clips
        let y = tester.layout.rowRect(for: .video(0)).minY + 30
        #expect(tester.hit(CGPoint(x: 150, y: y)) == .clip(id: v[0].id, address: .video(0), zone: .body))
        #expect(tester.hit(CGPoint(x: 3, y: y)) == .clip(id: v[0].id, address: .video(0), zone: .head))
        // At the cut between clip 0 and clip 1 (x = 300): the side the pointer is on decides.
        #expect(tester.hit(CGPoint(x: 297, y: y)) == .clip(id: v[0].id, address: .video(0), zone: .tail))
        #expect(tester.hit(CGPoint(x: 303, y: y)) == .clip(id: v[1].id, address: .video(0), zone: .head))
        // A free edge can be grabbed from just outside the clip.
        #expect(tester.hit(CGPoint(x: 604, y: y)) == .clip(id: v[1].id, address: .video(0), zone: .tail))
        #expect(tester.hit(CGPoint(x: 750, y: y)) == .gap(address: .video(0), range: TimeRange(start: TL.frames(60), end: TL.frames(90))))
        #expect(tester.hit(CGPoint(x: 1500, y: y)) == .emptyTrack(address: .video(0)))
        #expect(tester.hit(CGPoint(x: 100, y: 122)) == .divider)
        #expect(tester.hit(CGPoint(x: 100, y: 5)) == .none)
    }

    @Test func edgeToleranceScalesWithZoom() {
        var (tester, timeline) = Self.fixture()
        let v = timeline.videoTracks[0].clips
        let y = tester.layout.rowRect(for: .video(0)).minY + 30
        // Zoomed out so a clip is 12 points wide: the edge zone is 3 points, the middle is body.
        tester.layout.pointsPerSecond = 12
        #expect(tester.hit(CGPoint(x: 1, y: y)) == .clip(id: v[0].id, address: .video(0), zone: .head))
        #expect(tester.hit(CGPoint(x: 6, y: y)) == .clip(id: v[0].id, address: .video(0), zone: .body))
        #expect(tester.hit(CGPoint(x: 5, y: y)) != .clip(id: v[0].id, address: .video(0), zone: .head))
    }

    @Test func transitionsFadesAndKeyframes() {
        var (tester, timeline) = Self.fixture()
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: TL.frames(30), on: .video(0), duration: TL.frames(10))
        let a = timeline.audioTracks[0].clips[0].id
        timeline.updateClip(a) { clip in
            clip.fadeIn = TL.frames(6)
            clip.volume = AnimatedValue(.number(0), keyframes: [Keyframe(time: TL.frames(15), value: .number(-6))])
        }
        tester.timeline = timeline
        let layout = tester.layout
        let videoRow = layout.rowRect(for: .video(0))
        let transition = timeline.videoTracks[0].transitions[0]
        #expect(tester.hit(CGPoint(x: 300, y: videoRow.maxY - 8)) == .transition(id: transition.id, address: .video(0), zone: .body))
        #expect(tester.hit(CGPoint(x: layout.x(for: transition.range.start) + 1, y: videoRow.maxY - 8)) == .transition(id: transition.id, address: .video(0), zone: .head))
        let audioRect = layout.clipRect(start: .zero, end: TL.frames(30), on: .audio(0))
        #expect(tester.hit(CGPoint(x: layout.x(for: TL.frames(6)), y: audioRect.minY + 3)) == .clip(id: a, address: .audio(0), zone: .fadeIn))
        let clip = timeline.clip(a)!
        let band = RubberBand(clip: clip, kind: .audio, rect: audioRect, layout: layout)!
        let p = band.point(for: clip.volume.keyframes[0])
        #expect(tester.hit(p) == .clip(id: a, address: .audio(0), zone: .rubberBand(keyframe: 0)))
    }

    @Test func editPointsAndMarquee() {
        let (tester, timeline) = Self.fixture()
        let y = tester.layout.rowRect(for: .video(0)).midY
        let edit = tester.editPoint(near: CGPoint(x: 302, y: y))
        #expect(edit?.time == TL.frames(30))
        #expect(edit?.outgoing == timeline.videoTracks[0].clips[0].id && edit?.incoming == timeline.videoTracks[0].clips[1].id)
        let free = tester.editPoint(near: CGPoint(x: 598, y: y))
        #expect(free?.incoming == nil && free?.outgoing == timeline.videoTracks[0].clips[1].id)
        #expect(tester.editPoint(near: CGPoint(x: 450, y: y)) == nil)
        // A marquee over the second half of V1 only.
        let rect = CGRect(x: 350, y: y - 2, width: 700, height: 4)
        #expect(tester.clips(in: rect) == [timeline.videoTracks[0].clips[1].id, timeline.videoTracks[0].clips[2].id])
    }

    @Test func rubberBandMappingRoundTrips() {
        let layout = TimelineLayout(size: CGSize(width: 100, height: 100), pointsPerSecond: 30, dividerY: 50, videoHeights: [60], audioHeights: [60])
        let clip = Clip(name: "", content: .solid(.black), start: .zero, duration: TL.frames(30))
        let rect = CGRect(x: 0, y: 0, width: 100, height: 60)
        let audio = RubberBand(clip: clip, kind: .audio, rect: rect, layout: layout)!
        for dB in [-40.0, -12, -6, 0, 3, 6] { #expect(abs(audio.value(atY: audio.y(forValue: dB)) - dB) < 1e-6) }
        #expect(audio.y(forValue: 6) == audio.bandRect.minY)
        #expect(audio.y(forValue: 0) < audio.y(forValue: -6))
        let video = RubberBand(clip: clip, kind: .video, rect: rect, layout: layout)!
        #expect(abs(video.value(atY: video.y(forValue: 0.25)) - 0.25) < 1e-9)
        #expect(RubberBand(clip: clip, kind: .audio, rect: CGRect(x: 0, y: 0, width: 10, height: 20), layout: layout) == nil)
    }
}
