// OWNER: lead. Whole workflows through the public API of every module.
import Foundation
import Testing
import KinemaCore
import KinemaEngine
import KinemaTestSupport
import KinemaUI

@MainActor @Suite(.serialized) struct Workflows {
    @Test func importArrangeAndExportThroughTheSession() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = EditorSession(services: try EngineServices(), usesAudioDevice: false)
        let assets = await session.importMedia([try TestMedia.makeMovie(in: directory, name: "a", frameCount: 12),
                                                try TestMedia.makeMovie(in: directory, name: "b", frameCount: 12)])
        #expect(assets.count == 2)
        session.addToTimeline(assets.map(\.id), at: .zero)
        #expect(session.timeline?.duration == FrameRate.fps30.time(ofFrame: 24))

        let url = directory.appendingPathComponent("out.mp4")
        try await session.export(to: url, settings: ExportSettings())
        let exported = try await session.services.media.importAsset(at: url)
        #expect(abs(exported.info.duration.seconds - 24.0 / 30) < 0.06)
        // Frame 12 of the export is the second movie's frame 0.
        let frame = try await session.services.media.frame(for: exported, at: FrameRate.fps30.time(ofFrame: 13), access: .exact)
        #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(frame)) == 1)
    }
}
