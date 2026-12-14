import Foundation
import PrismColorCore
import KinemaCore
import Testing

@testable import KinemaRender

@Suite struct ColorTests {
    @Test func everyDefaultPreservesPremultipliedPixels() async throws {
        let c = RGB(0.875, 0.5, 0.25)
        #expect(Set(ColorEffects.all.map(\.descriptor.id)) == Set(ColorFixture.samples.map(\.0)))
        for effect in ColorEffects.all {
            let params = effect.descriptor.makeInstance().resolved(at: .zero)
            // Grades are the identity at their defaults; a key applied fresh keys, and leaves this
            // orange alone only because it is far from the default key colour and above the luma threshold.
            let isKey = effect.descriptor.id.hasPrefix("key.")
            #expect(effect.isIdentity(params) == !isKey && effect.isIdentity([:]) == !isKey)
            #expect(effect.isIdentity(params.merging(["amount": .number(0)]) { _, new in new }) || !isKey)
            try await ColorFixture.expectPixel(effect.descriptor.id, params, c, c, alpha: 0.5)
        }
    }

    @Test func referenceGrades() async throws {
        let c = RGB(0.5, 0.375, 0.25)
        let gray = RGB(repeating: 0.5)
        let y = c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722
        let check = ColorFixture.expectPixel
        func run(_ id: String, _ p: Values, _ input: RGB, _ expected: RGB, alpha: Double = 1)
            async throws
        {
            try await check(id, p, input, expected, alpha, nil, #_sourceLocation)
        }
        func encode(_ c: Double) -> Double { c < 0.018 ? 4.5 * c : 1.099 * pow(c, 0.45) - 0.099 }
        func decode(_ c: Double) -> Double { c < 0.081 ? c / 4.5 : pow((c + 0.099) / 1.099, 1 / 0.45) }
        try await run(
            "color.exposure", ["exposure": .number(1)], gray, .init(repeating: encode(2 * decode(0.5))),
            alpha: 0.5)
        try await run(
            "color.brightness-contrast", ["contrast": .number(1), "pivot": .number(0.375)], c,
            2 * (c - 0.375) + 0.375)
        try await run("color.lumetri", ["saturation": .number(0)], c, .init(repeating: y))
        try await run("color.curves", ["master": ColorFixture.curved], gray, .init(repeating: 0.75))
        try await run(
            "color.levels",
            [
                "redInBlack": .number(0.25), "redInWhite": .number(0.75), "redGamma": .number(2),
                "redOutBlack": .number(0.1), "redOutWhite": .number(0.9),
            ], c, .init(0.1 + 0.8 * sqrt(0.5), c.y, c.z))
        try await run("color.hsl", ["hue": .number(120)], .init(1, 0, 0), .init(0, 1, 0))
        try await run(
            "color.hsl", ["colorize": .bool(true), "hue": .number(120)], gray, .init(0, 1, 0))
        try await run(
            "color.balance", ["midtones": .color(.init(red: 0.75, green: 0.5, blue: 0.5))], gray,
            .init(0.75, 0.5, 0.5))
        try await run(
            "color.vibrance", ["vibrance": .number(1)], c,
            RGB(repeating: y) + (c - y) * (2 - (0.25 / 0.75)))
        try await run(
            "color.tint",
            [
                "black": .color(.init(red: 0, green: 0, blue: 1)),
                "white": .color(.init(red: 1, green: 0, blue: 0)), "amount": .number(1),
            ], gray, .init(0.5, 0, 0.5))
        try await run(
            "color.black-white",
            ["red": .number(0), "green": .number(1), "blue": .number(0), "amount": .number(1)], c,
            .init(repeating: c.y))
        try await run(
            "color.channel-mixer", ["greenGreen": .number(0), "greenBlue": .number(1)], c,
            .init(c.x, c.z, c.z))
        try await run("color.gamma", ["gamma": .number(2)], gray, .init(repeating: sqrt(0.5)))
        let wheel = sqrt(2 * (0.5 + 0.125 * 0.5)) - 0.25
        try await run(
            "color.three-way",
            [
                "gainLevel": .number(1), "liftLevel": .number(0.125), "offsetLevel": .number(-0.25),
                "gammaLevel": .number(1),
            ], gray, .init(repeating: wheel))
        try await run("color.change-to-color", ["amount": .number(1)], .init(1, 0, 0), .init(0, 0, 1))
        try await run(
            "color.look", ["look": .choice(3)], c, c * RGB(0.98, 0.94, 0.86) + RGB(0.055, 0.032, 0.028))
        try await run(
            "color.broadcast-safe", ["amount": .number(1)], .one, .one)
        try await run("color.false-color", ["amount": .number(1)], .one, .init(1, 0.2, 0.15))
        try await run("color.zebra", ["amount": .number(1)], .one, .zero)
        try await run(
            "color.lumetri", ["hueLow": .number(345), "hueHigh": .number(15), "showMask": .bool(true)],
            .init(1, 0, 0), .one)
        try await run(
            "color.lumetri", ["hueLow": .number(345), "hueHigh": .number(15), "showMask": .bool(true)],
            .init(0, 1, 0), .zero)
        let warm = try await ColorFixture.render(
            "color.white-balance", ["temperature": .number(0.5)],
            frame: ColorFixture.frame { _, _ in .init(0.5, 0.5, 0.5, 1) })
        let p = try ColorFixture.pixel(warm)
        #expect(p.x > p.y && p.y > p.z)
    }

    @Test func transparentKeysAndMonotonicEdges() async throws {
        let size = PixelSize(width: 65, height: 1)
        let ramp = try ColorFixture.frame(size) { x, _ in .init(0, 1 - Float(x) / 64, 0, 1) }
        let keyed = try await ColorFixture.render(
            "key.chroma", ["amount": .number(1), "tolerance": .number(0.01), "softness": .number(0.55)],
            frame: ramp)
        let alphas = try (0..<65).map { try ColorFixture.pixel(keyed, $0).w }
        #expect(alphas.first == 0 && alphas.last == 1 && alphas == alphas.sorted())
        try await ColorFixture.expectPixel(
            "key.chroma", ["amount": .number(1)], .init(1, 0, 0), .init(1, 0, 0), alpha: 0.5)
        try await ColorFixture.expectPixel(
            "key.luma", ["amount": .number(1)], .init(repeating: 0.5), .init(repeating: 0.5), alpha: 0.5,
            outputAlpha: 0.25)
        try await ColorFixture.expectPixel(
            "key.luma", ["amount": .number(1), "invert": .bool(true)], .one, .zero, outputAlpha: 0)
    }

    @Test func cubeParsingAndInterpolation() async throws {
        for bad in [
            "", "LUT_3D_SIZE 66", "LUT_1D_SIZE 2\n0 1 nan\n0 1 1", "LUT_1D_SIZE 2\n0 0 0",
            ColorFixture.cubeText + "\n1 1 1", "DOMAIN_MAX 1 0 1\n" + ColorFixture.cubeText,
        ] {
            let invalid = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".cube")
            defer { try? FileManager.default.removeItem(at: invalid) }
            try bad.write(to: invalid, atomically: true, encoding: .utf8)
            await #expect(throws: KinemaError.self) {
                try await ColorFixture.render("color.lut", ["file": .text(invalid.path)],
                                              frame: ColorFixture.frame { _, _ in .one })
            }
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".cube")
        defer { try? FileManager.default.removeItem(at: url) }
        try ColorFixture.cubeText.write(to: url, atomically: true, encoding: .utf8)
        let file: Values = ["file": .text(url.path)]
        let input = RGB(0.625, 0.25, 0.125)
        try await ColorFixture.expectPixel("color.lut", file, input, input)
        // With only the upper corner white, its barycentric weight is the smallest fraction.
        let binary =
            "LUT_3D_SIZE 2\n" + Array(repeating: "0 0 0", count: 7).joined(separator: "\n") + "\n1 1 1"
        try binary.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: url.path)
        for c in [
            input, RGB(input.y, input.z, input.x), RGB(input.z, input.x, input.y),
            RGB(input.z, input.y, input.x), RGB(input.x, input.z, input.y),
            RGB(input.y, input.x, input.z),
        ] {
            try await ColorFixture.expectPixel("color.lut", file, c, .init(repeating: 0.125))
        }
        try "# Test\nDOMAIN_MIN -1 -1 -1\nDOMAIN_MAX 1 1 1\nLUT_1D_SIZE 2\n0 1 0\n1 0 1".write(
            to: url, atomically: true, encoding: .utf8)
        try await ColorFixture.expectPixel(
            "color.lut", file, .init(-0.5, 0, 0.5), .init(0.25, 0.5, 0.75))
    }
}
