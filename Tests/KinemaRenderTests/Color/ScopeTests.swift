import Foundation
import PrismColorCore
import KinemaCore
import Testing

@testable import KinemaRender

@Suite struct ScopeTests {
    @Test func grayRampAndParade() async throws {
        let renderer = try ScopeRenderer()
        let size = PixelSize(width: 129, height: 129)
        let gray = try ColorFixture.frame(.init(width: 65, height: 37)) { _, _ in
            .init(0.5, 0.5, 0.5, 1)
        }
        let options = ScopeOptions(graticule: .none)
        let scope = try await renderer.render(.waveform, of: gray, size: size, options: options)
        #expect(try ColorFixture.pixel(scope, 64, 64).x > 0.7)
        #expect(try ColorFixture.pixel(scope, 64, 63).x < 0.1)
        let ramp = try ColorFixture.frame(size) { x, _ in
            .init(Float(x) / 128, Float(x) / 128, Float(x) / 128, 1)
        }
        let diagonal = try await renderer.render(.waveform, of: ramp, size: size, options: options)
        for x in stride(from: 0, through: 128, by: 16) {
            #expect(try ColorFixture.pixel(diagonal, x, 128 - x).x > 0.7)
        }
        let input = try ColorFixture.frame(size) { _, _ in .init(0.75, 0.25, 0.5, 1) }
        let parade = try await renderer.render(.rgbParade, of: input, size: size, options: options)
        #expect(try ColorFixture.pixel(parade, 21, 32).x > 0.8)
        #expect(try ColorFixture.pixel(parade, 64, 96).y > 0.8)
        #expect(try ColorFixture.pixel(parade, 107, 64).z > 0.8)
    }

    @Test func barsLandOnVectorTargetsAndHistogramCodes() async throws {
        let renderer = try ScopeRenderer()
        let size = PixelSize(width: 257, height: 257)
        let bars: [SIMD3<Float>] = [
            .init(1, 0, 0), .init(1, 1, 0), .init(0, 1, 0), .init(0, 1, 1), .init(0, 0, 1),
            .init(1, 0, 1),
        ]
        let frame = try ColorFixture.frame(.init(width: 192, height: 17)) { x, _ in
            .init(bars[x / 32] * 0.75, 1)
        }
        let vector = try await renderer.render(
            .vectorscope, of: frame, size: size, options: .init(graticule: .none))
        let reference = try VideoScopes.Vectorscope(size: 257, matrix: .bt709)
        for rgb in bars {
            let chroma = try #require(reference.chroma(for: .rgb(SIMD3<Double>(rgb) * 0.75)))
            let xy = try #require(reference.bin(for: chroma))
            #expect(try ColorFixture.pixel(vector, xy.x, xy.y).y > 0.9)
        }
        let hist = try await renderer.render(
            .histogram, of: frame, size: .init(width: 256, height: 80),
            options: .init(channels: .rgb, graticule: .none))
        #expect(try ColorFixture.pixel(hist, 191, 70).x > 0.25)
        #expect(try ColorFixture.pixel(hist, 64, 70).x < 0.1)
    }
}
