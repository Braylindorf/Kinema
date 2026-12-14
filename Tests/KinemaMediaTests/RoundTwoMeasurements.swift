import CoreVideo
import Foundation
import KinemaCore
import KinemaTestSupport
import Testing
@testable import KinemaMedia

@Suite(.serialized) struct RoundTwoMeasurements {
    // Deterministic moving, textured tiles. Reuse eight surfaces to exclude generation from encode time.
    private func texture(_ phase: Int, _ size: PixelSize) throws -> VideoFrame {
        let pixel = try TestMedia.makeFrame(index: phase, size: size)
        CVPixelBufferLockBaseAddress(pixel, [])
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(pixel))
        for y in 0..<size.height {
            let row = (base + y * CVPixelBufferGetBytesPerRow(pixel)).assumingMemoryBound(to: UInt32.self)
            for x in 0..<size.width {
                let u = x + phase * 3
                let detail = UInt32((u ^ y ^ (u * y >> 6)) & 255)
                row[x] = 0xff000000 | detail << 16 | UInt32((u ^ y) & 255) << 8 | detail
            }
        }
        return VideoFrame(pixelBuffer: pixel, time: .zero)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_A3_BENCH"] == "1"))
    func detailedFootage() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for size in [PixelSize.hd1080, .uhd4K] {
            let surfaces = try (0..<8).map { try texture($0, size) }
            for codec in VideoCodec.allCases {
                let url = dir.appending(path: "fixture.mov")
                let n = [.h264, .hevc].contains(codec) ? 360 : 60
                let start = ProcessInfo.processInfo.systemUptime
                let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: codec, includeAudio: false), size: size, frameRate: .fps30)
                for i in 0..<n { try await writer.append(surfaces[i % surfaces.count], at: FrameRate.fps30.time(ofFrame: i)) }
                try await writer.finish()
                let fps = Double(n) / (ProcessInfo.processInfo.systemUptime - start)
                print("A3 encode \(size.height) \(codec.rawValue) \(fps)")
                if n == 360 {
                    let library = MediaLibrary(cacheDirectory: dir)
                    let asset = try await library.importAsset(at: url)
                    var random: UInt64 = 2147
                    var seeks: [Double] = []
                    for _ in 0..<100 {
                        random = random &* 6364136223846793005 &+ 1
                        let t = FrameRate.fps30.time(ofFrame: Int(random >> 32) % n)
                        let start = ProcessInfo.processInfo.systemUptime
                        _ = try await library.frame(for: asset, at: t, access: .exact)
                        seeks.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
                    }
                    library.forget(assetID: asset.id)
                    var scrubs: [Double] = []
                    for i in 0..<100 {
                        let t = FrameRate.fps30.time(ofFrame: (71 * i + 59) % n)
                        let start = ProcessInfo.processInfo.systemUptime
                        _ = try await library.frame(for: asset, at: t, access: .scrub)
                        scrubs.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
                    }
                    print("A3 scrub", size.height, codec.rawValue, "cold", scrubs[0], "worst", scrubs.max() ?? 0)
                    if size == .uhd4K {
                        for height in [2160, 540] {
                            library.forget(assetID: asset.id)
                            let begin = ProcessInfo.processInfo.systemUptime
                            for i in 0..<120 {
                                let frame = try await library.frame(for: asset, at: FrameRate.fps30.time(ofFrame: i), access: .exact, maxPixelHeight: height)
                                #expect(frame.size.height == height)
                            }
                            print("A3 decode", codec.rawValue, height, 120 / (ProcessInfo.processInfo.systemUptime - begin), "fps")
                        }
                    }
                    seeks.sort()
                    print("A3 seek \(size.height) \(codec.rawValue) \(seeks[50]) \(seeks[99])")
                }
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}

extension RoundTwoMeasurements {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_A3_BENCH"] == "1"))
    func mixedWriterThroughput() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let frame = try texture(0, .hd1080)
        let sound = [Float](repeating: 0.125, count: 1600)
        let start = ProcessInfo.processInfo.systemUptime
        let writer = try MovieWriter(url: directory.appending(path: "mix.mov"), settings: ExportSettings(container: .mov, videoCodec: .h264), size: .hd1080, frameRate: .fps30)
        for i in 0..<300 {
            try await writer.append(frame, at: FrameRate.fps30.time(ofFrame: i))
            try await writer.append(audio: [sound, sound])
        }
        try await writer.finish()
        print("A3 mux 1080p H264 fps", 300 / (ProcessInfo.processInfo.systemUptime - start))
    }
}

extension RoundTwoMeasurements {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_A3_HOUR"] == "1"))
    func oneHourSound() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "one-hour.mov")
        let size = PixelSize(width: 96, height: 64)
        let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: .h264, audioCodec: .pcm16),
                                     size: size, frameRate: .fps30, audioSampleRate: 16000, audioChannelCount: 1)
        let frame = VideoFrame(pixelBuffer: try TestMedia.makeFrame(index: 1, size: size), time: .zero)
        let block = (0..<16000).map { Float(0.25 * sin(Double($0) * 2 * .pi * 440 / 16000)) }
        try await writer.append(frame, at: .zero)
        for second in 0..<3600 {
            if second % 60 == 0, second > 0 { try await writer.append(frame, at: MediaTime(seconds: Double(second))) }
            try await writer.append(audio: [block])
        }
        try await writer.finish()
        for progressive in [true, false] {
            let library = MediaLibrary(cacheDirectory: dir.appending(path: UUID().uuidString))
            let start = ProcessInfo.processInfo.systemUptime
            let asset = try await library.importAsset(at: url)
            let first = try await library.audio(for: asset, sampleRate: 48000, progressive: progressive)
            var pcm = [Float](repeating: 0, count: 1024)
            pcm.withUnsafeMutableBufferPointer { first.read(channel: 0, from: 0, count: $0.count, into: $0.baseAddress!) }
            #expect(pcm.max() ?? 0 > 0.2)
            print("A3 hour import to readable tone", progressive, ProcessInfo.processInfo.systemUptime - start, "seconds")
            let complete = try await library.audio(for: asset, sampleRate: 48000)
            pcm.withUnsafeMutableBufferPointer { complete.read(channel: 0, from: 3599 * 48000, count: $0.count, into: $0.baseAddress!) }
            #expect(pcm.max() ?? 0 > 0.2)
            print("A3 hour complete", ProcessInfo.processInfo.systemUptime - start, "seconds")
        }
    }
}
