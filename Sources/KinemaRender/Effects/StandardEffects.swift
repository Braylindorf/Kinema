// OWNER: Render workstream. The effects that aren't colour: blur and sharpen, stylize, distort, keying
// helpers, generators. `Invert` is the worked example of the effect contract; add the rest beside it.
import Foundation
import KinemaCore
import Metal

public enum StandardEffects {
    public static let all: [any VideoEffect] = [InvertEffect(), TimecodeEffect(), TrackMatteEffect()]
        + BlurEffect.all + DistortionEffect.all + PictureEffect.all
}

struct InvertEffect: VideoEffect {
    let descriptor = EffectDescriptor(
        id: "stylize.invert", name: "Invert", category: "Stylize", kind: .video,
        parameters: [.slider("amount", "Amount", min: 0, max: 100, default: 100, unit: "%")])

    private struct Uniforms {
        var amount: Float
    }

    fileprivate static let source = """
    struct InvertUniforms { float amount; };

    fragment float4 kinema_invert_fragment(KinemaVertex in [[stage_in]], texture2d<float> source [[texture(0)]],
                                           sampler s [[sampler(0)]], constant InvertUniforms &u [[buffer(0)]]) {
        float4 c = kinema_unpremultiply(source.sample(s, in.uv));
        c.rgb = mix(c.rgb, 1.0 - c.rgb, u.amount);
        return kinema_premultiply(c);
    }
    """

    func isIdentity(_ params: [String: ParamValue]) -> Bool { number("amount", in: params) == 0 }

    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext) throws -> any MTLTexture {
        if isIdentity(params) { return input }
        let pipeline = try context.device.pipeline(fragment: "kinema_invert_fragment", source: Self.source)
        return try context.run(pipeline, inputs: [input], uniforms: Uniforms(amount: number("amount", in: params) / 100))
    }
}

extension StandardEffects {
    static func warmUp(_ device: RenderDevice) throws {
        _ = try device.pipeline(fragment: "kinema_invert_fragment", source: InvertEffect.source)
        try BlurEffect.warmUp(device)
        try DistortionEffect.warmUp(device)
        try PictureEffect.warmUp(device)
        try TimecodeEffect.warmUp(device)
        try TrackMatteEffect.warmUp(device)
    }
}
