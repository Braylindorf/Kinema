// OWNER: lead. The real decoder, compositor, colour effects, titles and engine drawing one timeline together.
import CoreGraphics
import Foundation
import ImageIO
import Testing
import KinemaCore
import KinemaEngine
import KinemaRender
import KinemaTestSupport

@Suite(.serialized) struct IntegratedPicture {
    let rate = FrameRate.fps30

    /// Saves a frame as a PNG when `KINEMA_INTEGRATION_PNGS` names a directory, for looking at.
    func save(_ frame: VideoFrame, _ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["KINEMA_INTEGRATION_PNGS"],
              let image = PixelBuffers.cgImage(from: frame.pixelBuffer) else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }

    @Test func gradedClipsATransitionATitleAndAShapeDrawTogether() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let size = PixelSize(width: 640, height: 360)
        let first = try await services.media.importAsset(at: try TestMedia.makeMovie(in: directory, name: "a", size: size, frameCount: 30))
        let second = try await services.media.importAsset(at: try TestMedia.makeMovie(in: directory, name: "b", size: size, frameCount: 30, codec: .hevc))
        var project = Project()
        project.assets = [first, second]
        var timeline = Timeline(matching: first, name: "Picture")
        #expect(timeline.settings.size == size)

        // V1: A (frames 0–23, desaturated) dissolving into B (from its frame 6).
        var a = Clip(asset: first, start: .zero)
        a.duration = rate.time(ofFrame: 24)
        var grade = try #require(VideoEffects.descriptor(for: "color.lumetri")).makeInstance()
        grade.params["saturation"] = .number(0)
        a.effects = [grade]
        var b = Clip(asset: second, start: rate.time(ofFrame: 24))
        b.sourceStart = rate.time(ofFrame: 6)
        b.duration = rate.time(ofFrame: 24)
        // V2: a title across everything. V3: a half-transparent, rotated red square at the bottom right.
        var titleLayer = TitleLayer.text("KINEMA")
        titleLayer.fontSize = 0.2
        titleLayer.isBold = true
        titleLayer.position = CurvePoint(x: 0.5, y: 0.6)
        let title = Clip(name: "Title", content: .title(TitleDocument(layers: [titleLayer])), start: .zero, duration: rate.time(ofFrame: 48))
        var square = Clip(name: "Square", content: .solid(RGBAColor(red: 1, green: 0, blue: 0)), start: .zero, duration: rate.time(ofFrame: 48))
        square.transform.scale = .point(0.15, 0.25)
        square.transform.position = .point(0.85, 0.8)
        square.transform.rotation = .number(20)
        square.transform.opacity = .number(0.5)
        timeline.place([PlacedClip(a, on: .video(0)), PlacedClip(b, on: .video(0)),
                        PlacedClip(title, on: .video(1)), PlacedClip(square, on: .video(2))], mode: .overwrite)
        #expect(timeline.addTransition(typeID: BuiltIn.crossDissolve, at: rate.time(ofFrame: 24), on: .video(0),
                                       duration: rate.time(ofFrame: 8)) != nil)
        project.timelines = [timeline]

        let engine = PlaybackEngine(services: services, usesAudioDevice: false)
        engine.setTimeline(timeline, project: project)
        func pixel(_ frame: VideoFrame, _ x: Int, _ y: Int) throws -> (r: Int, g: Int, b: Int) {
            let p = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: x, y: y))
            return (Int(p.r), Int(p.g), Int(p.b))
        }

        // The graded clip: the right frame, and grey where the source was coloured.
        let graded = try await engine.renderFrame(at: rate.time(ofFrame: 10))
        save(graded, "1-graded")
        #expect(graded.size == size)
        #expect(TestMedia.frameIndex(in: graded.pixelBuffer) == 10)
        let grey = try pixel(graded, 60, 160)
        #expect(abs(grey.r - grey.g) <= 3 && abs(grey.g - grey.b) <= 3, "the desaturated clip should be grey, got \(grey)")

        // The ungraded clip: the right source frame in its own colour.
        let plain = try await engine.renderFrame(at: rate.time(ofFrame: 40))
        save(plain, "3-plain")
        #expect(TestMedia.frameIndex(in: plain.pixelBuffer) == 22)
        let expected = TestMedia.color(forFrame: 22)
        let colour = try pixel(plain, 60, 160)
        #expect(abs(colour.r - Int(expected.red * 255)) <= 14 && abs(colour.g - Int(expected.green * 255)) <= 14
                && abs(colour.b - Int(expected.blue * 255)) <= 14, "expected about \(expected), got \(colour)")

        // Halfway through the dissolve: between the grey of A's frame 24 and the colour of B's frame 6.
        let mid = try await engine.renderFrame(at: rate.time(ofFrame: 24))
        save(mid, "2-dissolve")
        let to = TestMedia.color(forFrame: 6)
        let from = TestMedia.color(forFrame: 24)
        let fromGrey = 0.2126 * from.red + 0.7152 * from.green + 0.0722 * from.blue
        let blend = try pixel(mid, 60, 160)
        #expect(abs(blend.r - Int((fromGrey + to.red) / 2 * 255)) <= 16 && abs(blend.b - Int((fromGrey + to.blue) / 2 * 255)) <= 16,
                "the dissolve midpoint should be the average, got \(blend)")

        // The title is white text over the picture; the square tints the bottom right red.
        var white = 0
        for x in stride(from: 120, to: 520, by: 2) {
            let p = try pixel(plain, x, 216)
            if p.r > 235 && p.g > 235 && p.b > 235 { white += 1 }
        }
        #expect(white > 20, "the title should put white text across the middle (found \(white) white samples)")
        let tinted = try pixel(plain, 544, 288)
        #expect(tinted.r > colour.r + 30 && tinted.g < colour.g, "the red square should tint the picture, got \(tinted) over \(colour)")

        // Half resolution is the same picture at half the size.
        let half = try await engine.renderFrame(at: rate.time(ofFrame: 40), scale: 0.5)
        #expect(half.size == PixelSize(width: 320, height: 180))
        #expect(TestMedia.frameIndex(in: half.pixelBuffer) == 22)
    }
}
