import Foundation
import KinemaCore
import Metal
import Testing
@testable import KinemaRender

@Suite struct EffectLibraryTests {
    @Test func effectsCompileAndChangeTheirFixture() async throws {
        let compositor = try Compositor()
        try await compositor.warmUp()
        let device = try RenderDevice.shared()
        let fixture = try RenderFixtures.pattern()
        let picture = try device.makeTexture(from: fixture)
        let reference = try RenderFixtures.bytes(fixture)
        let identities: [String: [String: ParamValue]] = [
            "distort.crop": [:], "distort.flip": ["horizontal": .bool(false), "vertical": .bool(false)],
            "distort.cornerpin": [:], "distort.lens": ["amount": .number(0)], "distort.wave": ["amount": .number(0)],
            "distort.twirl": ["angle": .number(0)], "distort.spherize": ["radius": .number(0)],
            "distort.offset": [:], "distort.transform": [:],
        ]
        let nonDefault: [String: [String: ParamValue]] = [
            "distort.crop": ["left": .number(25), "feather": .number(8)],
            "distort.cornerpin": ["topRight": .point(0.7, 0.12)],
            "distort.offset": ["center": .point(0.8, 0.4)],
            "distort.transform": ["angle": .number(27), "skew": .number(12)],
            "generate.safemargins": ["color": .color(.white)],
        ]
        for effect in StandardEffects.all where effect.descriptor.id != "matte.track" {
            let id = effect.descriptor.id
            let disabled = identities[id] ?? (effect is BlurEffect ? ["radius": .number(0)] : ["amount": .number(0)])
            let alwaysActive = id == "distort.mirror"
            if !alwaysActive {
                #expect(effect.isIdentity(disabled), "\(id)")
                let untouched = try await device.renderFrame(size: fixture.size) {
                    let result = try effect.render(picture, params: disabled, in: $0)
                    #expect(result === picture, "\(id)")
                    return result
                }
                #expect(try RenderFixtures.bytes(untouched) == reference, "\(id)")
            }
            let result = try await device.renderFrame(size: fixture.size, time: MediaTime(seconds: 3)) {
                try effect.render(picture, params: nonDefault[id] ?? [:], in: $0)
            }
            #expect(try RenderFixtures.bytes(result) != reference, "\(id)")
        }
    }

    @Test func transitionsHaveExactEndpointsAndDistinctMidpoints() async throws {
        let device = try RenderDevice.shared()
        let fixture = try RenderFixtures.pattern()
        let a = try device.makeTexture(from: fixture)
        let colored = try await Compositor().render(.init(time: .zero, size: fixture.size,
                                                         background: RGBAColor(red: 0.1, green: 0.8, blue: 0.35)), sources: .init())
        let b = try device.makeTexture(from: colored)
        let first = try RenderFixtures.bytes(fixture), last = try RenderFixtures.bytes(colored)
        var midpoints = Set<Data>()
        for transition in StandardTransitions.all {
            let id = transition.descriptor.id
            let start = try await device.renderFrame(size: fixture.size) {
                try transition.render(from: a, to: b, progress: 0, params: [:], in: $0)
            }
            let end = try await device.renderFrame(size: fixture.size) {
                try transition.render(from: a, to: b, progress: 1, params: [:], in: $0)
            }
            #expect(try RenderFixtures.bytes(start) == first, "\(id)")
            #expect(try RenderFixtures.bytes(end) == last, "\(id)")
            let mid = try await device.renderFrame(size: fixture.size) {
                try transition.render(from: a, to: b, progress: 0.37, params: [:], in: $0)
            }
            let pixels = try RenderFixtures.bytes(mid)
            #expect(pixels != first && pixels != last, "\(id)")
            #expect(midpoints.insert(pixels).inserted, "\(id) duplicates a prior transition")
        }
    }

    @Test func largeGaussianPreservesUniformColorAndRepeatEdge() async throws {
        let device = try RenderDevice.shared()
        let size = PixelSize(width: 96, height: 64)
        let compositor = try Compositor()
        let color = RGBAColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 0.5)
        let fixture = try await compositor.render(.init(time: .zero, size: size, background: color), sources: .init())
        let input = try device.makeTexture(from: fixture)
        let effect = try #require(VideoEffects.effect(for: "blur.gaussian"))
        let parameters: [String: ParamValue] = ["radius": .number(160), "axis": .choice(1)]
        let extended = try await device.renderFrame(size: size) {
            try effect.render(input, params: parameters, in: $0)
        }
        let zero = try await device.renderFrame(size: size) {
            try effect.render(input, params: parameters.merging(["repeatEdge": .bool(false)]) { _, b in b }, in: $0)
        }
        let reference = try RenderFixtures.channels(fixture, x: 0, y: 32)
        let same = try RenderFixtures.channels(extended, x: 0, y: 32)
        let transparent = try RenderFixtures.channels(zero, x: 0, y: 32)
        #expect(zip(reference, same).allSatisfy { abs($0 - $1) <= 1 })
        #expect(transparent[3] < same[3] - 20)
    }

    @Test func noiseIsDeterministicAndVariesWithTimelineTime() async throws {
        let device = try RenderDevice.shared()
        let fixture = try RenderFixtures.pattern()
        let input = try device.makeTexture(from: fixture)
        let effect = try #require(VideoEffects.effect(for: "stylize.grain"))
        func render(_ time: MediaTime) async throws -> Data {
            let frame = try await device.renderFrame(size: fixture.size, time: time) { try effect.render(input, params: [:], in: $0) }
            return try RenderFixtures.bytes(frame)
        }
        let a = try await render(.zero)
        let b = try await render(.zero)
        let c = try await render(.init(seconds: 0.5))
        #expect(a == b && a != c)
    }
}
