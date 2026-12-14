import Foundation
import KinemaCore
import Metal

struct BlurEffect: VideoEffect {
    enum Kind: UInt32 {
        case gaussian, box, directional, radial, zoom, camera, sharpen, unsharp
    }

    let kind: Kind
    let descriptor: EffectDescriptor

    init(_ kind: Kind, _ id: String, _ name: String, radius: Double, extra: [ParameterSpec] = []) {
        self.kind = kind
        descriptor = EffectDescriptor(id: id, name: name, category: "Blur & Sharpen", kind: .video,
                                      parameters: [.slider("radius", "Radius", min: 0, max: 400, default: radius, unit: "px")] + extra)
    }

    private static let axes: [ParameterSpec] = [
        .renderChoice("axis", "Dimensions", ["Both", "Horizontal", "Vertical"]),
        .renderToggle("repeatEdge", "Repeat Edge Pixels", true),
    ]
    private static let gaussian = Self(.gaussian, "blur.gaussian", "Gaussian Blur", radius: 12, extra: axes)
    static let all = [
        gaussian,
        Self(.box, "blur.box", "Box Blur", radius: 8, extra: axes),
        Self(.directional, "blur.directional", "Directional Blur", radius: 20,
             extra: [.renderAngle(), .renderToggle("repeatEdge", "Repeat Edge Pixels", true)]),
        Self(.radial, "blur.radial", "Radial Blur", radius: 48, extra: [.renderPoint("center", "Center")]),
        Self(.zoom, "blur.zoom", "Zoom Blur", radius: 36, extra: [.renderPoint("center", "Center")]),
        Self(.camera, "blur.camera", "Camera Blur", radius: 8, extra: [.renderToggle("repeatEdge", "Repeat Edge Pixels", true)]),
        Self(.sharpen, "sharpen.sharpen", "Sharpen", radius: 1.5, extra: [.renderPercent("amount", "Amount", 60)]),
        Self(.unsharp, "sharpen.unsharp", "Unsharp Mask", radius: 12,
             extra: [.renderPercent("amount", "Amount", 75), .renderPercent("threshold", "Threshold", 0)]),
    ]

    func isIdentity(_ params: [String: ParamValue]) -> Bool {
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        return p.number("radius") == 0 || ((kind == .sharpen || kind == .unsharp) && p.number("amount") == 0)
    }

    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext) throws -> any MTLTexture {
        if isIdentity(params) { return input }
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        let radius = p.number("radius") * Float(context.renderScale)
        let repeatEdge = p.toggle("repeatEdge")
        switch kind {
        case .gaussian, .box:
            return try Self.blur(input, radius: radius, axis: p.choice("axis"), box: kind == .box, repeatEdge: repeatEdge, in: context)
        case .sharpen, .unsharp:
            let blurred = try Self.blur(input, radius: radius, axis: 0, box: false, repeatEdge: true, in: context)
            return try context.run(Self.pipeline("kinema_sharpen", context.device), inputs: [input, blurred],
                                   uniforms: SIMD2(p.number("amount"), p.number("threshold")) / 100)
        case .directional, .radial, .zoom, .camera:
            let radians = p.number("angle") * .pi / 180
            let center = p.point("center")
            let uniforms = Motion(radius: radius, kind: kind.rawValue, repeatEdge: repeatEdge ? 1 : 0,
                                  direction: SIMD2(cos(radians), sin(radians)), center: center)
            return try context.run(Self.pipeline("kinema_blur_motion", context.device), inputs: [input], uniforms: uniforms)
        }
    }

    private struct Motion {
        var radius: Float
        var kind: UInt32
        var repeatEdge: UInt32
        var direction: SIMD2<Float>
        var center: SIMD2<Float>
    }

    // Each uniform tap is (offset in pixels, normalized weight), packed as eight float2s.
    struct Taps {
        var step: SIMD2<Float>
        var count: UInt32
        var repeatEdge: UInt32
        var taps: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>,
                   SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) = (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)
    }

    static func blur(_ input: any MTLTexture, radius: Float, axis: Int = 0, box: Bool = false,
                     repeatEdge: Bool = true, in context: EffectContext) throws -> any MTLTexture {
        guard radius >= 0.01 else { return input }
        var working = input
        let area = try context.device.pipeline(fragment: "kinema_area", source: LayerShaders.source)
        func reduce(_ horizontal: Bool) throws -> (any MTLTexture, Float) {
            let original = horizontal ? input.width : input.height
            var pixels = horizontal ? working.width : working.height
            var effective = radius * Float(pixels) / Float(original)
            var result = working
            while effective > 14, pixels > 1 {
                pixels = (pixels + 1) / 2
                let w = horizontal ? pixels : result.width
                let h = horizontal ? result.height : pixels
                let ratio = SIMD2(Float(result.width) / Float(w), Float(result.height) / Float(h))
                result = try context.run(area, inputs: [result], uniforms: ratio, width: w, height: h)
                effective = radius * Float(pixels) / Float(original)
            }
            return (result, min(effective, 14))
        }
        var rx: Float = 0, ry: Float = 0
        if axis != 2 { (working, rx) = try reduce(true) }
        if axis != 1 { (working, ry) = try reduce(false) }

        func pass(_ radius: Float, step: SIMD2<Float>) throws -> any MTLTexture {
            try context.run(pipeline("kinema_blur_separable", context.device), inputs: [working],
                            uniforms: taps(radius, step: step, box: box, repeatEdge: repeatEdge))
        }
        if axis != 2 { working = try pass(rx, step: SIMD2(1 / Float(working.width), 0)) }
        if axis != 1 { working = try pass(ry, step: SIMD2(0, 1 / Float(working.height))) }
        if working.width != input.width || working.height != input.height {
            let copy = try context.device.pipeline(fragment: "kinema_copy_fragment", source: "")
            working = try context.run(copy, inputs: [working], width: input.width, height: input.height)
        }
        return working
    }

    struct FinalLayerPass {
        let taps: Taps
        let opacity: Float
    }

    /// A small two-axis Gaussian can draw its vertical pass directly into the layer blend.
    /// Larger radii and one-axis effects keep their usual path.
    struct LayerPass {
        let radius: Float
        let repeatEdge: Bool
        let opacity: Float

        init?(_ layer: CompositionLayer, scale: Double) {
            guard let effect = layer.effects.last, effect.typeID == "blur.gaussian" else { return nil }
            let values = EffectParameters(specs: gaussian.descriptor.parameters, values: effect.params)
            radius = values.number("radius") * Float(scale)
            guard (0.01...14).contains(radius), values.choice("axis") == 0 else { return nil }
            repeatEdge = values.toggle("repeatEdge")
            opacity = Float(min(layer.opacity, 1))
        }

        func prepare(_ input: any MTLTexture, in context: EffectContext) throws -> (any MTLTexture, FinalLayerPass) {
            let horizontal = try blur(input, radius: radius, axis: 1, repeatEdge: repeatEdge, in: context)
            let vertical = taps(radius, step: SIMD2(0, 1 / Float(horizontal.height)), box: false, repeatEdge: repeatEdge)
            return (horizontal, FinalLayerPass(taps: vertical, opacity: opacity))
        }
    }

    private static func taps(_ radius: Float, step: SIMD2<Float>, box: Bool, repeatEdge: Bool) -> Taps {
        let extent = min(14, max(1, Int(ceil(radius))))
        let sigma = max(radius / 3, 0.1)
        func weight(_ offset: Int) -> Float {
            let distance = Float(offset)
            if box { return clamp(radius + 0.5 - distance, 0, 1) }
            return exp(-0.5 * (distance / sigma) * (distance / sigma))
        }
        let norm = (1...extent).reduce(weight(0)) { $0 + 2 * weight($1) }
        var uniforms = Taps(step: step, count: UInt32((extent + 1) / 2 + 1), repeatEdge: repeatEdge ? 1 : 0)
        withUnsafeMutableBytes(of: &uniforms.taps) { bytes in
            let taps = bytes.bindMemory(to: SIMD2<Float>.self)
            taps[0] = SIMD2(0, weight(0) / norm)
            // Pair adjacent positive taps with one linear sample, and mirror them in the shader.
            for i in 1..<Int(uniforms.count) {
                let x = i * 2 - 1
                let a = weight(x), b = x < extent ? weight(x + 1) : 0
                taps[i] = SIMD2(Float(x) + b / max(a + b, 1e-20), (a + b) / norm)
            }
        }
        return uniforms
    }

    static func layerPipeline(_ device: RenderDevice, quantize: Bool = false) throws -> any MTLRenderPipelineState {
        try device.renderPipeline(fragment: "kinema_blur_layer", source: shader,
                                  format: RenderDevice.workingFormat, sourceOver: true, quantizationAttachment: quantize)
    }

    private static func clamp(_ x: Float, _ lo: Float, _ hi: Float) -> Float { min(max(x, lo), hi) }

    static func warmUp(_ device: RenderDevice) throws {
        _ = try layerPipeline(device)
        for name in ["kinema_blur_separable", "kinema_blur_motion", "kinema_sharpen"] { _ = try pipeline(name, device) }
    }

    private static func pipeline(_ name: String, _ device: RenderDevice) throws -> any MTLRenderPipelineState {
        try device.pipeline(fragment: name, source: shader)
    }

    private static let shader = """
    constexpr sampler blurZero(address::clamp_to_zero, filter::linear);
    static float4 blurRead(texture2d<float> image, sampler s, float2 uv, uint repeatEdge) {
        return repeatEdge ? image.sample(s, uv) : image.sample(blurZero, uv);
    }
    struct BlurTaps { float2 step; uint count, repeatEdge; float2 taps[8]; };
    // Select the addressing mode once per pass. Expose the bounded pairs to
    // the compiler so independent filtered reads can overlap.
    static float4 pairedSamples(float2 uv, texture2d<half> image, sampler s, constant BlurTaps &u) {
        float4 sum = u.taps[0].y * float4(image.sample(s, uv));
        #pragma unroll
        for (uint i = 1; i < 8; ++i) {
            if (i >= u.count) break;
            float2 delta = u.step * u.taps[i].x;
            half4 before = image.sample(s, uv - delta);
            half4 after = image.sample(s, uv + delta);
            sum += u.taps[i].y * (float4(before) + float4(after));
        }
        return sum;
    }
    static float4 separableBlur(float2 uv, texture2d<half> image, sampler s, constant BlurTaps &u) {
        if (u.repeatEdge) return pairedSamples(uv, image, s, u);
        return pairedSamples(uv, image, blurZero, u);
    }

    fragment float4 kinema_blur_separable(KinemaVertex in [[stage_in]], texture2d<half> image [[texture(0)]],
                                          sampler s [[sampler(0)]], constant BlurTaps &u [[buffer(0)]]) {
        return separableBlur(in.uv, image, s, u);
    }

    struct BlurLayer { BlurTaps taps; float opacity; };
    fragment float4 kinema_blur_layer(KinemaVertex in [[stage_in]], texture2d<half> image [[texture(0)]],
                                     sampler s [[sampler(0)]], constant BlurLayer &u [[buffer(0)]]) {
        return float4(half4(separableBlur(in.uv, image, s, u.taps))) * u.opacity;
    }

    struct BlurMotion { float radius; uint kind, repeatEdge; float2 direction, center; };
    fragment float4 kinema_blur_motion(KinemaVertex in [[stage_in]], texture2d<float> image [[texture(0)]],
                                       sampler s [[sampler(0)]], constant BlurMotion &u [[buffer(0)]]) {
        float2 size = float2(image.get_width(), image.get_height());
        float2 v = (in.uv - u.center) * size;
        float4 sum = 0.0;
        uint count = min(uint(ceil(u.radius)) * 2 + 1, 33u);
        count = max(count, 3u);
        for (uint i = 0; i < count; ++i) {
            float t = 2.0 * float(i) / float(count - 1) - 1.0;
            float2 uv = in.uv;
            if (u.kind == 2) uv += u.direction * t * u.radius / size;
            else if (u.kind == 3) {
                float angle = t * u.radius * 2.0 / size.y;
                float sn = sin(angle), cs = cos(angle);
                uv = u.center + float2(cs * v.x - sn * v.y, sn * v.x + cs * v.y) / size;
            } else if (u.kind == 4) uv += v * (t * u.radius * 2.0 / size.y) / size;
            else {
                // Equal-area disk samples at the golden angle approximate a circular aperture.
                float theta = float(i) * 2.39996323;
                uv += float2(cos(theta), sin(theta)) * sqrt(float(i) / float(count - 1)) * u.radius / size;
            }
            sum += blurRead(image, s, uv, u.repeatEdge || u.kind == 3 || u.kind == 4);
        }
        return sum / float(count);
    }

    fragment float4 kinema_sharpen(KinemaVertex in [[stage_in]], texture2d<float> image [[texture(0)]],
                                   texture2d<float> blur [[texture(1)]], sampler s [[sampler(0)]],
                                   constant float2 &settings [[buffer(0)]]) {
        float4 original = kinema_unpremultiply(image.sample(s, in.uv));
        float3 difference = original.rgb - kinema_unpremultiply(blur.sample(s, in.uv)).rgb;
        if (max(abs(difference.r), max(abs(difference.g), abs(difference.b))) >= settings.y)
            original.rgb += difference * settings.x;
        return kinema_premultiply(original);
    }
    """
}
