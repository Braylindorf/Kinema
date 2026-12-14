import Foundation
import KinemaCore
import Metal
import simd

struct DistortionEffect: VideoEffect {
    enum Kind: UInt32 {
        case crop, flip, mirror, cornerPin, lens, wave, twirl, spherize, offset, transform
    }

    let kind: Kind
    let descriptor: EffectDescriptor

    init(_ kind: Kind, _ id: String, _ name: String, _ parameters: [ParameterSpec]) {
        self.kind = kind
        descriptor = EffectDescriptor(id: "distort." + id, name: name, category: "Distort", kind: .video, parameters: parameters)
    }

    private static let amount = ParameterSpec.slider("amount", "Amount", min: -100, max: 100, default: 25, unit: "%")
    private static let center = ParameterSpec.renderPoint("center", "Center")
    private static let radius = ParameterSpec.renderPercent("radius", "Radius", 50)
    static let all = [
        Self(.crop, "crop", "Crop", [.renderPercent("left", "Left", 0, group: "Edges"),
                                    .renderPercent("top", "Top", 0, group: "Edges"),
                                    .renderPercent("right", "Right", 0, group: "Edges"),
                                    .renderPercent("bottom", "Bottom", 0, group: "Edges"),
                                    .renderPercent("feather", "Feather", 0)]),
        Self(.flip, "flip", "Flip", [.renderToggle("horizontal", "Horizontal", true), .renderToggle("vertical", "Vertical", false)]),
        Self(.mirror, "mirror", "Mirror", [center, .renderAngle("angle", "Axis", 90)]),
        Self(.cornerPin, "cornerpin", "Corner Pin", [
            .renderPoint("topLeft", "Top Left", 0, 0), .renderPoint("topRight", "Top Right", 1, 0),
            .renderPoint("bottomLeft", "Bottom Left", 0, 1), .renderPoint("bottomRight", "Bottom Right", 1, 1),
        ]),
        Self(.lens, "lens", "Lens Distortion", [center, amount]),
        Self(.wave, "wave", "Wave Warp", [amount, .renderPercent("wavelength", "Wavelength", 15),
                                          .renderAngle(), .renderAngle("phase", "Phase")]),
        Self(.twirl, "twirl", "Twirl", [center, radius, .renderAngle("angle", "Twist", 90)]),
        Self(.spherize, "spherize", "Spherize", [center, radius, amount]),
        Self(.offset, "offset", "Offset", [center, .renderToggle("wrap", "Wrap", true)]),
        Self(.transform, "transform", "Transform", [
            .renderPoint("position", "Position"), .renderPoint("anchor", "Anchor"),
            .slider("scaleX", "Scale X", min: -400, max: 400, default: 100, unit: "%", group: "Scale"),
            .slider("scaleY", "Scale Y", min: -400, max: 400, default: 100, unit: "%", group: "Scale"),
            .renderAngle("angle", "Rotation"), .slider("skew", "Skew", min: -80, max: 80, default: 0, unit: "°"),
        ]),
    ]

    func isIdentity(_ params: [String: ParamValue]) -> Bool {
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        switch kind {
        case .crop:
            return ["left", "top", "right", "bottom", "feather"].allSatisfy { p.number($0) == 0 }
        case .flip: return !p.toggle("horizontal") && !p.toggle("vertical")
        case .mirror: return false
        case .cornerPin:
            return p.point("topLeft") == .zero && p.point("topRight") == SIMD2(1, 0)
                && p.point("bottomLeft") == SIMD2(0, 1) && p.point("bottomRight") == SIMD2(1, 1)
        case .lens, .wave: return p.number("amount") == 0
        case .spherize: return p.number("amount") == 0 || p.number("radius") == 0
        case .twirl: return p.number("angle") == 0 || p.number("radius") == 0
        case .offset: return p.point("center") == SIMD2(repeating: 0.5)
        case .transform:
            return p.point("position") == p.point("anchor") && p.number("scaleX") == 100 && p.number("scaleY") == 100
                && p.number("angle") == 0 && p.number("skew") == 0
        }
    }

    private struct Uniforms {
        var a = SIMD4<Float>.zero
        var b = SIMD4<Float>.zero
        var c = SIMD4<Float>.zero
        var kind: UInt32
    }

    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext) throws -> any MTLTexture {
        if isIdentity(params) { return input }
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        let angle = p.number("angle") * .pi / 180
        let center = p.point("center")
        let amount = p.number("amount") / 100
        let radius = p.number("radius") / 100
        var u = Uniforms(kind: kind.rawValue)
        switch kind {
        case .crop:
            u.a = SIMD4(p.number("left"), p.number("top"), 100 - p.number("right"), 100 - p.number("bottom")) / 100
            u.b.x = p.number("feather") / 100
        case .flip: u.a = SIMD4(p.toggle("horizontal") ? 1 : 0, p.toggle("vertical") ? 1 : 0, 0, 0)
        case .mirror: u.a = SIMD4(center.x, center.y, -sin(angle), cos(angle))
        case .cornerPin:
            let corners = [p.point("topLeft"), p.point("topRight"), p.point("bottomLeft"), p.point("bottomRight")]
            if let inverse = Self.inverseQuad(tl: corners[0], tr: corners[1], bl: corners[2], br: corners[3]) {
                u.a = SIMD4(inverse[0], 0)
                u.b = SIMD4(inverse[1], 0)
                u.c = SIMD4(inverse[2], 0)
            }
        case .lens: u.a = SIMD4(center.x, center.y, amount, 0)
        case .wave:
            u.a = SIMD4(cos(angle), sin(angle), amount * 0.12, max(p.number("wavelength") / 100, 0.005))
            u.b.x = p.number("phase") * .pi / 180
        case .twirl: u.a = SIMD4(center.x, center.y, radius, angle)
        case .spherize: u.a = SIMD4(center.x, center.y, radius, amount)
        case .offset: u.a = SIMD4(center.x - 0.5, center.y - 0.5, p.toggle("wrap") ? 1 : 0, 0)
        case .transform:
            let position = p.point("position"), anchor = p.point("anchor")
            u.a = SIMD4(position.x, position.y, anchor.x, anchor.y)
            u.b = SIMD4(cos(angle), sin(angle), p.number("scaleX") / 100, p.number("scaleY") / 100)
            u.c.x = tan(p.number("skew") * .pi / 180)
        }
        return try context.run(Self.pipeline(context.device), inputs: [input], uniforms: u)
    }

    /// Inverse homography from a destination quadrilateral to the unit square.
    private static func inverseQuad(tl: SIMD2<Float>, tr: SIMD2<Float>, bl: SIMD2<Float>, br: SIMD2<Float>) -> simd_float3x3? {
        let d = tl - tr - bl + br
        let edgeX = tr - br, edgeY = bl - br
        let determinant = edgeX.x * edgeY.y - edgeY.x * edgeX.y
        guard abs(determinant) > 1e-7 else { return nil }
        let g = (d.x * edgeY.y - d.y * edgeY.x) / determinant
        let h = (edgeX.x * d.y - edgeX.y * d.x) / determinant
        let matrix = simd_float3x3(SIMD3(tr - tl + g * tr, g), SIMD3(bl - tl + h * bl, h), SIMD3(tl, 1))
        guard abs(matrix.determinant) > 1e-7 else { return nil }
        return matrix.inverse
    }

    static func warmUp(_ device: RenderDevice) throws { _ = try pipeline(device) }
    private static func pipeline(_ device: RenderDevice) throws -> any MTLRenderPipelineState {
        try device.pipeline(fragment: "kinema_distort", source: shader)
    }

    private static let shader = """
    struct DistortUniforms { float4 a, b, c; uint kind; };
    fragment float4 kinema_distort(KinemaVertex in [[stage_in]], texture2d<float> pic [[texture(0)]],
                                   sampler s [[sampler(0)]], constant DistortUniforms &u [[buffer(0)]]) {
        float2 uv = in.uv;
        float aspect = float(pic.get_width()) / float(pic.get_height());
        float2 ratio = float2(aspect, 1.0);
        float2 d = (uv - u.a.xy) * ratio;
        switch (u.kind) {
        case 0: {
            float2 edge = min(uv - u.a.xy, u.a.zw - uv) * ratio;
            float distance = min(edge.x, edge.y);
            float coverage = u.b.x > 0.0 ? smoothstep(0.0, u.b.x, distance) : step(0.0, distance);
            return pic.sample(s, uv) * coverage;
        }
        case 1: uv = select(uv, 1.0 - uv, u.a.xy != 0.0); break;
        case 2: uv -= 2.0 * u.a.zw * max(dot(d, u.a.zw), 0.0) / ratio; break;
        case 3: {
            float3 p = float3x3(u.a.xyz, u.b.xyz, u.c.xyz) * float3(uv, 1.0);
            if (p.z <= 1e-7) return 0.0;
            uv = p.xy / p.z;
            break;
        }
        case 4: uv += d * (u.a.z * dot(d, d)) / ratio; break;
        case 5: {
            float2 normal = float2(-u.a.y, u.a.x);
            float wave = sin(6.2831853 * dot((uv - 0.5) * ratio, u.a.xy) / u.a.w + u.b.x);
            uv += normal * wave * u.a.z / ratio;
            break;
        }
        case 6: {
            float span = max(1.0 - length(d) / max(u.a.z, 1e-6), 0.0);
            float a = u.a.w * span * span;
            float cs = cos(a), sn = sin(a);
            uv = u.a.xy + float2(cs * d.x + sn * d.y, -sn * d.x + cs * d.y) / ratio;
            break;
        }
        case 7: {
            float r = length(d) / max(u.a.z, 1e-6);
            if (r < 1.0) uv -= d * (u.a.w * (1.0 - r * r) * 0.65) / ratio;
            break;
        }
        case 8: {
            uv -= u.a.xy;
            if (u.a.z) {
                constexpr sampler wrapSampler(address::repeat, filter::linear);
                return pic.sample(wrapSampler, uv);
            }
            break;
        }
        case 9: {
            if (any(abs(u.b.zw) < 1e-7)) return 0.0;
            d = float2(u.b.x * d.x + u.b.y * d.y, -u.b.y * d.x + u.b.x * d.y);
            d.x -= u.c.x * d.y;
            uv = u.a.zw + d / (ratio * u.b.zw);
            break;
        }
        }
        if (any(uv < 0.0) || any(uv > 1.0)) return 0.0;
        return pic.sample(s, uv);
    }
    """
}
