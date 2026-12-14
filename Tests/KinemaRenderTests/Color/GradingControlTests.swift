import Foundation
import PrismColorCore
import KinemaCore
import Testing

@testable import KinemaRender

@Suite struct GradingControlTests {
    private func smooth(_ lo: Double, _ hi: Double, _ value: Double) -> Double {
        let t = min(1, max(0, (value - lo) / (hi - lo)))
        return t * t * (3 - 2 * t)
    }

    @Test func primaryTonalRangesAndCreativeControls() async throws {
        for (name, y) in [("shadows", 0.125), ("highlights", 0.75), ("whites", 0.875), ("blacks", 0.125)] {
            let weight: Double =
                switch name {
                case "shadows": (1 - smooth(0, 0.65, y)) * smooth(0, 0.18, y)
                case "highlights": smooth(0.35, 0.82, y) * (1 - smooth(0.82, 1, y))
                case "whites": smooth(0.65, 1, y)
                default: 1 - smooth(0, 0.35, y)
                }
            try await ColorFixture.expectPixel(
                "color.lumetri", [name: .number(0.25)], .init(repeating: y), .init(repeating: y + 0.125 * weight))
        }
        let c = RGB(0.375, 0.5, 0.25)
        let y = c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722
        let tint = RGBAColor(red: 0.625, green: 0.375, blue: 0.5)
        for (id, w) in [("shadowTint", pow(1 - y, 2)), ("highlightTint", pow(y, 2))] {
            try await ColorFixture.expectPixel("color.lumetri", [id: .color(tint)], c, c + w * RGB(0.125, -0.125, 0))
        }
        try await ColorFixture.expectPixel("color.lumetri", ["fade": .number(1)], c, 0.12 + 0.8 * c)
        let detail = try ColorFixture.frame(.init(width: 5, height: 5)) { x, y in
            .init(SIMD3(repeating: x == 2 && y == 2 ? 0.625 : 0.5), 1)
        }
        let sharp = try await ColorFixture.render("color.lumetri", ["sharpen": .number(1)], frame: detail)
        #expect(abs(try ColorFixture.pixel(sharp, 2, 2).x - 0.75) < 1.0 / 255)
        let neutral = try ColorFixture.frame { _, _ in .init(0.5, 0.5, 0.5, 1) }
        let magenta = try ColorFixture.pixel(
            await ColorFixture.render("color.lumetri", ["tint": .number(1)], frame: neutral))
        #expect(magenta.x > magenta.y && magenta.z > magenta.y)
    }

    @Test func curvesAndWheels() async throws {
        let flat: ParamValue = .curve([.init(x: 0, y: 0.75), .init(x: 1, y: 0.75)])
        let c = RGB(0.625, 0.375, 0.25)
        for (i, id) in ["red", "green", "blue"].enumerated() {
            var expected = c
            expected[i] = 0.75
            try await ColorFixture.expectPixel("color.curves", [id: flat], c, expected)
        }
        // Prism's hue curves are OKLCh on linear Rec.709, with a periodic hue axis.
        for id in ["hueSat", "lumaSat", "hueHue", "hueLuma"] {
            let input = id == "hueHue" ? RGB(1, 0, 0) : c
            let curve = try PeriodicHueSpline(points: [.init(0, 1.5), .init(180, 1.5)])
            let expected = try HueCurves(
                hueVsHue: id == "hueHue" ? PeriodicHueSpline(points: [.init(0, 90), .init(180, 90)]) : nil,
                hueVsSaturation: id == "hueSat" ? curve : nil,
                hueVsLuma: id == "hueLuma" ? PeriodicHueSpline(points: [.init(0, 0.25), .init(180, 0.25)]) : nil,
                lumaVsSaturation: id == "lumaSat" ? MonotoneSpline(points: [.init(0, 1.5), .init(1, 1.5)]) : nil)
            let transfer = PrismColorCore.TransferFunction.bt709
            let linear = RGB(transfer.decode(input.x), transfer.decode(input.y), transfer.decode(input.z))
            let out = expected.evaluate(linear)
            try await ColorFixture.expectPixel("color.curves", [id: flat], input,
                                               .init(transfer.encode(out.x), transfer.encode(out.y), transfer.encode(out.z)))
        }
        let color = RGBAColor(red: 0.625, green: 0.5, blue: 0.375)
        let slope = RGB(0.25, 0, -0.25)
        for id in ["lift", "gamma", "gain", "offset"] {
            var expected = c
            for i in 0..<3 {
                expected[i] =
                    switch id {
                    case "lift": c[i] * (1 - slope[i]) + slope[i]
                    case "gamma": pow(c[i], exp2(-slope[i]))
                    case "gain": c[i] * exp2(slope[i])
                    default: c[i] + slope[i]
                    }
            }
            try await ColorFixture.expectPixel("color.three-way", [id: .color(color)], c, expected)
        }
        let knots: [CurvePoint] = [.init(x: 0, y: 0), .init(x: 0.2, y: 0.6), .init(x: 0.3, y: 0.6), .init(x: 1, y: 1)]
        let curves = try PrismGrade(["master": .curve(knots.reversed())], specs: GradeStage.curves.parameters).curves()
        guard case let .toneCurves(tone)? = curves.first, let master = tone.master else {
            Issue.record("Expected a PrismColor master curve")
            return
        }
        let samples = (0...1000).map { Float16(master.evaluate(Double($0) / 1000)) }
        #expect(samples == samples.sorted() && samples[250] == Float16(0.6))
    }

    @Test func secondaryKeyAndVignette() async throws {
        let red = RGB(0.75, 0.25, 0.25)
        let y = 0.5 // HSL lightness of the red sample
        let correct: Values = [
            "keySaturation": .number(0), "keyHue": .number(120), "keyExposure": .number(0),
            "satLow": .number(0.25), "satHigh": .number(0.75), "lumaLow": .number(0.25),
            "lumaHigh": .number(0.5), "softness": .number(0),
        ]
        try await ColorFixture.expectPixel("color.lumetri", correct, red, .init(repeating: 0.25 + 0.5 * 0.7152))
        for (id, bound) in [("satLow", 0.6), ("satHigh", 0.4), ("lumaLow", y + 0.05), ("lumaHigh", y - 0.05)] {
            var p = correct
            p[id] = .number(bound)
            try await ColorFixture.expectPixel("color.lumetri", p, red, red)
        }
        try await ColorFixture.expectPixel(
            "color.lumetri", ["keyExposure": .number(1)], .init(repeating: 0.025), .init(repeating: 0.05))
        try await ColorFixture.expectPixel(
            "color.lumetri", ["hueLow": .number(345), "hueHigh": .number(15), "showMask": .bool(true)],
            .init(repeating: 0.5), .zero)
        let size = PixelSize(width: 201, height: 101)
        let field = try ColorFixture.frame(size) { _, _ in .init(0.5, 0.5, 0.5, 1) }
        for roundness in [-1.0, 0, 1] {
            let p: Values = [
                "amount": .number(-0.5), "midpoint": .number(0.25), "roundness": .number(roundness),
                "feather": .number(0.8),
            ]
            let frame = try await ColorFixture.render("color.lumetri", p, frame: field)
            let px = 130
            let py = 70
            let x = abs((Double(px) + 0.5) * 2 / 201 - 1)
            let z = abs((Double(py) + 0.5) * 2 / 101 - 1)
            let radius = roundness < 0 ? max(x, z) : hypot(x * (roundness > 0 ? 201.0 / 101 : 1), z)
            #expect(abs(try ColorFixture.pixel(frame, px, py).x - 0.5 * exp2(-smooth(0.25, 1.05, radius))) < 1.0 / 255)
        }
    }

    @Test func keysRespectMatteGeometryAndSpill() async throws {
        let line = try ColorFixture.frame(.init(width: 9, height: 3)) { x, _ in
            x < 4 ? .init(0, 1, 0, 1) : .init(1, 0, 0, 1)
        }
        for (id, radius, x, want) in [
            ("edgeThin", 1.0, 4, 0.0), ("edgeThin", -1.0, 3, 1.0), ("edgeFeather", 1.0, 3, 0.25),
        ] {
            let p: Values = ["amount": .number(1), id: .number(radius), "matteOnly": .bool(true)]
            let frame = try await ColorFixture.render("key.chroma", p, frame: line)
            let m = try ColorFixture.pixel(frame, x, 1)
            #expect(abs(m.x - want) < 1.0 / 255 && m.x == m.y && m.x == m.z && m.w == 1)
        }
        let green = RGB(0, 1, 0)
        let c = RGB(0.125, 0.875, 0.125)
        let key = try ChromaKey(key: green, clipBlack: 0, clipWhite: 0.3, gamma: exp2(-3 * 0.25))
        let matte = key.keyMatte(c)
        let spill = try SpillSuppression(key: green, luminanceWeights: ZoneMasks.rec709Luminance)
        let expected = c * matte + spill.evaluate(c) * (1 - matte)
        try await ColorFixture.expectPixel(
            "key.chroma",
            [
                "keyColor": .color(.init(red: 0, green: 1, blue: 0)), "amount": .number(1),
                "tolerance": .number(0), "softness": .number(0.3), "spill": .number(1), "choke": .number(0.25),
            ], c, expected, outputAlpha: matte)
    }
}
