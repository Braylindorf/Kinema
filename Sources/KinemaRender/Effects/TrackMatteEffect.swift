import KinemaCore
import Metal

struct TrackMatteEffect: VideoEffect {
    let descriptor = EffectDescriptor(id: "matte.track", name: "Track Matte", category: "Channel & Matte", kind: .video,
        parameters: [.renderChoice("channel", "Channel", ["Alpha", "Luma"]),
                     .renderToggle("invert", "Invert", false),
                     .renderPercent("amount", "Amount", 100)])

    struct Backdrop {
        var texture: any MTLTexture
        var xAxis: SIMD2<Float>
        var yAxis: SIMD2<Float>
        var origin: SIMD2<Float>
    }

    private struct Uniforms {
        var xAxis: SIMD2<Float>
        var yAxis: SIMD2<Float>
        var origin: SIMD2<Float>
        var amount: Float
        var luma: UInt32
        var invert: UInt32
    }

    func isIdentity(_ params: [String: ParamValue]) -> Bool { number("amount", in: params) == 0 }

    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext) throws -> any MTLTexture {
        guard let matte = context.trackMatte, !isIdentity(params) else { return input }
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        let uniforms = Uniforms(xAxis: matte.xAxis, yAxis: matte.yAxis, origin: matte.origin,
                                amount: p.number("amount") / 100, luma: UInt32(p.choice("channel")),
                                invert: p.toggle("invert") ? 1 : 0)
        return try context.run(Self.pipeline(context.device), inputs: [input, matte.texture], uniforms: uniforms)
    }

    static func warmUp(_ device: RenderDevice) throws { _ = try pipeline(device) }
    private static func pipeline(_ device: RenderDevice) throws -> any MTLRenderPipelineState {
        try device.pipeline(fragment: "kinema_track_matte", source: """
            struct MatteUniforms { float2 xAxis, yAxis, origin; float amount; uint luma, invert; };
            constexpr sampler matteSampler(address::clamp_to_zero, filter::linear);
            fragment float4 kinema_track_matte(KinemaVertex in [[stage_in]], texture2d<float> pic [[texture(0)]],
                                              texture2d<float> matte [[texture(1)]], sampler s [[sampler(0)]],
                                              constant MatteUniforms &u [[buffer(0)]]) {
                float2 uv = u.origin + u.xAxis * in.uv.x + u.yAxis * in.uv.y;
                float4 m = matte.sample(matteSampler, uv);
                float coverage = saturate(u.luma ? kinema_luma(m.rgb) : m.a);
                if (u.invert) coverage = 1.0 - coverage;
                return pic.sample(s, in.uv) * mix(1.0, coverage, u.amount);
            }
            """)
    }
}
