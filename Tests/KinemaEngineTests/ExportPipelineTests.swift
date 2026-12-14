@preconcurrency import AVFoundation
import Foundation
import ImageIO
import KinemaCore
import KinemaMedia
import KinemaTestSupport
import Testing
@testable import KinemaEngine

final class CollectingExportSink: ExportSink, Sendable {
    let times = EngineBox<[MediaTime]>([])
    let samples = EngineBox(0)
    let finished = EngineBox(false)

    func append(_ frame: VideoFrame, at time: MediaTime) async throws { times.withValue { $0.append(time) } }
    func append(audio channels: [[Float]]) async throws { samples.withValue { $0 += channels.first?.count ?? 0 } }
    func finish() async throws { finished.withValue { $0 = true } }
    func cancel() {}
}

@Suite(.serialized) struct ExportPipelineTests {
    @Test func exportResamplesSpeedChangesAndCarriesTransitionHandlesAndPrecision() async throws {
        let h = try EngineHarness(count: 12)
        var timeline = h.timeline
        timeline.split(at: h.time(6))
        timeline.videoTracks[0].clips[1].speed = 2
        timeline.videoTracks[0].transitions = [
            ClipTransition(typeID: BuiltIn.crossDissolve, cut: h.time(6),
                           range: TimeRange(start: h.time(5), end: h.time(7)))
        ]
        var project = h.project
        project.assets[0].proxyURL = URL(filePath: "/invalid-proxy")
        timeline.inPoint = h.time(4)
        timeline.outPoint = h.time(9)
        let size = PixelSize(width: 64, height: 64)
        let settings = ExportSettings(container: .mov, videoCodec: .proRes4444, size: size, frameRate: .fps60)
        let plan = try ExportPlan(timeline: timeline, project: project, range: nil, settings: settings)
        let sink = CollectingExportSink()
        try await Exporter.run(plan, pipeline: FramePipeline(media: h.frames, renderer: h.frames),
                               sink: sink, media: h.engine.services.media, context: WorkContext())
        #expect(sink.finished.snapshot)
        let offsets = (0..<10).map { FrameRate.fps60.time(ofFrame: $0) }
        #expect(sink.times.snapshot == offsets)
        #expect(sink.samples.snapshot == 8_000)
        let composites = h.frames.composites.snapshot
        #expect(composites.map { timeline.frameRate.frameIndex(at: $0.0.time) } == [4, 5, 5, 6, 6, 7, 7, 8, 8, 9])
        #expect(composites.allSatisfy { $0.0.size == size && $0.1.highPrecision })
        let backing = try #require(composites[3].0.items.first)
        guard case .layer(let layer) = backing, case .nested(let inner) = layer.source else {
            Issue.record("Expected the sequence picture to be fitted inside the requested canvas.")
            return
        }
        #expect(layer.geometry.scaleX == layer.geometry.scaleY)
        #expect(composites[3].0.background == .clear && inner.background == .clear)
        guard let transition = inner.items.first, case .transition(let fade) = transition else {
            Issue.record("Expected both sides of a cross dissolve in the fitted composition.")
            return
        }
        #expect(fade.progress == 0.5)
        #expect(fade.from != nil && fade.to != nil)
        let reads = h.frames.calls.snapshot
        #expect(reads.allSatisfy { $0.access == .exact && $0.proxyURL == nil })
        #expect(reads.contains { $0.time == h.time(10) })
        #expect(!reads.contains { $0.time == h.time(9) })
    }

    @Test func contextCancellationAfterFirstWriteCleansPartialAndPreservesPreviousFile() async throws {
        let h = try EngineHarness(count: 60)
        let folder = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("export.mp4")
        let original = Data("previous export".utf8)
        try original.write(to: url)
        let cancelled = EngineBox(false)
        let context = WorkContext(progress: { fraction in
            if fraction > 0 { cancelled.withValue { $0 = true } }
        }, isCancelled: { cancelled.snapshot })
        await #expect(throws: CancellationError.self) {
            try await Exporter.write(timeline: h.timeline, project: h.project, range: nil,
                                     settings: ExportSettings(includeAudio: false), to: url,
                                     pipeline: FramePipeline(media: h.frames, renderer: h.frames),
                                     media: h.engine.services.media, context: context)
        }
        #expect(cancelled.snapshot)
        #expect(try Data(contentsOf: url) == original)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(leftovers == ["export.mp4"], "the folder holds \(leftovers)")
    }

    @Test func wavAndAACExportAudioOnlyAndWAVMatchesTheSampleRange() async throws {
        let folder = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let services = try EngineServices()
        let tone = try TestMedia.makeTone(in: folder, seconds: 1)
        let asset = try await services.media.importAsset(at: tone)
        let timeline = Timeline(previewing: asset)
        var project = Project()
        project.assets = [asset]
        let range = TimeRange(start: MediaTime(sample: 123, sampleRate: 48_000),
                              end: MediaTime(sample: 23_456, sampleRate: 48_000))
        for ext in ["wav", "m4a"] {
            let preset = try #require(ExportPreset.builtIn.first { $0.filenameExtension == ext })
            let url = folder.appendingPathComponent("export").appendingPathExtension(ext)
            try await Exporter.export(timeline: timeline, project: project, range: range, settings: preset.settings,
                                      to: url, services: services)
            if ext == "wav" {
                let file = try AVAudioFile(forReading: url)
                #expect(file.length == 23_333)
                #expect(file.fileFormat.sampleRate == 48_000)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512))
                try file.read(into: buffer)
                let samples = UnsafeBufferPointer(start: buffer.floatChannelData?[0], count: Int(buffer.frameLength))
                #expect(samples.contains { abs($0) > 0.1 })
            } else {
                let result = try await services.media.importAsset(at: url)
                #expect(result.hasAudio && !result.hasVideo)
            }
        }
    }

    @Test func videoOnlyExportWritesNearestNumberedFramesAtTheNewRate() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let source = try TestMedia.makeMovie(in: directory, size: EngineHarness.size, frameCount: 3, audio: false)
        let asset = try await services.media.importAsset(at: source)
        let timeline = Timeline(previewing: asset)
        var project = Project()
        project.assets = [asset]
        let url = directory.appendingPathComponent("video-only.mp4")
        let settings = ExportSettings(frameRate: .fps60, includeAudio: false)
        try await Exporter.export(timeline: timeline, project: project, settings: settings, to: url, services: services)
        let exported = try await services.media.importAsset(at: url)
        #expect(exported.info.video?.frameRate == .fps60)
        #expect(!exported.hasAudio)
        for (index, expected) in [0, 1, 1, 2, 2, 2].enumerated() {
            let frame = try await services.media.frame(for: exported, at: FrameRate.fps60.time(ofFrame: index), access: .exact)
            #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(frame)) == expected)
        }
    }

    @Test func stillExportUsesRequestedFormatsAndLeavesThePlayheadAlone() async throws {
        let h = try EngineHarness()
        let folder = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        h.engine.setTimeline(h.timeline, project: h.project)
        h.engine.seek(to: h.time(3))
        for format in StillExportFormat.allCases {
            let url = folder.appendingPathComponent("still").appendingPathExtension(format.rawValue)
            try await h.engine.exportStill(at: h.time(5), to: url, format: format)
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == EngineHarness.size.width && image.height == EngineHarness.size.height)
            #expect(h.engine.currentTime == h.time(3))
        }
        #expect(h.frames.calls.snapshot.contains { $0.time == h.time(5) && $0.access == .exact })
    }

    @Test func oneFrameAndEmptyRangesHaveExplicitOutcomes() async throws {
        let h = try EngineHarness(count: 1)
        let oneTick = TimeRange(start: .zero, duration: MediaTime(ticks: 1))
        let plan = try ExportPlan(timeline: h.timeline, project: h.project, range: oneTick, settings: ExportSettings())
        #expect(plan.frameCount == 1)
        #expect(!plan.settings.includeAudio)
        #expect(throws: KinemaError.self) {
            try ExportPlan(timeline: h.timeline, project: h.project, range: .zero, settings: ExportSettings())
        }
        #expect(throws: KinemaError.self) {
            try ExportPlan(timeline: h.timeline, project: h.project, range: nil,
                           settings: ExportSettings(size: PixelSize(width: 63, height: 31)))
        }
    }
}
