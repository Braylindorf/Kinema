// OWNER: Timeline workstream. Performance of the paths the brief names, on a 2,000-clip, 12-track sequence
// at 1600×500 points, 2×. Runs only with KINEMA_BENCH=1, in a release build:
//   KINEMA_BENCH=1 swift test -c release -Xswiftc -enable-testing -j 3 --filter TimelineBenchmarks
// Prints one line per measurement ("TIMELINE-BENCH …"). Checks only generous bounds, so it can't fail
// on a busy machine for the wrong reason; the numbers are for the report.
import AppKit
import Foundation
import Testing
import KinemaCore
import KinemaTestSupport
@testable import KinemaUI

@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["KINEMA_BENCH"] == "1"))
struct TimelineBenchmarks {
    /// 6 video + 6 audio tracks, 2,000 clips of real (tiny) media so thumbnails and waveforms draw.
    static func session(directory: URL) async throws -> EditorSession {
        let session = try TL.session()
        let urls = try (0..<3).map { try TestMedia.makeMovie(in: directory, name: "bench\($0)", frameCount: 240) }
        let assets = await session.importMedia(urls)
        var timeline = Timeline(name: "Bench", settings: TimelineSettings(size: PixelSize(width: 320, height: 180), frameRate: .fps30),
                                videoTrackCount: 6, audioTrackCount: 6)
        let rate = timeline.frameRate
        var generator = SystemRandomNumberGenerator()
        for (trackIndex, address) in timeline.trackAddresses.enumerated() {
            var cursor = Int.random(in: 0...30, using: &generator)
            for index in 0..<(2000 / 12 + (trackIndex < 2000 % 12 ? 1 : 0)) {
                let asset = assets[(index + address.index) % assets.count]
                let length = Int.random(in: 20...200, using: &generator)
                var clip = Clip(asset: asset, start: rate.time(ofFrame: cursor))
                clip.duration = rate.time(ofFrame: min(length, 230))
                clip.label = LabelColor.allCases[(index * 7 + address.index) % LabelColor.allCases.count]
                if address.kind == .audio { clip.fadeIn = rate.time(ofFrame: 6) }
                if address.kind == .video { timeline.videoTracks[address.index].clips.append(clip) } else { timeline.audioTracks[address.index].clips.append(clip) }
                cursor += min(length, 230) + Int.random(in: 0...12, using: &generator)
            }
        }
        #expect(timeline.allClips.count == 2000)
        session.addTimeline(timeline)
        return session
    }

    static func stats(_ samples: [Double]) -> String {
        let sorted = samples.sorted()
        let mean = samples.reduce(0, +) / Double(max(samples.count, 1))
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return String(format: "mean %.3f ms  p95 %.3f ms  max %.3f ms  (n=%d)", mean * 1000, p95 * 1000, (sorted.last ?? 0) * 1000, samples.count)
    }

    static func settle(_ panel: TimelinePanelView) async throws {
        let deadline = Date().addingTimeInterval(20)
        _ = panel.clipView.renderImage(scale: 2)
        while !panel.isIdle, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            _ = panel.clipView.renderImage(scale: 2)
        }
    }

    @Test func frameTimesScrollZoomDragAndPlayhead() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await Self.session(directory: directory)
        let (panel, window) = TL.panel(session, size: CGSize(width: 1600, height: 500))
        defer { window.close() }
        let clipCount = session.timeline!.allClips.count
        print("TIMELINE-BENCH sequence: \(clipCount) clips, 12 tracks, panel 1600×500 pt @2x, clip area \(Int(panel.clipAreaFrame.width))×\(Int(panel.clipAreaFrame.height)) pt")

        // Fit: every clip visible (the worst case for instance count).
        panel.zoomToFit()
        try await Self.settle(panel)
        var fit: [Double] = []
        for _ in 0..<60 { _ = panel.clipView.renderImage(scale: 2); fit.append(panel.lastFrameCPUSeconds) }
        if let image = panel.snapshotImage(scale: 2) { TL.saveIfAsked(image, name: "bench-2000-fit-2x") }
        print("TIMELINE-BENCH fit (all \(clipCount) clips visible, \(panel.clipView.lastSceneInstanceCount) instances): \(Self.stats(fit))")

        // Scrolling at a working zoom (about 20 clips per track in view).
        TL.setView(panel, pps: 25, start: MediaTime(seconds: 30))
        try await Self.settle(panel)
        var scroll: [Double] = []
        for step in 0..<240 {
            panel.scroll(toStart: MediaTime(seconds: 30 + Double(step) * 0.5))
            _ = panel.clipView.renderImage(scale: 2)
            scroll.append(panel.lastFrameCPUSeconds)
        }
        if let image = panel.snapshotImage(scale: 2) { TL.saveIfAsked(image, name: "bench-2000-scrolled-2x") }
        print("TIMELINE-BENCH scroll at 25 pt/s (\(panel.clipView.lastSceneInstanceCount) instances): \(Self.stats(scroll))")

        // Zooming from the whole sequence to single frames about the middle.
        panel.zoomToFit()
        var zoom: [Double] = []
        let from = panel.pointsPerSecond
        let to = 6000.0
        for step in 0...180 {
            panel.zoom(to: from * pow(to / from, Double(step) / 180), aboutX: panel.clipAreaFrame.width / 2)
            _ = panel.clipView.renderImage(scale: 2)
            zoom.append(panel.lastFrameCPUSeconds)
        }
        print("TIMELINE-BENCH zoom fit → frames: \(Self.stats(zoom))")

        // Build-only (no GPU encode) at the working zoom, for the CPU split.
        TL.setView(panel, pps: 25, start: MediaTime(seconds: 60))
        var build: [Double] = []
        for _ in 0..<120 { build.append(panel.clipView.buildOnly(scale: 2)) }
        print("TIMELINE-BENCH scene build only at 25 pt/s: \(Self.stats(build))")

        // Drags: main-thread time per mouse move, the Core operation alone, and the session's preview alone.
        let clip = session.timeline!.videoTracks[2].clips[40]
        TL.setView(panel, pps: 25, start: clip.start - MediaTime(seconds: 5))
        let pair = session.timeline!.linkedClipIDs(clip.id)
        func measureDrag(_ name: String, from grab: CGPoint, _ modifiers: NSEvent.ModifierFlags,
                         model operation: (inout Timeline, Int) -> Void) {
            panel.inputView.mouseDown(with: TL.mouse(.leftMouseDown, panel, grab, modifiers))
            panel.inputView.mouseDragged(with: TL.mouse(.leftMouseDragged, panel, CGPoint(x: grab.x + 5, y: grab.y), modifiers))
            var moves: [Double] = []
            for step in 1...120 {
                // Back and forth, so a trim never runs into its limits and stops doing work.
                let offset = CGFloat(step % 40) * 1.7 - 30
                let event = TL.mouse(.leftMouseDragged, panel, CGPoint(x: grab.x + offset, y: grab.y), modifiers)
                let start = DispatchTime.now().uptimeNanoseconds
                panel.inputView.mouseDragged(with: event)
                moves.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            }
            TL.escape(panel)
            let base = session.timeline!
            var model: [Double] = []
            var preview: [Double] = []
            _ = session.beginInteractiveEdit()
            for step in 1...120 {
                var copy = base
                let start = DispatchTime.now().uptimeNanoseconds
                operation(&copy, step % 40 - 18)
                model.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
                let previewStart = DispatchTime.now().uptimeNanoseconds
                session.previewInteractiveEdit(copy)
                preview.append(Double(DispatchTime.now().uptimeNanoseconds - previewStart) / 1e9)
            }
            session.cancelInteractiveEdit()
            print("TIMELINE-BENCH \(name): whole mouse-move handler \(Self.stats(moves))")
            print("TIMELINE-BENCH \(name): Core operation alone \(Self.stats(model))")
            print("TIMELINE-BENCH \(name): session.previewInteractiveEdit alone (session + engine stand-in) \(Self.stats(preview))")
            let meanMove = moves.reduce(0, +) / Double(moves.count)
            let meanModel = model.reduce(0, +) / Double(model.count)
            let meanPreview = preview.reduce(0, +) / Double(preview.count)
            print(String(format: "TIMELINE-BENCH %@: panel's own share (handler − Core operation − session preview) mean %.3f ms",
                         name, (meanMove - meanModel - meanPreview) * 1000))
        }
        // Moving a linked pair: `Timeline.move(linked:)`.
        measureDrag("move drag", from: TL.centre(of: clip.id, panel), []) { timeline, frames in
            timeline.move(pair, by: TL.frames(frames), mode: .overwrite, linked: true)
        }
        // ⌘-dragging an edge: a linked ripple trim, `Timeline.trim(_:by:mode:linked:)` (11 tracks shift).
        measureDrag("ripple trim drag", from: TL.edge(.tail, of: clip.id, panel), .command) { timeline, frames in
            timeline.trim([EditPoint(clip.id, .tail)], by: TL.frames(frames), mode: .ripple, linked: true)
        }

        // Playhead-only frames during playback: moving the playhead layer and the timecode readout.
        var playhead: [Double] = []
        for step in 0..<300 {
            session.program.seek(to: TL.frames(900 + step))
            let start = DispatchTime.now().uptimeNanoseconds
            panel.updatePlayhead()
            panel.headerCorner.showTime(TL.frames(900 + step))
            playhead.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
        }
        print("TIMELINE-BENCH playhead-only update (no clip redraw): \(Self.stats(playhead))")

        let usage = panel.cacheUsage
        print("TIMELINE-BENCH memory: thumbnails \(usage.thumbnails >> 20) MB of \(usage.thumbnailBudget >> 20) MB budget, waveforms \(usage.waveforms >> 10) KB of \(usage.waveformBudget >> 20) MB budget")
        #expect(usage.thumbnails <= usage.thumbnailBudget && usage.waveforms <= usage.waveformBudget)
        #expect(Self.median(scroll) < 0.050)
    }

    static func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
}
