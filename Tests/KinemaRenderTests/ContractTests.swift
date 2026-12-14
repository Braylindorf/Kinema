// OWNER: lead (contract). These pin the meaning of the Render contract; keep them passing.
import CoreVideo
import Foundation
import Testing
import KinemaCore
import KinemaTestSupport
@testable import KinemaRender

@Suite struct RenderContract {
    func solid(_ color: RGBAColor, size: PixelSize = PixelSize(width: 64, height: 36)) throws -> VideoFrame {
        let buffer = try PixelBuffers.make(size: size)
        PixelBuffers.draw(into: buffer) { context in
            context.setFillColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        return VideoFrame(pixelBuffer: buffer, time: .zero)
    }

    func close(_ a: UInt8, _ b: Int, tolerance: Int = 3) -> Bool { abs(Int(a) - b) <= tolerance }

    @Test func anEffectRunsOnTheGPUAndReadsBack() async throws {
        let device = try RenderDevice.shared()
        let input = try device.makeTexture(from: try solid(RGBAColor(red: 1, green: 0.5, blue: 0)))
        let effect = try #require(VideoEffects.effect(for: "stylize.invert"))
        #expect(effect.isIdentity(["amount": .number(0)]) && !effect.isIdentity([:]))
        let frame = try await device.renderFrame(size: PixelSize(width: 64, height: 36)) { context in
            try effect.render(input, params: ["amount": .number(100)], in: context)
        }
        let pixel = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: 10, y: 10))
        #expect(close(pixel.r, 0) && close(pixel.g, 127) && close(pixel.b, 255) && pixel.a == 255, "got \(pixel)")
    }

    @Test func aTransitionBlendsTwoFrames() async throws {
        let device = try RenderDevice.shared()
        let from = try device.makeTexture(from: try solid(.black))
        let to = try device.makeTexture(from: try solid(.white))
        let dissolve = try #require(VideoTransitions.transition(for: BuiltIn.crossDissolve))
        let frame = try await device.renderFrame(size: PixelSize(width: 64, height: 36)) { context in
            try dissolve.render(from: from, to: to, progress: 0.25, params: [:], in: context)
        }
        let pixel = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: 30, y: 20))
        #expect(close(pixel.r, 64) && close(pixel.g, 64) && close(pixel.b, 64), "got \(pixel)")
    }

    @Test func theCompositorPlacesLayersWhereTheGeometrySays() async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 200, height: 100)
        // A red solid over black, scaled to half size and moved to the right half of the frame.
        var geometry = LayerGeometry()
        geometry.scaleX = 0.5
        geometry.scaleY = 0.5
        geometry.positionX = 0.75
        let layer = CompositionLayer(clipID: UUID(), source: .solid(RGBAColor(red: 1, green: 0, blue: 0)), sourceSize: size, geometry: geometry)
        let composition = FrameComposition(time: MediaTime(seconds: 2), size: size, items: [.layer(layer)])
        let frame = try await compositor.render(composition, sources: SourceFrames())
        #expect(frame.size == size && frame.time == MediaTime(seconds: 2))
        let inside = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: 150, y: 50))
        let outside = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: 50, y: 50))
        let above = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: 150, y: 10))
        #expect(close(inside.r, 255) && close(inside.g, 0))
        #expect(close(outside.r, 0) && close(above.r, 0))

        // Half resolution renders the same picture at half the size.
        let half = try await compositor.render(composition, sources: SourceFrames(), options: RenderOptions(scale: 0.5))
        #expect(half.size == PixelSize(width: 100, height: 50))
        let halfInside = try #require(PixelBuffers.pixel(in: half.pixelBuffer, x: 75, y: 25))
        #expect(close(halfInside.r, 255))
    }

    @Test func mediaLayersDrawUprightFromTheirSourceFrames() async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 320, height: 180)
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let source = VideoFrame(pixelBuffer: try TestMedia.makeFrame(index: 37, size: size), time: .zero)
        let composition = FrameComposition(time: .zero, size: size,
                                           items: [.layer(CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size))])
        let frame = try await compositor.render(composition, sources: SourceFrames([request: source]))
        // The frame number is drawn along the top: reading it back proves the picture isn't flipped.
        #expect(TestMedia.frameIndex(in: frame.pixelBuffer) == 37)
    }
}
