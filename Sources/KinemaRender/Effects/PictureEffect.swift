import Foundation
import KinemaCore
import Metal

struct PictureEffect: VideoEffect {
    enum Kind: UInt32 {
        case posterize, threshold, mosaic, edges, emboss, glow, shadow, outline, vignette, grain, noise, halftone, rgbSplit, vhs
        case solid, ramp, grid, checker, flare, safe
        case alpha, roundedRect, ellipse, wipe, opacityGradient
    }

    let kind: Kind
    let descriptor: EffectDescriptor

    init(_ kind: Kind, _ id: String, _ name: String, category: String = "Stylize", _ parameters: [ParameterSpec] = []) {
        self.kind = kind
        let prefix = switch category {
        case "Generate": "generate"
        case "Channel & Matte": "matte"
        default: "stylize"
        }
        descriptor = .init(id: prefix + "." + id, name: name, category: category, kind: .video,
                           parameters: parameters + [.renderPercent("amount", "Amount", 100, group: "Mix")])
    }

    private static let center = ParameterSpec.renderPoint("center", "Center")
    private static let feather = ParameterSpec.renderPercent("feather", "Feather", 8)
    private static let maskSize: [ParameterSpec] = [
        center, .renderPercent("width", "Width", 70, group: "Size"),
        .renderPercent("height", "Height", 70, group: "Size"), feather,
        .renderToggle("invert", "Invert", false),
    ]
    private static func pixels(_ id: String, _ name: String, _ value: Double, max: Double = 400) -> ParameterSpec {
        .slider(id, name, min: 0, max: max, default: value, unit: "px")
    }

    static let all = [
        Self(.posterize, "posterize", "Posterize", [.slider("levels", "Levels", min: 2, max: 64, default: 6)]),
        Self(.threshold, "threshold", "Threshold", [.renderPercent("level", "Level", 50)]),
        Self(.mosaic, "mosaic", "Mosaic", [pixels("size", "Cell Size", 16)]),
        Self(.edges, "edges", "Find Edges", [.renderToggle("invert", "Invert", false)]),
        Self(.emboss, "emboss", "Emboss", [.renderAngle("angle", "Direction", 45), pixels("size", "Relief", 2, max: 24)]),
        Self(.glow, "glow", "Glow", [.renderPercent("level", "Threshold", 65), pixels("radius", "Radius", 30),
                                    .renderPercent("intensity", "Intensity", 65), .renderColor("color", "Tint", .white)]),
        Self(.shadow, "shadow", "Drop Shadow", [
            pixels("radius", "Softness", 18), pixels("distance", "Distance", 12), .renderAngle("angle", "Direction", 45),
            .renderColor("color", "Color", RGBAColor(red: 0, green: 0, blue: 0, alpha: 0.75)),
        ]),
        Self(.outline, "outline", "Outline", [pixels("size", "Width", 4, max: 64), .renderColor("color", "Color", .white)]),
        Self(.vignette, "vignette", "Vignette", [center, .renderPercent("size", "Size", 65),
                                                .renderPercent("feather", "Feather", 35), .renderColor("color", "Color", .black)]),
        Self(.grain, "grain", "Film Grain", [.renderPercent("intensity", "Intensity", 25), pixels("size", "Grain Size", 2, max: 12)]),
        Self(.noise, "noise", "Noise", [.renderPercent("intensity", "Intensity", 20), .renderToggle("colorNoise", "Color Noise", false)]),
        Self(.halftone, "halftone", "Halftone", [pixels("size", "Dot Spacing", 8), .renderAngle("angle", "Screen Angle", 45)]),
        Self(.rgbSplit, "rgbsplit", "RGB Split", [pixels("distance", "Distance", 6, max: 128), .renderAngle()]),
        Self(.vhs, "vhs", "VHS", [.renderPercent("intensity", "Intensity", 40)]),
        Self(.solid, "solid", "Solid Color", category: "Generate", [.renderColor("color", "Color", .white)]),
        Self(.ramp, "ramp", "Color Ramp", category: "Generate", [
            .renderChoice("shape", "Shape", ["Linear", "Radial"]),
            .renderPoint("start", "Start", 0.15, 0.15), .renderPoint("end", "End", 0.85, 0.85),
            .renderColor("color", "Start Color", .black, group: "Colors"),
            .renderColor("endColor", "End Color", .white, group: "Colors"),
        ]),
        Self(.grid, "grid", "Grid", category: "Generate", [
            pixels("size", "Cell Size", 48), pixels("line", "Line Width", 2, max: 32), .renderColor("color", "Line Color", .white),
        ]),
        Self(.checker, "checkerboard", "Checkerboard", category: "Generate", [
            pixels("size", "Cell Size", 32), .renderColor("color", "First Color", .white, group: "Colors"),
            .renderColor("endColor", "Second Color", .black, group: "Colors"),
        ]),
        Self(.flare, "lensflare", "Lens Flare", category: "Generate", [
            .renderPoint("center", "Center", 0.35, 0.35), .renderPercent("intensity", "Intensity", 60),
            .renderColor("color", "Tint", RGBAColor(red: 1, green: 0.78, blue: 0.49)),
        ]),
        Self(.safe, "safemargins", "Safe Margins", category: "Generate", [.renderColor("color", "Line Color", .white)]),
        Self(.alpha, "alpha", "Alpha Adjust", category: "Channel & Matte", [
            .renderChoice("mode", "Alpha", ["Keep", "Invert", "Ignore"], 1),
        ]),
        Self(.roundedRect, "roundedrect", "Rounded Rectangle Mask", category: "Channel & Matte",
             maskSize + [.renderPercent("radius", "Corner Radius", 8)]),
        Self(.ellipse, "ellipse", "Ellipse Mask", category: "Channel & Matte", maskSize),
        Self(.wipe, "linearwipe", "Linear Wipe Mask", category: "Channel & Matte", [
            .renderPercent("position", "Completion", 35), feather, .renderAngle(),
        ]),
        Self(.opacityGradient, "opacitygradient", "Opacity Gradient", category: "Channel & Matte", [
            .renderPoint("start", "Opaque Point", 0.15, 0.5), .renderPoint("end", "Transparent Point", 0.85, 0.5),
        ]),
    ]

    func isIdentity(_ params: [String: ParamValue]) -> Bool {
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        if p.number("amount") == 0 { return true }
        switch kind {
        case .glow: return p.number("intensity") == 0 || p.color("color").w == 0
        case .shadow, .vignette, .solid, .safe: return p.color("color").w == 0
        case .grid: return p.number("line") == 0 || p.color("color").w == 0
        case .outline: return p.number("size") == 0 || p.color("color").w == 0
        case .grain, .noise, .vhs, .flare: return p.number("intensity") == 0
        case .mosaic: return p.number("size") <= 1
        case .alpha: return p.choice("mode") == 0
        case .wipe: return p.number("position") == 0
        case .rgbSplit: return p.number("distance") == 0
        default: return false
        }
    }

    private struct Uniforms {
        var a = SIMD4<Float>.zero
        var b = SIMD4<Float>.zero
        var color: SIMD4<Float>
        var endColor: SIMD4<Float>
        var amount: Float
        var kind: UInt32
        var seed: UInt32
        var scale: Float
    }

    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext) throws -> any MTLTexture {
        if isIdentity(params) { return input }
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        let scale = Float(context.renderScale)
        let ticks = UInt64(bitPattern: context.time.ticks)
        let angle = p.number("angle") * .pi / 180
        let dir = SIMD2(cos(angle), sin(angle))
        let center = p.point("center")
        var u = Uniforms(color: p.color("color"), endColor: p.color("endColor"), amount: p.number("amount") / 100,
                         kind: kind.rawValue, seed: UInt32(truncatingIfNeeded: ticks ^ (ticks >> 32)), scale: scale)
        var extra = input
        switch kind {
        case .posterize: u.a.x = max(p.number("levels").rounded() - 1, 1)
        case .threshold: u.a.x = p.number("level") / 100
        case .mosaic, .outline, .checker: u.a.x = max(p.number("size") * scale, 1)
        case .edges: u.a.x = p.toggle("invert") ? 1 : 0
        case .emboss, .halftone:
            u.a = SIMD4(dir.x, dir.y, max(p.number("size") * scale, 0.01), 0)
        case .glow:
            u.a = SIMD4(p.number("level") / 100, p.number("intensity") / 100, 0, 0)
            let extracted = try context.run(Self.pipeline("kinema_glow_extract", context.device), inputs: [input], uniforms: u.a.x)
            extra = try BlurEffect.blur(extracted, radius: p.number("radius") * scale, in: context)
        case .shadow:
            let distance = p.number("distance") * scale
            u.a = SIMD4(dir.x * distance, dir.y * distance, 0, 0)
            extra = try BlurEffect.blur(input, radius: p.number("radius") * scale, repeatEdge: false, in: context)
        case .vignette: u.a = SIMD4(center.x, center.y, p.number("size") / 200, p.number("feather") / 100)
        case .grain, .noise, .vhs:
            u.a = SIMD4(max(p.number("size") * scale, 1), p.number("intensity") / 100, p.toggle("colorNoise") ? 1 : 0, 0)
        case .rgbSplit: u.a = SIMD4(dir.x, dir.y, p.number("distance") * scale, 0)
        case .solid, .safe: break
        case .ramp, .opacityGradient:
            let start = p.point("start"), end = p.point("end")
            u.a = SIMD4(start.x, start.y, end.x, end.y)
            u.b.x = Float(p.choice("shape"))
        case .grid: u.a = SIMD4(max(p.number("size") * scale, 1), max(p.number("line") * scale, 0.5), 0, 0)
        case .flare: u.a = SIMD4(center.x, center.y, p.number("intensity") / 100, 0)
        case .alpha: u.a.x = Float(p.choice("mode"))
        case .roundedRect, .ellipse:
            u.a = SIMD4(center.x, center.y, p.number("width") / 200, p.number("height") / 200)
            u.b = SIMD4(p.number("radius") / 100, p.number("feather") / 100, p.toggle("invert") ? 1 : 0, 0)
        case .wipe: u.a = SIMD4(dir.x, dir.y, p.number("position") / 100, p.number("feather") / 100)
        }
        return try context.run(Self.pipeline("kinema_picture_effect", context.device), inputs: [input, extra], uniforms: u)
    }

    static func warmUp(_ device: RenderDevice) throws {
        _ = try pipeline("kinema_glow_extract", device)
        _ = try pipeline("kinema_picture_effect", device)
    }

    private static func pipeline(_ name: String, _ device: RenderDevice) throws -> any MTLRenderPipelineState {
        try device.pipeline(fragment: name, source: PictureEffectShader.source)
    }
}
