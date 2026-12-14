// OWNER: lead (contract). These pin the meaning of the Media contract; keep them passing.
import Foundation
import Testing
import KinemaCore
import KinemaTestSupport
@testable import KinemaMedia

@Suite struct MediaContract {
    @Test func importReadsWhatAMovieContains() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try TestMedia.makeMovie(in: directory, size: PixelSize(width: 320, height: 180), frameRate: .fps30, frameCount: 45)
        let asset = try await MediaLibrary().importAsset(at: url)
        #expect(asset.kind == .video)
        #expect(asset.info.video?.displaySize == PixelSize(width: 320, height: 180))
        #expect(asset.info.video?.frameRate == .fps30)
        #expect(abs(asset.info.duration.seconds - 1.5) < 0.05)
        #expect(asset.info.audio?.channelCount == 2)
    }

    @Test func exactFramesAreTheFramesAskedFor() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary()
        let asset = try await library.importAsset(at: try TestMedia.makeMovie(in: directory, frameCount: 40, audio: false))
        // Out of order on purpose: random access must be exact, including backward and mid-GOP.
        for index in [0, 17, 3, 39, 22, 21] {
            let frame = try await library.frame(for: asset, at: FrameRate.fps30.time(ofFrame: index), access: .exact)
            let bgra = try ContractSupport.bgra(frame)
            #expect(TestMedia.frameIndex(in: bgra) == index, "frame \(index)")
        }
    }

    @Test func stillsAndSound() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary()
        let still = try await library.importAsset(at: try TestMedia.makeStill(in: directory, size: PixelSize(width: 400, height: 300)))
        #expect(still.kind == .image && still.info.video?.displaySize == PixelSize(width: 400, height: 300))
        #expect(try await library.frame(for: still, at: MediaTime(seconds: 3), access: .exact).size == PixelSize(width: 400, height: 300))

        let tone = try await library.importAsset(at: try TestMedia.makeTone(in: directory, seconds: 1, sampleRate: 44_100, amplitude: 0.5))
        #expect(tone.kind == .audio)
        let source = try await library.audio(for: tone, sampleRate: 48_000)
        #expect(source.sampleRate == 48_000 && source.channelCount == 2)
        #expect(abs(source.frameCount - 48_000) < 480)
        var samples = [Float](repeating: 0, count: 4800)
        samples.withUnsafeMutableBufferPointer { source.read(channel: 0, from: 12_000, count: 4800, into: $0.baseAddress!) }
        let peak = samples.map(abs).max() ?? 0
        #expect(abs(peak - 0.5) < 0.03)
        let waveform = await library.waveform(for: tone, range: TimeRange(start: .zero, duration: MediaTime(seconds: 1)), columns: 50)
        #expect(waveform.count == 2 && waveform[0].count == 50)
    }

    @Test func projectFilesRoundTrip() throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = Project(name: "Saved")
        project.timelines = [Timeline(name: "Sequence 1")]
        let url = directory.appendingPathComponent("Saved.kinema")
        try ProjectFile.write(project, to: url)
        #expect(try ProjectFile.read(from: url) == project)
    }
}
