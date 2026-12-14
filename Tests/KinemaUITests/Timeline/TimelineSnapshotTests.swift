// OWNER: Timeline workstream. The panel drawn off screen with a realistic sequence: pixel checks through
// the offscreen path, and PNGs (both themes, three zooms, 1× and 2×) written when
// `KINEMA_TIMELINE_SNAPSHOTS=<dir>` is set, for looking at.
import AppKit
import Foundation
import Testing
import KinemaCore
import KinemaEngine
import KinemaTestSupport
@testable import KinemaUI

@MainActor @Suite(.serialized) struct TimelineSnapshotTests {
    /// Imports three short movies with sound and builds a sequence that exercises everything the clip
    /// area draws: dozens of clips, labels, a disabled clip, speed changes, transitions, fades, volume
    /// keyframes, markers, In/Out, a nested sequence, a title, an offline clip.
    static func realisticSession(directory: URL) async throws -> EditorSession {
        let session = try TL.session()
        let urls = try (0..<3).map { try TestMedia.makeMovie(in: directory, name: "clip\($0)", size: PixelSize(width: 320, height: 180), frameCount: 150 + $0 * 30) }
        let assets = await session.importMedia(urls)
        #expect(assets.count == 3)
        var timeline = Timeline(name: "Edit", settings: TimelineSettings(size: PixelSize(width: 320, height: 180), frameRate: .fps30),
                                videoTrackCount: 3, audioTrackCount: 3)
        let rate = timeline.frameRate
        let names = ["Interview wide", "Interview close", "Street B-roll"]
        var cursor = 0
        var placed: [PlacedClip] = []
        for index in 0..<14 {
            let asset = assets[index % 3]
            let length = [90, 45, 120, 60, 30, 75][index % 6]
            var clips = timeline.makeClips(for: asset, at: rate.time(ofFrame: cursor), videoTrack: 0, audioTrack: 0)
            for i in clips.indices {
                clips[i].clip.name = names[index % 3]
                clips[i].clip.duration = rate.time(ofFrame: length)
                clips[i].clip.label = [nil, .violet, .cerulean, nil, .mango, .rose][index % 6]
                if index == 3 { clips[i].clip.isEnabled = false }
                if index == 5 { clips[i].clip.speed = 1.5 }
                if index == 7, clips[i].address.kind == .audio { clips[i].clip.fadeIn = rate.time(ofFrame: 15); clips[i].clip.fadeOut = rate.time(ofFrame: 20) }
                if index == 9, clips[i].address.kind == .audio {
                    clips[i].clip.volume = AnimatedValue(.number(0), keyframes: [
                        Keyframe(time: clips[i].clip.sourceStart + rate.time(ofFrame: 5), value: .number(0)),
                        Keyframe(time: clips[i].clip.sourceStart + rate.time(ofFrame: 20), value: .number(-18)),
                        Keyframe(time: clips[i].clip.sourceStart + rate.time(ofFrame: 40), value: .number(-3)),
                    ])
                }
            }
            placed += clips
            cursor += length + (index % 4 == 3 ? 20 : 0)
        }
        timeline.place(placed, mode: .overwrite)
        // B-roll on V2 / A2, a title on V3.
        var upper: [PlacedClip] = []
        for (index, start) in [40, 260, 520, 780].enumerated() {
            var clips = timeline.makeClips(for: assets[2], at: rate.time(ofFrame: start), videoTrack: 1, audioTrack: index % 2 == 0 ? 1 : nil)
            for i in clips.indices { clips[i].clip.duration = rate.time(ofFrame: 70); clips[i].clip.name = "Cutaway \(index + 1)"; clips[i].clip.label = .teal }
            upper += clips
        }
        var title = Clip(name: "Lower third — Ana Ruiz", content: .title(TitleDocument(layers: [.text("Ana Ruiz")])), start: rate.time(ofFrame: 100), duration: rate.time(ofFrame: 120))
        title.label = .lavender
        upper.append(PlacedClip(title, on: .video(2)))
        var offline = Clip(name: "Missing drone shot", content: .media(assetID: UUID()), start: rate.time(ofFrame: 620), duration: rate.time(ofFrame: 90))
        offline.effects = [EffectInstance(typeID: "color.basic")]
        upper.append(PlacedClip(offline, on: .video(2)))
        timeline.place(upper, mode: .overwrite)
        // The second cutaway holds its first frame (a "held" badge).
        timeline.setFrameHold([timeline.videoTracks[1].clips[1].id], at: .inPoint)
        // Music on A3.
        var music = timeline.makeClips(for: assets[1], at: .zero, videoTrack: nil, audioTrack: 2)
        for i in music.indices { music[i].clip.name = "Music bed"; music[i].clip.duration = rate.time(ofFrame: 180); music[i].clip.label = .forest; music[i].clip.fadeOut = rate.time(ofFrame: 30) }
        timeline.place(music, mode: .overwrite)
        let cuts = timeline.videoTracks[0].clips.map(\.end).prefix(6)
        for cut in cuts.dropFirst(1).enumerated().filter({ $0.offset % 2 == 0 }).map(\.element) {
            timeline.addTransition(typeID: BuiltIn.crossDissolve, at: cut, on: .video(0), duration: rate.time(ofFrame: 20))
        }
        timeline.markers = [Marker(time: rate.time(ofFrame: 150), name: "Beat", color: .yellow), Marker(time: rate.time(ofFrame: 410), color: .rose)]
        timeline.inPoint = rate.time(ofFrame: 200)
        timeline.outPoint = rate.time(ofFrame: 380)
        timeline.videoTracks[1].height = 48
        timeline.audioTracks[2].height = 40
        session.addTimeline(timeline)
        session.selectedClipIDs = Set(session.timeline!.videoTracks[0].clips.dropFirst(2).prefix(1).map(\.id))
        session.program.seek(to: rate.time(ofFrame: 230))
        return session
    }

    /// Renders until every thumbnail and waveform the view wants has arrived (bounded wait).
    static func settledSnapshot(_ panel: TimelinePanelView, scale: CGFloat) async throws -> CGImage {
        let deadline = Date().addingTimeInterval(30)
        var image = try #require(panel.snapshotImage(scale: scale))
        while !panel.isIdle, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            image = try #require(panel.snapshotImage(scale: scale))
        }
        image = try #require(panel.snapshotImage(scale: scale))
        return image
    }

    @Test func realisticSequenceInBothThemesAndThreeZooms() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await Self.realisticSession(directory: directory)
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let (panel, window) = TL.panel(session, size: CGSize(width: 1280, height: 420), appearance: appearance)
            defer { window.close() }
            panel.zoomToFit()
            // Two edit points picked for a multi-edit trim.
            let v1 = session.timeline!.videoTracks[0].clips
            panel.selectedEdits = [EditPoint(v1[1].id, .tail), EditPoint(v1[4].id, .head)]
            let theme = appearance == .darkAqua ? "dark" : "light"
            for (zoomName, pps) in [("fit", panel.pointsPerSecond), ("medium", 60.0), ("close", 400.0)] {
                TL.setView(panel, pps: pps, start: zoomName == "close" ? MediaTime(seconds: 6.2) : .zero)
                let image = try await Self.settledSnapshot(panel, scale: 2)
                #expect(image.width == 2560 && image.height == 840)
                TL.saveIfAsked(image, name: "timeline-\(theme)-\(zoomName)-2x")
                if zoomName == "medium" {
                    TL.saveIfAsked(try await Self.settledSnapshot(panel, scale: 1), name: "timeline-\(theme)-\(zoomName)-1x")
                }
            }
            #expect(panel.isIdle)
        }
    }
}
