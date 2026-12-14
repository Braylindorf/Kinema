// OWNER: App workstream (W7). Shared fixtures for the app's tests: a headless session (no sound device)
// with a few numbered test movies on a sequence.
import Foundation
import KinemaCore
import KinemaEngine
import KinemaTestSupport
@testable import KinemaUI

@MainActor
struct Fixture {
    let session: EditorSession
    let directory: URL
    let assets: [MediaAsset]
    var commands: SessionCommands { SessionCommands(session, transitionDuration: FrameRate.fps30.time(ofFrame: 10)) }
    /// The commands with their own clipboard.
    func commands(using clipboard: KinemaClipboard) -> SessionCommands {
        SessionCommands(session, transitionDuration: FrameRate.fps30.time(ofFrame: 10), clipboard: clipboard)
    }
    var timeline: Timeline { session.timeline! }

    /// `movies` one-second movies (30 frames, with sound), imported; with `placed`, laid end to end on
    /// V1/A1 of a 320×180 30 fps sequence.
    static func make(movies: Int = 3, placed: Bool = true) async throws -> Fixture {
        let directory = try TestMedia.makeTemporaryDirectory()
        let session = EditorSession(services: try EngineServices(), usesAudioDevice: false)
        var urls: [URL] = []
        for index in 0..<movies { urls.append(try TestMedia.makeMovie(in: directory, name: "m\(index)", frameCount: 30)) }
        // One fixture at a time imports and conforms: the stand-in media library reads files synchronously
        // on Swift's cooperative pool, and with every core's thread blocked in a reader at once (parallel
        // suites) the pool starves and the run never finishes. Conforming the sound here, before any engine
        // reads it in the background, also means no read is still running when the test deletes its files.
        await FixtureGate.shared.enter()
        let assets = await session.importMedia(urls)
        for asset in assets where asset.hasAudio { _ = try? await session.services.media.audio(for: asset, sampleRate: 48_000) }
        FixtureGate.shared.leave()
        if placed, !assets.isEmpty {
            session.addTimeline(Timeline(name: "Test", settings: TimelineSettings(size: PixelSize(width: 320, height: 180), frameRate: .fps30)))
            session.addToTimeline(assets.map(\.id), at: .zero)
            session.selectedClipIDs = []
        }
        return Fixture(session: session, directory: directory, assets: assets)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    /// Frame `n` at 30 fps.
    static func f(_ n: Int) -> MediaTime { FrameRate.fps30.time(ofFrame: n) }
}

/// Lets one fixture at a time touch media files (see `Fixture.make`).
@MainActor
final class FixtureGate {
    static let shared = FixtureGate()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}
