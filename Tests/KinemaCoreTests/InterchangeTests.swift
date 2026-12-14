import Foundation
import Testing
@testable import KinemaCore

@Suite struct InterchangeTests {
    /// V1: A (0–60) dissolving into B (60–120), a gap, C (150–180, 2× speed) with a fade-out; A1: A's linked
    /// sound; a marker; In/Out.
    func sample() -> (Project, Timeline) {
        let a = F.asset("Alpha", frames: 600), b = F.asset("Bravo", frames: 600), c = F.asset("Charlie", frames: 600)
        var project = Project()
        project.assets = [a, b, c]
        var timeline = F.timeline(video: 2, audio: 2)
        timeline.name = "Cut & Print"
        let link = UUID()
        var picture = F.media(a, 0, 60, source: 100)
        picture.linkID = link
        var sound = F.media(a, 0, 60, source: 100)
        sound.linkID = link
        var fast = F.media(c, 150, 30, source: 10)
        fast.speed = 2
        timeline.place([PlacedClip(picture, on: .video(0)), PlacedClip(sound, on: .audio(0)),
                        PlacedClip(F.media(b, 60, 60, source: 200), on: .video(0)), PlacedClip(fast, on: .video(0))], mode: .overwrite)
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(60), on: .video(0), duration: F.t(20))
        timeline.addTransition(typeID: BuiltIn.crossDissolve, at: F.t(180), on: .video(0), duration: F.t(10))
        timeline.addMarker(Marker(time: F.t(30), name: "Beat"))
        timeline.inPoint = F.t(10)
        timeline.outPoint = F.t(170)
        project.timelines = [timeline]
        return (project, timeline)
    }

    /// The picture at every frame, as (track item kind, clip names, media requests), so two timelines can be
    /// compared by what they show rather than how they are stored.
    func picture(_ timeline: Timeline, _ project: Project, frames: Range<Int>) -> [String] {
        let resolver = FrameResolver(project: project)
        let names = Dictionary(timeline.allClips.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        func describe(_ layer: CompositionLayer?) -> String {
            guard let layer else { return "-" }
            let source: String
            if case .media(let request) = layer.source {
                source = "\(project.asset(request.assetID)?.name ?? "?")@\(F.rate.frameIndex(at: request.time))"
            } else { source = "other" }
            return "\(names[layer.clipID] ?? "?"):\(source)"
        }
        return frames.map { frame in
            resolver.composition(timeline: timeline, time: F.t(frame)).items.map { item in
                switch item {
                case .layer(let layer): describe(layer)
                case .transition(let t): "T[\(describe(t.from))>\(describe(t.to)) \(Int((t.progress * 100).rounded()))]"
                }
            }.joined(separator: "|")
        }
    }

    @Test func fcp7XMLRoundTrips() throws {
        let (project, timeline) = sample()
        let xml = timeline.fcp7XML(project: project)
        #expect(xml.contains("<xmeml version=\"5\">") && xml.contains("Cut &amp; Print") && xml.contains("<alignment>end-black</alignment>"))
        // Each file is defined once and referred to after.
        #expect(xml.components(separatedBy: "<pathurl>").count - 1 == 3)
        let imported = try Timeline.importFCP7XML(Data(xml.utf8), assets: project.assets)
        #expect(imported.newAssets.isEmpty && imported.warnings.isEmpty)
        let back = imported.timeline
        expectValid(back)
        #expect(back.name == timeline.name && back.settings.frameRate == F.rate && back.id == timeline.id)
        #expect(F.names(back, .video(0)) == F.names(timeline, .video(0)) && F.starts(back, .video(0)) == F.starts(timeline, .video(0)))
        #expect(back[.video(0)]!.clips.map(\.sourceStart) == timeline[.video(0)]!.clips.map(\.sourceStart))
        #expect(back[.video(0)]!.clips.map(\.speed) == [1, 1, 2])
        #expect(back[.video(0)]!.transitions.map(\.range) == timeline[.video(0)]!.transitions.map(\.range))
        #expect(back[.video(0)]!.clips[0].linkID != nil && back[.video(0)]!.clips[0].linkID == back[.audio(0)]!.clips[0].linkID)
        #expect(back.markers.map(\.name) == ["Beat"] && back.inPoint == F.t(10) && back.outPoint == F.t(170))
        var merged = project
        merged.timelines = [back]
        #expect(picture(back, merged, frames: 0..<200) == picture(timeline, project, frames: 0..<200))
    }

    @Test func fcp7XMLFromAnotherApplication() throws {
        // Hand-written in the shape other editors export: -1 edges at a transition, no Kinema extras, a
        // file referenced by id the second time, an NTSC rate and an unknown transition.
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE xmeml>
        <xmeml version="4"><project><children><sequence id="s1"><name>From Elsewhere</name>
        <rate><timebase>30</timebase><ntsc>TRUE</ntsc></rate>
        <media><video><format><samplecharacteristics><width>1280</width><height>720</height></samplecharacteristics></format>
        <track>
          <clipitem id="c1"><name>One</name><start>0</start><end>-1</end><in>0</in><out>100</out>
            <file id="f1"><name>shot.mov</name><pathurl>file:///Volumes/Media/shot.mov</pathurl><duration>900</duration>
              <rate><timebase>30</timebase><ntsc>TRUE</ntsc></rate><media><video/></media></file></clipitem>
          <transitionitem><start>90</start><end>110</end><alignment>center</alignment><effect><name>Dip to White</name></effect></transitionitem>
          <clipitem id="c2"><name>Two</name><start>-1</start><end>200</end><in>300</in><out>400</out><file id="f1"/></clipitem>
        </track></video></media></sequence></children></project></xmeml>
        """
        let imported = try Timeline.importFCP7XML(Data(xml.utf8))
        let timeline = imported.timeline
        expectValid(timeline)
        #expect(timeline.settings.frameRate == .fps29_97 && timeline.settings.size == PixelSize(width: 1280, height: 720))
        #expect(timeline.videoTracks[0].clips.map(\.name) == ["One", "Two"])
        let rate = FrameRate.fps29_97
        #expect(timeline.videoTracks[0].clips.map { rate.frameIndex(at: $0.start) } == [0, 100])
        #expect(timeline.videoTracks[0].transitions.count == 1 && timeline.videoTracks[0].transitions[0].cut == rate.time(ofFrame: 100))
        #expect(imported.newAssets.count == 1 && imported.newAssets[0].url.path == "/Volumes/Media/shot.mov")
        #expect(timeline.allClips.allSatisfy { $0.assetID == imported.newAssets[0].id })
        #expect(imported.warnings.count == 1)
        #expect(throws: KinemaError.self) { try Timeline.importFCP7XML(Data("<html/>".utf8)) }
        #expect(throws: KinemaError.self) { try Timeline.importFCP7XML(Data("not xml".utf8)) }
    }

    @Test func edlRoundTripsThePicture() throws {
        let (project, timeline) = sample()
        let edl = timeline.cmx3600EDL(project: project, audioTracks: [0], recordStart: MediaTime(seconds: 3600))
        #expect(edl.hasPrefix("TITLE: Cut & Print\nFCM: NON-DROP FRAME"))
        #expect(edl.contains("ALPHA    V     C        00:00:03:10 00:00:05:00 01:00:00:00 01:00:01:20"))
        #expect(edl.contains("D    020") && edl.contains("BL       V     D    010") && edl.contains("M2   CHARLIE"))
        let imported = try Timeline.importCMX3600EDL(edl, settings: timeline.settings, assets: project.assets)
        #expect(imported.newAssets.isEmpty)
        let back = imported.timeline
        expectValid(back)
        var merged = project
        merged.timelines = [back]
        // Same picture at every frame (the dissolve comes back aligned to start at its edit, same frames).
        let original = picture(timeline, project, frames: 0..<200).map { $0.replacingOccurrences(of: "-a", with: "") }
        let restored = picture(back, merged, frames: 0..<200)
        for (frame, (a, b)) in zip(original, restored).enumerated() where Self.stripNames(a) != Self.stripNames(b) {
            Issue.record("frame \(frame): \(a) vs \(b)")
            break
        }
        #expect(F.starts(back, .audio(0)) == [0] && F.ends(back, .audio(0)) == [60])
    }

    /// Clip names differ after an EDL (it names clips by reel or clip name); compare the media shown.
    static func stripNames(_ text: String) -> String {
        text.replacingOccurrences(of: #"[A-Za-z0-9\- ]+:"#, with: "", options: .regularExpression)
    }

    @Test func edlFromAnotherApplication() throws {
        let edl = """
        TITLE: Reel Test
        FCM: DROP FRAME

        001  BL       V     C        00:00:00:00 00:00:00:00 01:00:00:00 01:00:00:00
        001  TAPE1    B     D    030 00:10:00:00 00:10:05:00 01:00:00:00 01:00:05:00
        * TO CLIP NAME: interview.mov

        002  TAPE2    AA/V  C        00:20:00:00 00:20:02:00 01:00:05:00 01:00:07:00
        M2   TAPE2       059.9                00:20:00:00
        * FROM CLIP NAME: broll.mov

        003  TAPE3    V     W001 015 00:30:00:00 00:30:01:00 01:00:07:00 01:00:08:00
        """
        let settings = TimelineSettings(frameRate: .fps29_97)
        let imported = try Timeline.importCMX3600EDL(edl, settings: settings)
        let timeline = imported.timeline
        expectValid(timeline)
        let rate = FrameRate.fps29_97
        #expect(timeline.name == "Reel Test" && timeline.audioTracks.count == 2)
        #expect(timeline.videoTracks[0].clips.map(\.name) == ["interview.mov", "broll.mov", "TAPE3"])
        #expect(timeline.videoTracks[0].clips.map { rate.frameIndex(at: $0.start) } == [0, 150, 210])
        // The fade from black became a fade-in at the free head; the wipe a dissolve, with a warning.
        #expect(timeline.videoTracks[0].transitions.count == 2 && timeline.videoTracks[0].transitions[0].range.start == .zero)
        #expect(imported.warnings.count == 1)
        #expect(abs(timeline.videoTracks[0].clips[1].speed - 2) < 0.01)
        // B = picture + A1; AA/V = picture + A1 + A2, linked.
        #expect(timeline.audioTracks[0].clips.count == 2 && timeline.audioTracks[1].clips.count == 1)
        #expect(timeline.videoTracks[0].clips[1].linkID != nil && timeline.videoTracks[0].clips[1].linkID == timeline.audioTracks[1].clips[0].linkID)
        // Source timecode of an unresolved reel is kept as source time: 00:10:00;00 at 29.97 DF.
        #expect(rate.frameIndex(at: timeline.videoTracks[0].clips[0].sourceStart) == 17_982)
        #expect(imported.newAssets.count == 3)
        #expect(throws: KinemaError.self) { try Timeline.importCMX3600EDL("TITLE: empty\n") }
    }
}
