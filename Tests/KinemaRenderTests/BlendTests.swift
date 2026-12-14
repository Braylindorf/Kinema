import Foundation
import KinemaCore
import Testing
@testable import KinemaRender

@Suite struct BlendTests {
    @Test(arguments: BlendMode.allCases) func allModesMatchReference(mode: BlendMode) async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 32, height: 24)
        let backdrop = RGBAColor(red: 0.18, green: 0.75, blue: 0.40, alpha: 0.65)
        let foreground = RGBAColor(red: 0.84, green: 0.26, blue: 0.63, alpha: 0.80)
        let opacity = 0.75
        let layers = [RenderFixtures.layer(backdrop, size: size), RenderFixtures.layer(foreground, size: size, opacity: opacity, blend: mode)]
        let frame = try await compositor.render(.init(time: .zero, size: size, background: .clear, items: layers), sources: .init())
        let actual = try RenderFixtures.channels(frame, x: 11, y: 12)
        let b = SIMD3(backdrop.red, backdrop.green, backdrop.blue)
        let s = SIMD3(foreground.red, foreground.green, foreground.blue)
        let ab = backdrop.alpha, asrc = foreground.alpha * opacity
        let rgb = b * ab * (1 - asrc) + s * asrc * (1 - ab) + blend(mode, b, s) * ab * asrc
        let alpha = asrc + ab * (1 - asrc)
        let expected = [min(rgb.x, alpha), min(rgb.y, alpha), min(rgb.z, alpha), alpha].map { Int(($0 * 255).rounded()) }
        #expect(zip(actual, expected).allSatisfy { abs($0 - $1) <= 2 }, "\(actual) vs. \(expected)")
    }

    private func blend(_ mode: BlendMode, _ b: SIMD3<Double>, _ s: SIMD3<Double>) -> SIMD3<Double> {
        // W3C Compositing and Blending Level 1. Use scalar channels and sorted components for the
        // reference, independent from the shader's componentwise implementation.
        func lum(_ c: SIMD3<Double>) -> Double { 0.30 * c.x + 0.59 * c.y + 0.11 * c.z }
        func sat(_ c: SIMD3<Double>) -> Double { max(c.x, c.y, c.z) - min(c.x, c.y, c.z) }
        func setLum(_ c: SIMD3<Double>, _ target: Double) -> SIMD3<Double> {
            var color = c + (target - lum(c))
            let lo = min(color.x, color.y, color.z), hi = max(color.x, color.y, color.z)
            if lo < 0 { color = target + (color - target) * target / (target - lo) }
            if hi > 1 { color = target + (color - target) * (1 - target) / (hi - target) }
            return color
        }
        func setSat(_ c: SIMD3<Double>, _ target: Double) -> SIMD3<Double> {
            let order = [0, 1, 2].sorted { c[$0] < c[$1] }
            let lo = order[0], mid = order[1], hi = order[2]
            var result = SIMD3<Double>.zero
            if c[hi] > c[lo] {
                result[mid] = (c[mid] - c[lo]) * target / (c[hi] - c[lo])
                result[hi] = target
            }
            return result
        }
        func hard(_ b: Double, _ s: Double) -> Double { s <= 0.5 ? 2 * b * s : 1 - 2 * (1 - b) * (1 - s) }
        func channel(_ b: Double, _ s: Double) -> Double {
            switch mode {
            case .normal: return s
            case .darken: return min(b, s)
            case .multiply: return b * s
            case .colorBurn: return b == 1 ? 1 : (s == 0 ? 0 : 1 - min(1, (1 - b) / s))
            case .linearBurn: return max(0, b + s - 1)
            case .lighten: return max(b, s)
            case .screen: return 1 - (1 - b) * (1 - s)
            case .colorDodge: return b == 0 ? 0 : (s == 1 ? 1 : min(1, b / (1 - s)))
            case .add: return b + s
            case .overlay: return hard(s, b)
            case .softLight:
                let d = b > 0.25 ? sqrt(b) : ((16 * b - 12) * b + 4) * b
                return s <= 0.5 ? b - (1 - 2 * s) * b * (1 - b) : b + (2 * s - 1) * (d - b)
            case .hardLight: return hard(b, s)
            case .difference: return abs(b - s)
            case .exclusion: return b + s - 2 * b * s
            default: return s
            }
        }
        switch mode {
        case .hue: return setLum(setSat(s, sat(b)), lum(b))
        case .saturation: return setLum(setSat(b, sat(s)), lum(b))
        case .color: return setLum(s, lum(b))
        case .luminosity: return setLum(b, lum(s))
        default: return SIMD3(channel(b.x, s.x), channel(b.y, s.y), channel(b.z, s.z))
        }
    }
}
