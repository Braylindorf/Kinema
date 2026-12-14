import Foundation
import KinemaCore
import KinemaRender
import Testing
@testable import KinemaEngine

struct RenderedFrameCacheTests {
    @Test func identicalPictureCanReuseAnIOSurfaceAtADifferentTimelineTime() throws {
        let size = PixelSize(width: 32, height: 16)
        let first = MediaTime.zero
        let second = FrameRate.fps30.frameDuration
        let project = Project()
        var layer = CompositionLayer(clipID: UUID(), source: .solid(.white), sourceSize: size)
        func query(_ time: MediaTime, layer: CompositionLayer, scale: Double = 1) -> FramePipeline.Request {
            .init(.init(time: time, size: size, items: [.layer(layer)]), project: project, options: RenderOptions(scale: scale))
        }
        var cache = RenderedFrameCache()
        let buffer = try PixelBuffers.make(size: size)
        cache.insert(VideoFrame(pixelBuffer: buffer, time: first), for: query(first, layer: layer))
        let cached = cache.frame(for: query(second, layer: layer))
        let reuse = try #require(cached)
        #expect(reuse.pixelBuffer === buffer)
        #expect(reuse.time == second)
        #expect(cache.frame(for: query(second, layer: layer, scale: 0.5)) == nil)

        layer.effects = [ResolvedEffect(instanceID: UUID(), typeID: "stylize.grain", params: [:])]
        cache.insert(VideoFrame(pixelBuffer: buffer, time: first), for: query(first, layer: layer))
        #expect(cache.frame(for: query(first, layer: layer)) != nil)
        #expect(cache.frame(for: query(second, layer: layer)) == nil)
    }
}
