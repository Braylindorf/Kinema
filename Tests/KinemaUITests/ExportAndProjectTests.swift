// OWNER: App workstream (W7). Export settings from the dialog's choices, the export queue, the project
// panel's tree, the sequence presets, the transform overlay's geometry, and documents.
import CoreGraphics
import Foundation
import Testing
import KinemaCore
@testable import KinemaEngine
import KinemaMedia
import KinemaTestSupport
@testable import KinemaUI

@Suite struct ExportOptionsTests {
    let timeline: Timeline = {
        var t = Timeline(name: "T", settings: TimelineSettings(size: .hd1080, frameRate: .fps30))
        t.videoTracks[0].clips = [Clip(name: "c", content: .solid(.black), start: .zero, duration: MediaTime(seconds: 10))]
        return t
    }()

    @Test func defaultsMatchTheSequence() {
        let settings = ExportOptions().settings(for: timeline)
        #expect(settings == ExportSettings())
        #expect(ExportOptions().outputSize(for: timeline) == .hd1080)
    }

    @Test func containerRulesAndMapping() {
        var options = ExportOptions()
        options.container = .mov
        options.videoCodec = .proRes422HQ
        options.audioCodec = .pcm24
        options.size = .preset(.uhd4K)
        options.frameRate = .fps24
        options.videoMegabits = 50
        let settings = options.settings(for: timeline)
        #expect(settings.container == .mov && settings.videoCodec == .proRes422HQ && settings.audioCodec == .pcm24)
        #expect(settings.size == .uhd4K && settings.frameRate == .fps24)
        #expect(settings.videoBitRate == nil, "ProRes has no bit rate to choose")
        // Back to MP4: ProRes and PCM aren't allowed there.
        options.container = .mp4
        options.normalize()
        #expect(options.videoCodec == .h264 && options.audioCodec == .aac)
        options.videoMegabits = 12.5
        #expect(options.settings(for: timeline).videoBitRate == 12_500_000)
        // A preset size equal to the sequence's means "match".
        options.size = .preset(.hd1080)
        #expect(options.settings(for: timeline).size == nil)
        // Odd custom sizes become even (encoders need them).
        options.size = .custom(PixelSize(width: 1001, height: 501))
        #expect(options.settings(for: timeline).size == PixelSize(width: 1002, height: 502))
        // Both kinds off can't happen.
        options.includeVideo = false
        options.includeAudio = false
        options.normalize()
        #expect(options.includeVideo)
        #expect(ExportOptions.codecs(for: .mp4) == [.h264, .hevc, .hevc10] && ExportOptions.codecs(for: .mov).count == VideoCodec.allCases.count)
    }

    @Test func rangeAndEstimate() {
        var options = ExportOptions()
        #expect(options.timeRange(for: timeline) == TimeRange(start: .zero, duration: MediaTime(seconds: 10)))
        options.range = .inToOut
        #expect(options.timeRange(for: timeline) == nil, "In to Out needs both marks")
        var marked = timeline
        marked.inPoint = MediaTime(seconds: 2)
        marked.outPoint = MediaTime(seconds: 4)
        #expect(options.timeRange(for: marked)?.duration == MediaTime(seconds: 2))
        #expect(ExportOptions().timeRange(for: Timeline(name: "Empty")) == nil)
        // H.264 at the automatic rate for 10 s plus 256 kb/s AAC, with 0.5% overhead.
        let auto = Double(MovieWriter.defaultBitRate(size: .hd1080, frameRate: .fps30, codec: .h264))
        let expected = Int64(((auto + 256_000) * 10 / 8 * 1.005).rounded())
        #expect(ExportOptions().estimatedBytes(for: timeline) == expected)
        // ProRes 422 HQ at 1080p29.97 is Apple's 220 Mb/s.
        var prores = ExportOptions()
        prores.container = .mov
        prores.videoCodec = .proRes422HQ
        prores.frameRate = .fps29_97
        #expect(abs(prores.videoBitsPerSecond(for: timeline) - 220e6) < 1e3)
        prores.includeAudio = true
        prores.audioCodec = .pcm16
        #expect(prores.audioBitsPerSecond(for: timeline) == 48_000 * 2 * 16)
        prores.includeVideo = false
        #expect(prores.videoBitsPerSecond(for: timeline) == 0)
    }

    @Test func presetsAreValid() {
        // The dialog's presets are the Engine's; each maps onto the dialog's choices and back unchanged.
        #expect(Set(ExportPreset.builtIn.map(\.id)).count == ExportPreset.builtIn.count)
        let timeline = Timeline(name: "T", settings: TimelineSettings(size: .hd1080, frameRate: .fps30))
        for preset in ExportPreset.builtIn {
            let options = ExportOptions(preset: preset)
            #expect(ExportOptions.codecs(for: options.container).contains(options.videoCodec), "\(preset.name)")
            #expect(options.fileExtension == preset.filenameExtension, "\(preset.name)")
            var expected = preset.settings
            if expected.size == timeline.settings.size { expected.size = nil }
            if !options.usesBitRate { expected.videoBitRate = nil }
            #expect(options.settings(for: timeline) == expected, "\(preset.name)")
        }
        #expect(FrameRate.fps29_97.uiLabel == "29.97 fps" && FrameRate.fps24.uiLabel == "24 fps" && FrameRate.fps23_976.uiLabel == "23.976 fps")
    }

    @Test func sequencePresets() {
        #expect(SequencePreset.preset(SequencePreset.defaultID)?.settings == TimelineSettings(size: .hd1080, frameRate: .fps29_97))
        #expect(Set(SequencePreset.all.map(\.id)).count == SequencePreset.all.count)
        #expect(SequencePreset.matching(TimelineSettings(size: .uhd4K, frameRate: .fps24))?.group == "UHD 4K")
    }
}

@MainActor @Suite(.serialized) struct ExportQueueTests {
    @Test func anExportWritesTheRangeAndReports() async throws {
        let fx = try await Fixture.make(movies: 2)
        defer { fx.cleanUp() }
        let queue = ExportJobs(services: fx.session.services)
        var reports: [String] = []
        queue.report = { reports.append($0) }
        let first = fx.directory.appendingPathComponent("a.mp4")
        // An explicit range wins over the marked In and Out (the dialog's Entire Sequence passes one).
        fx.session.editTimeline("Mark") { $0.inPoint = Fixture.f(5); $0.outPoint = Fixture.f(10) }
        await queue.add(timeline: fx.timeline, project: fx.session.project, range: TimeRange(start: .zero, duration: Fixture.f(20)),
                        settings: ExportSettings(), to: first)
        await queue.waitUntilIdle()
        #expect(queue.jobs.map(\.state) == [.finished])
        let exported = try await fx.session.services.media.importAsset(at: first)
        #expect(abs(exported.info.duration.seconds - 20.0 / 30) < 0.07)
        #expect(reports == ["Exported a.mp4"])
        queue.clearFinished()
        #expect(queue.jobs.isEmpty)
    }

    @Test func exportsRunInOrderAndAWaitingOneCancels() async throws {
        // The Engine's queue with a runner the test holds open, so the second job is certainly still waiting.
        let gate = ExportGate()
        let engineQueue = ExportQueue(run: { _, _, context in
            await gate.wait()
            try context.checkCancelled()
        })
        let queue = ExportJobs(queue: engineQueue)
        var reports: [String] = []
        queue.report = { reports.append($0) }
        let folder = FileManager.default.temporaryDirectory
        await queue.add(timeline: Timeline(name: "A"), project: Project(), range: nil, settings: ExportSettings(), to: folder.appendingPathComponent("a.mp4"))
        let second = await queue.add(timeline: Timeline(name: "B"), project: Project(), range: nil, settings: ExportSettings(),
                                     to: folder.appendingPathComponent("b.mp4"))
        if case .queued = await engineQueue.jobs.last?.state {} else { Issue.record("the second job should be waiting") }
        queue.cancel(second)
        let cancelled = await waitFor { if case .cancelled = await engineQueue.jobs.last?.state { true } else { false } }
        #expect(cancelled)
        await gate.open()
        await queue.waitUntilIdle()
        #expect(queue.jobs.map(\.state) == [.finished, .cancelled])
        #expect(reports == ["Exported a.mp4"], "a job cancelled while waiting isn't news")
    }

    private func waitFor(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func aFailedExportSaysWhy() async throws {
        let fx = try await Fixture.make(movies: 1)
        defer { fx.cleanUp() }
        let queue = ExportJobs(services: fx.session.services)
        await queue.add(timeline: Timeline(name: "Empty"), project: fx.session.project, range: nil, settings: ExportSettings(),
                        to: fx.directory.appendingPathComponent("x.mp4"))
        await queue.waitUntilIdle()
        guard case .failed(let message) = queue.jobs.first?.state else { Issue.record("expected a failure"); return }
        #expect(message.contains("nothing to export"))
    }
}

@Suite struct ProjectTreeTests {
    func asset(_ name: String, kind: MediaKind = .video, seconds: Double = 1, bin: UUID? = nil, size: PixelSize = PixelSize(width: 320, height: 180)) -> MediaAsset {
        var a = MediaAsset(name: name, url: URL(fileURLWithPath: "/tmp/\(name)"), kind: kind,
                           info: MediaInfo(duration: MediaTime(seconds: seconds),
                                           video: kind == .audio ? nil : VideoStreamInfo(encodedSize: size, displaySize: size, frameRate: .fps25, codec: "avc1"),
                                           audio: kind == .image ? nil : AudioStreamInfo(sampleRate: 48_000, channelCount: 2, codec: "aac")))
        a.binID = bin
        return a
    }

    @Test func childrenSortingAndSearch() {
        let bin = Bin(name: "Selects")
        let inner = Bin(name: "Alt", parentID: bin.id)
        let assets = [asset("b roll", seconds: 3), asset("A cam", seconds: 1), asset("Zed", seconds: 2, bin: bin.id), asset("tone", kind: .audio)]
        let sequence = SequenceSummary(id: UUID(), name: "Cut 1", settings: TimelineSettings(), duration: MediaTime(seconds: 9))
        var tree = ProjectTree(assets: assets, bins: [bin, inner], sequences: [sequence])
        #expect(tree.children(of: nil).map(tree.name(of:)) == ["Selects", "A cam", "b roll", "Cut 1", "tone"], "bins first, then by name")
        #expect(tree.children(of: bin.id).map(tree.name(of:)) == ["Alt", "Zed"])
        tree = ProjectTree(assets: assets, bins: [bin, inner], sequences: [sequence], sortColumn: .duration, ascending: false)
        #expect(tree.children(of: nil).map(tree.name(of:)) == ["Selects", "Cut 1", "b roll", "A cam", "tone"])
        tree = ProjectTree(assets: assets, bins: [bin], sequences: [sequence], search: "ZE")
        #expect(tree.children(of: nil).map(tree.name(of:)) == ["Zed"], "search finds matches inside bins")
        #expect(tree.children(of: bin.id).isEmpty)
    }

    @Test func columnText() {
        let video = asset("Wide", size: PixelSize(width: 1920, height: 1080))
        let still = asset("Card", kind: .image)
        let sound = asset("Tone", kind: .audio)
        let tree = ProjectTree(assets: [video, still, sound], bins: [], sequences: [], offline: [sound.id])
        #expect(tree.text(for: .asset(video.id), column: .duration) == "00:00:01:00")
        #expect(tree.text(for: .asset(video.id), column: .frameRate) == "25 fps")
        #expect(tree.text(for: .asset(video.id), column: .size) == "1920 × 1080")
        #expect(tree.text(for: .asset(video.id), column: .codec) == "H.264")
        #expect(tree.text(for: .asset(video.id), column: .audio) == "48 kHz Stereo")
        #expect(tree.text(for: .asset(still.id), column: .duration) == "Still" && tree.text(for: .asset(still.id), column: .codec) == "Still image")
        #expect(tree.text(for: .asset(sound.id), column: .codec) == "Offline")
        #expect(ProjectTree.codecName("apch") == "ProRes 422 HQ" && ProjectTree.codecName("xyz1") == "xyz1")
    }

    @Test func mediaFilesFromFolders() throws {
        let root = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Day 1")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Cam B"), withIntermediateDirectories: true)
        let loose = try TestMedia.makeMovie(in: root, name: "loose", frameCount: 2, audio: false)
        _ = try TestMedia.makeMovie(in: folder, name: "a", frameCount: 2, audio: false)
        _ = try TestMedia.makeMovie(in: folder.appendingPathComponent("Cam B"), name: "b", frameCount: 2, audio: false)
        try Data("notes".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        let groups = MediaFiles.collect([loose, folder])
        #expect(groups.count == 2)
        #expect(groups[0].folder == nil && groups[0].files == [loose])
        #expect(groups[1].folder == "Day 1" && groups[1].files.map(\.lastPathComponent) == ["a.mp4", "b.mp4"])
    }
}

@Suite struct ClipGeometryTests {
    let frame = PixelSize(width: 1920, height: 1080)
    let source = PixelSize(width: 640, height: 360)

    @Test func cornersAndInverse() {
        let pose = ClipPose(position: CGPoint(x: 0.5, y: 0.5), scale: CGPoint(x: 3, y: 3))
        let corners = ClipGeometry.corners(pose: pose, source: source, frame: frame)
        #expect(corners[0] == CGPoint(x: 0, y: 0) && corners[2] == CGPoint(x: 1920, y: 1080))
        let rotated = ClipPose(position: CGPoint(x: 0.5, y: 0.5), scale: CGPoint(x: 1, y: 1), rotation: 90)
        // Clockwise: the top-left corner swings to the top-right of the centre.
        let p = ClipGeometry.framePoint(CGPoint(x: 0, y: 0), pose: rotated, source: source, frame: frame)
        #expect(abs(p.x - (960 + 180)) < 1e-6 && abs(p.y - (540 - 320)) < 1e-6)
        let back = ClipGeometry.sourcePoint(p, pose: rotated, source: source, frame: frame)!
        #expect(abs(back.x) < 1e-9 && abs(back.y) < 1e-9)
        let cropped = ClipPose(scale: CGPoint(x: 1, y: 1), crop: (0.25, 0, 0, 0))
        let croppedCorner = ClipGeometry.corners(pose: cropped, source: source, frame: frame)[0]
        #expect(croppedCorner == CGPoint(x: 800, y: 360), "\(croppedCorner)")
        #expect(ClipGeometry.sourcePoint(.zero, pose: ClipPose(scale: .zero), source: source, frame: frame) == nil)
    }

    @Test func hitTesting() {
        let pose = ClipPose(scale: CGPoint(x: 1, y: 1))
        #expect(ClipGeometry.hit(CGPoint(x: 960, y: 540), pose: pose, source: source, frame: frame, tolerance: 8) == .anchor)
        #expect(ClipGeometry.hit(CGPoint(x: 641, y: 361), pose: pose, source: source, frame: frame, tolerance: 8) == .corner(0))
        #expect(ClipGeometry.hit(CGPoint(x: 1280, y: 540), pose: pose, source: source, frame: frame, tolerance: 8) == .edge(1))
        #expect(ClipGeometry.hit(CGPoint(x: 800, y: 500), pose: pose, source: source, frame: frame, tolerance: 8) == .body)
        #expect(ClipGeometry.hit(CGPoint(x: 625, y: 345), pose: pose, source: source, frame: frame, tolerance: 8) == .rotate)
        #expect(ClipGeometry.hit(CGPoint(x: 100, y: 100), pose: pose, source: source, frame: frame, tolerance: 8) == nil)
    }

    @Test func drags() {
        let pose = ClipPose(scale: CGPoint(x: 1, y: 1))
        let moved = ClipGeometry.drag(.body, from: CGPoint(x: 900, y: 500), to: CGPoint(x: 1092, y: 608), pose: pose, source: source, frame: frame, proportional: false)
        #expect(abs(moved.position.x - 0.6) < 1e-9 && abs(moved.position.y - 0.6) < 1e-9)
        // Dragging the bottom-right corner from (1280, 720) to (1600, 720) doubles the width only.
        let wide = ClipGeometry.drag(.corner(2), from: CGPoint(x: 1280, y: 720), to: CGPoint(x: 1600, y: 720), pose: pose, source: source, frame: frame, proportional: false)
        #expect(abs(wide.scale.x - 2) < 1e-9 && abs(wide.scale.y - 1) < 1e-9)
        let even = ClipGeometry.drag(.corner(2), from: CGPoint(x: 1280, y: 720), to: CGPoint(x: 1600, y: 720), pose: pose, source: source, frame: frame, proportional: true)
        #expect(abs(even.scale.x - 2) < 1e-9 && abs(even.scale.y - 2) < 1e-9)
        let tall = ClipGeometry.drag(.edge(2), from: CGPoint(x: 960, y: 720), to: CGPoint(x: 960, y: 900), pose: pose, source: source, frame: frame, proportional: false)
        #expect(abs(tall.scale.y - 2) < 1e-9 && tall.scale.x == 1)
        let turned = ClipGeometry.drag(.rotate, from: CGPoint(x: 1300, y: 540), to: CGPoint(x: 960, y: 900), pose: pose, source: source, frame: frame, proportional: false)
        #expect(abs(turned.rotation - 90) < 1e-9)
        let snapped = ClipGeometry.drag(.rotate, from: CGPoint(x: 1300, y: 540), to: CGPoint(x: 1300, y: 640), pose: pose, source: source, frame: frame, proportional: true)
        #expect(snapped.rotation.truncatingRemainder(dividingBy: 15) == 0)
        // Moving the anchor keeps the picture in place.
        let anchored = ClipGeometry.drag(.anchor, from: CGPoint(x: 960, y: 540), to: CGPoint(x: 640, y: 360), pose: pose, source: source, frame: frame, proportional: false)
        #expect(anchored.anchor == CGPoint(x: 0, y: 0))
        let before = ClipGeometry.corners(pose: pose, source: source, frame: frame)
        let after = ClipGeometry.corners(pose: anchored, source: source, frame: frame)
        for (a, b) in zip(before, after) { #expect(abs(a.x - b.x) < 1e-6 && abs(a.y - b.y) < 1e-6) }
        let areas = ClipGeometry.safeAreas(frame: frame)
        #expect(areas.action == CGRect(x: 96, y: 54, width: 1728, height: 972) && areas.title.width == 1536)
    }

    @MainActor @Test func overlayDragWritesKeyframesWhenAnimated() {
        var timeline = Timeline(name: "T")
        var clip = Clip(name: "c", content: .solid(.black), start: .zero, duration: MediaTime(seconds: 2))
        clip.transform.position = AnimatedValue(.point(0.5, 0.5), keyframes: [Keyframe(time: .zero, value: .point(0.5, 0.5))])
        timeline.videoTracks[0].clips = [clip]
        let pose = ClipPose(position: CGPoint(x: 0.7, y: 0.5))
        MonitorOverlayView.apply(pose, changed: .body, to: clip.id, at: MediaTime(seconds: 1), in: &timeline)
        let position = timeline.clip(clip.id)!.transform.position
        #expect(position.keyframes.count == 2 && position.value(at: MediaTime(seconds: 1)) == .point(0.7, 0.5))
        MonitorOverlayView.apply(ClipPose(scale: CGPoint(x: 2, y: 2)), changed: .corner(0), to: clip.id, at: .zero, in: &timeline)
        #expect(timeline.clip(clip.id)!.transform.scale == .point(2, 2), "not animated: the constant changes")
    }
}

@MainActor @Suite(.serialized) struct DocumentTests {
    @Test func saveOpenAndDirtyState() async throws {
        let fx = try await Fixture.make(movies: 1)
        defer { fx.cleanUp() }
        #expect(fx.session.hasUnsavedChanges)
        let url = fx.directory.appendingPathComponent("Doc.kinema")
        try fx.session.save(to: url)
        #expect(!fx.session.hasUnsavedChanges && fx.session.fileURL == url)
        fx.commands.newBin()
        #expect(fx.session.hasUnsavedChanges)
        // Autosave goes inside the package and doesn't touch the saved project.
        let autosave = MainWindowController.autosaveURL(for: url)
        #expect(autosave == url.appendingPathComponent("Autosave"))
        try ProjectFile.write(fx.session.project, to: autosave)
        let saved = try ProjectFile.read(from: url), autosaved = try ProjectFile.read(from: autosave)
        #expect(saved.bins.isEmpty && autosaved.bins.count == 1)
        try fx.session.open(url)
        #expect(!fx.session.hasUnsavedChanges && fx.session.project.bins.isEmpty)
        #expect(MainWindowController.autosaveURL(for: nil).lastPathComponent == "Untitled.kinema")
    }
}

/// Holds a stand-in export open until the test opens it.
actor ExportGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
