import AVFoundation
import CoreVideo
import Foundation
import KinemaCore
import KinemaEngine
import KinemaRender
import KinemaTestSupport
import Testing

@Suite(.serialized) struct DecodedExport {
    @Test func main10RoundTripPreservesRampPrecision() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let rampURL = try await ReferenceMedia.shortClip(in: directory, name: "ten-bit-ramp", ramp: true)
        let ramp = try await services.media.importAsset(at: rampURL)
        let timeline = Timeline(previewing: ramp)
        var project = Project()
        project.assets = [ramp]
        project.timelines = [timeline]
        let output = directory.appending(path: "main10.mov")
        try await Exporter.export(timeline: timeline, project: project,
                                  settings: ExportSettings(container: .mov, videoCodec: .hevc10, videoBitRate: 8_000_000),
                                  to: output, services: services)
        let encoded = try await services.media.importAsset(at: output)
        let decoded = try await services.media.frame(for: encoded, at: .zero, access: .exact)
        try #require(decoded.pixelFormat == PixelFormats.yuv10)
        let buffer = decoded.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let storage = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let line = storage.advanced(by: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * (decoded.size.height / 2))
            .assumingMemoryBound(to: UInt16.self)
        let levels = Set((0..<decoded.size.width).map { line[$0] >> 6 })
        #expect(levels.count > 256, "Decoded Main10 ramp had \(levels.count) luma levels.")
        #expect((levels.min() ?? 1023) <= 70 && (levels.max() ?? 0) >= 930)
        #expect(encoded.hasAudio)
    }

    @Test func proResAlphaAndFractionalRateRoundTrip() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let movie = try TestMedia.makeMovie(in: directory, frameRate: .fps23_976, frameCount: 24)
        let asset = try await services.media.importAsset(at: movie)
        var timeline = Timeline(previewing: asset)
        timeline.settings.frameRate = .fps23_976
        let fractionalDuration = FrameRate.fps23_976.time(ofFrame: 24)
        timeline.videoTracks[0].clips[0].duration = fractionalDuration
        timeline.audioTracks[0].clips[0].duration = fractionalDuration
        timeline.videoTracks[0].clips[0].transform.scale = .point(0.6, 0.6)
        timeline.videoTracks[0].clips[0].transform.opacity = .number(0.5)
        var project = Project()
        project.assets = [asset]
        project.timelines = [timeline]
        #expect(timeline.frameRate == .fps23_976)
        let output = directory.appending(path: "alpha.mov")
        try await Exporter.export(timeline: timeline, project: project,
                                  settings: ExportSettings(container: .mov, videoCodec: .proRes4444, frameRate: .fps30),
                                  to: output, services: services)
        let decoded = try await services.media.importAsset(at: output)
        #expect(decoded.hasAudio && decoded.info.video?.frameRate == .fps30)
        let frame = try await services.media.frame(for: decoded, at: .zero, access: .exact)
        try #require(frame.pixelFormat == PixelFormats.rgba16Float)
        CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(frame.pixelBuffer))
        let stride = CVPixelBufferGetBytesPerRow(frame.pixelBuffer)
        func alpha(x: Int, y: Int) -> Float {
            Float(base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)[x * 4 + 3])
        }
        #expect(alpha(x: 5, y: 5) < 0.015)
        #expect(abs(alpha(x: frame.size.width / 2, y: frame.size.height / 2) - 0.5) <= 0.02)
        #expect(abs(decoded.info.duration.seconds - timeline.duration.seconds) <= FrameRate.fps30.frameDuration.seconds + 0.001)
        let read = try await ExportInspection.inspect(output, format: PixelFormats.bgra8)
        #expect(read.frames == 31)
        #expect(read.maximumBoundaryDeltaMS <= 1000 / 30)

        let nativeRate = directory.appending(path: "fractional.mp4")
        try await Exporter.export(timeline: timeline, project: project, settings: ExportSettings(),
                                  to: nativeRate, services: services)
        let fractional = try await ExportInspection.inspect(nativeRate, format: PixelFormats.yuv8)
        #expect(fractional.frames == 24)
        #expect(abs(fractional.lastPTS - FrameRate.fps23_976.time(ofFrame: 23).seconds) < 1e-5)
        #expect(abs(fractional.duration - fractionalDuration.seconds) < 0.001)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_LONG_EXPORT"] == "1"))
    func fiveMinuteMovieFinishesWithAllPictureAndSound() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let size = PixelSize(width: 160, height: 90)
        let movie = try TestMedia.makeMovie(in: directory, size: size, frameCount: 150)
        let asset = try await services.media.importAsset(at: movie)
        var timeline = Timeline(previewing: asset)
        timeline.videoTracks[0].clips = []
        timeline.audioTracks[0].clips = []
        let placements = (0..<60).flatMap { i -> [PlacedClip] in
            var picture = Clip(asset: asset, start: FrameRate.fps30.time(ofFrame: i * 150))
            picture.duration = FrameRate.fps30.time(ofFrame: 150)
            var sound = picture
            sound.id = UUID()
            return [PlacedClip(picture, on: .video(0)), PlacedClip(sound, on: .audio(0))]
        }
        timeline.place(placements, mode: .overwrite)
        var project = Project()
        project.assets = [asset]
        project.timelines = [timeline]
        let output = directory.appending(path: "five-minutes.mp4")
        let start = ContinuousClock.now
        try await Exporter.export(timeline: timeline, project: project, settings: ExportSettings(),
                                  to: output, services: services)
        let elapsed = start.duration(to: .now)
        let read = try await ExportInspection.inspect(output, format: PixelFormats.yuv8)
        #expect(read.frames == 9000)
        #expect(abs(read.duration - 300) <= 1.0 / 30)
        #expect(read.maximumBoundaryDeltaMS <= 1000 / 30)
        print("Five-minute H.264/AAC round trip: \(elapsed) export, \(read.frames) frames, \(read.maximumBoundaryDeltaMS) ms A/V boundary difference.")
    }
}

/// Verifies the output stream is readable all the way through and reports its A/V boundaries.
struct ExportInspection {
    let duration: Double
    let frames: Int
    let frameRate: Double
    let firstPTS: Double
    let lastPTS: Double
    let maximumBoundaryDeltaMS: Double

    static func inspect(_ output: URL, format: OSType) async throws -> Self {
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let videoRange = try await video.load(.timeRange)
        let audioRange = try await audio.load(.timeRange)
        let videoRate = try await video.load(.nominalFrameRate)
        let decoded = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
        frames.alwaysCopiesSampleData = false
        decoded.add(frames)
        try #require(decoded.startReading())
        var count = 0
        var first = Double.infinity
        var last = -Double.infinity
        while let sample = frames.copyNextSampleBuffer() {
            try #require(sample.imageBuffer != nil)
            let pts = sample.presentationTimeStamp.seconds
            first = min(first, pts)
            last = max(last, pts)
            count += 1
        }
        try #require(decoded.status == .completed, "\(String(describing: decoded.error))")
        return Self(duration: duration, frames: count, frameRate: Double(videoRate), firstPTS: first, lastPTS: last,
                    maximumBoundaryDeltaMS: 1000 * max(abs((audioRange.start - videoRange.start).seconds),
                                                       abs((audioRange.end - videoRange.end).seconds)))
    }
}
