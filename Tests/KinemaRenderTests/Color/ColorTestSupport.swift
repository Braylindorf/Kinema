import CoreVideo
import Foundation
import KinemaCore
import Metal
import Testing

@testable import KinemaRender

typealias RGB = SIMD3<Double>
typealias Values = [String: ParamValue]

enum ColorFixture {
    static func frame(
        _ size: PixelSize = .init(width: 1, height: 1), _ pixel: (Int, Int) -> SIMD4<Float>
    ) throws -> VideoFrame {
        let buffer = try PixelBuffers.make(size: size, format: PixelFormats.rgba16Float)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let ptr = try #require(CVPixelBufferGetBaseAddress(buffer))
        for y in 0..<size.height {
            let row = ptr.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(
                to: SIMD4<Float16>.self)
            for x in 0..<size.width { row[x] = SIMD4<Float16>(pixel(x, y)) }
        }
        return .init(pixelBuffer: buffer, time: .zero)
    }

    static func render(_ id: String, _ params: Values, frame: VideoFrame) async throws -> VideoFrame {
        let effect = try #require(VideoEffects.effect(for: id))
        let gpu = try RenderDevice.shared()
        let input = try gpu.makeTexture(from: frame)
        return try await gpu.renderFrame(size: frame.size) {
            try effect.render(input, params: params, in: $0)
        }
    }

    static func pixel(_ frame: VideoFrame, _ x: Int = 0, _ y: Int = 0) throws -> SIMD4<Double> {
        let p = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: x, y: y))
        return SIMD4(Double(p.r), Double(p.g), Double(p.b), Double(p.a)) / 255
    }
    static func expectPixel(
        _ id: String, _ params: Values, _ input: RGB, _ expected: RGB, alpha: Double = 1,
        outputAlpha: Double? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let original = try frame { _, _ in SIMD4(SIMD3<Float>(input * alpha), Float(alpha)) }
        let actual = try pixel(await render(id, params, frame: original))
        let opacity = outputAlpha ?? alpha
        let want = SIMD4(expected * opacity, opacity).clamped(lowerBound: .zero, upperBound: .one)
        #expect(
            (actual - want).magnitudeMaximum <= 1.1 / 255, "\(id) \(params): \(actual) versus \(want)",
            sourceLocation: sourceLocation)
    }

    static let curved: ParamValue = .curve([
        .init(x: 0, y: 0), .init(x: 0.5, y: 0.75), .init(x: 1, y: 1),
    ])
    static let samples: [(String, Values)] = [
        (
            "color.lumetri",
            [
                "temperature": .number(0.35), "exposure": .number(0.35), "contrast": .number(0.3),
                "master": curved,
                "gammaLevel": .number(0.15), "keySaturation": .number(0.8), "amount": .number(-0.45),
            ]
        ),
        ("color.brightness-contrast", ["contrast": .number(0.6)]),
        ("color.exposure", ["exposure": .number(1)]),
        ("color.levels", ["redGamma": .number(1.4)]), ("color.curves", ["master": curved]),
        ("color.hsl", ["hue": .number(35)]),
        ("color.balance", ["shadows": .color(.init(red: 0.4, green: 0.5, blue: 0.6))]),
        ("color.vibrance", ["vibrance": .number(1)]),
        ("color.white-balance", ["temperature": .number(0.7)]),
        (
            "color.tint",
            ["black": .color(.init(red: 0, green: 0.1, blue: 0.15)), "amount": .number(0.8)]
        ),
        ("color.black-white", ["amount": .number(1)]),
        ("color.channel-mixer", ["greenBlue": .number(0.4)]),
        ("color.gamma", ["gamma": .number(1.5)]), ("color.three-way", ["liftLevel": .number(0.1)]),
        ("color.change-to-color", ["amount": .number(1)]), ("color.lut", ["intensity": .number(0.7)]),
        ("color.look", ["look": .choice(1)]), ("color.broadcast-safe", ["amount": .number(1)]),
        ("color.false-color", ["amount": .number(1)]), ("color.zebra", ["amount": .number(1)]),
        ("key.chroma", ["amount": .number(1), "edgeFeather": .number(1), "edgeThin": .number(1)]),
        ("key.luma", ["amount": .number(1)]),
    ]
    static let cubeText = """
        TITLE "Test cube"
        LUT_3D_SIZE 2
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
}

extension SIMD4 where Scalar == Double {
    fileprivate var magnitudeMaximum: Double { Swift.max(abs(x), abs(y), abs(z), abs(w)) }
}
