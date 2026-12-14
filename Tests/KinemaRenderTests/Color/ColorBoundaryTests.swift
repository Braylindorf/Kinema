import CoreVideo
import Foundation
import KinemaCore
import Testing

@testable import KinemaRender

@Suite struct ColorBoundaryTests {
    @Test func floatHeadroomSurvivesBetweenEffects() async throws {
        let gpu = try RenderDevice.shared()
        let src = try ColorFixture.frame { _, _ in .init(-0.125, 1.25, 0.5, 1) }
        let tex = try gpu.makeTexture(from: src)
        let gamma = try #require(VideoEffects.effect(for: "color.gamma"))
        let offset = try #require(VideoEffects.effect(for: "color.three-way"))
        let mixer = try #require(VideoEffects.effect(for: "color.channel-mixer"))
        let frame = try await gpu.renderFrame(size: src.size) { ctx in
            let squared = try gamma.render(tex, params: ["gamma": .number(0.5)], in: ctx)
            let lifted = try offset.render(squared, params: ["offsetLevel": .number(0.125)], in: ctx)
            return try mixer.render(lifted, params: ["greenGreen": .number(0.5)], in: ctx)
        }
        let v = try ColorFixture.pixel(frame)
        #expect(abs(v.x - 0.109375) < 1.0 / 255 && abs(v.y - 0.84375) < 1.0 / 255)
    }

    @Test func independentConcurrentScopesOnBGRAFrames() async throws {
        let scope = try ScopeRenderer()
        let size = PixelSize(width: 81, height: 65)
        let options = ScopeOptions(graticule: .none)
        let frames = try [0.25, 0.75].map { y in
            let buf = try PixelBuffers.make(size: size)
            PixelBuffers.draw(into: buf) { ctx in
                ctx.setFillColor(red: y, green: y, blue: y, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
            }
            return VideoFrame(pixelBuffer: buf, time: MediaTime(seconds: y))
        }
        _ = try await scope.render(.waveform, of: frames[0], size: size, options: options)
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for i in 0..<8 {
                let which = i % 2
                tasks.addTask {
                    let result = try await scope.render(.waveform, of: frames[which], size: size, options: options)
                    let row = which == 0 ? 48 : 16
                    #expect(result.time == frames[which].time)
                    #expect(try ColorFixture.pixel(result, 40, row).x > 0.7)
                    #expect(try ColorFixture.pixel(result, 40, 64 - row).x < 0.1)
                }
            }
            try await tasks.waitForAll()
        }
        await #expect(throws: KinemaError.self) {
            try await scope.render(.histogram, of: frames[0], size: .init(width: 0, height: 32))
        }
    }
}
