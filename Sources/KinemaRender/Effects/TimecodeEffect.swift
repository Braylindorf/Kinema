import Foundation
import KinemaCore
import Metal

struct TimecodeEffect: VideoEffect {
    let descriptor = EffectDescriptor(id: "generate.timecode", name: "Timecode Burn-In", category: "Generate", kind: .video,
        parameters: [.renderChoice("rate", "Frame Rate", ["23.976", "24", "25", "29.97 DF", "30", "50", "59.94 DF", "60"], 4),
                     .renderPoint("position", "Position", 0.5, 0.9),
                     .renderPercent("size", "Text Size", 5),
                     .renderColor("color", "Text Color", .white),
                     .renderPercent("amount", "Opacity", 100)])

    func isIdentity(_ params: [String: ParamValue]) -> Bool {
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        return p.number("size") == 0 || p.number("amount") == 0 || p.color("color").w == 0
    }

    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext) throws -> any MTLTexture {
        if isIdentity(params) { return input }
        let p = EffectParameters(specs: descriptor.parameters, values: params)
        let rate = FrameRate.common[p.choice("rate")]
        let text = Timecode.string(for: context.time, rate: rate)
        let font = max(1, min(Float(input.height) * p.number("size") / 100, 512))
        let size = PixelSize(width: Int(ceil(font * Float(text.count + 2))), height: Int(ceil(font * 2.1)))
        var layer = TitleLayer(id: Self.layerID, kind: .text(text))
        layer.fontName = "Menlo"
        layer.fontSize = Double(font) / Double(size.height)
        let color = p.color("color")
        layer.fill = RGBAColor(red: Double(color.x), green: Double(color.y), blue: Double(color.z), alpha: Double(color.w))
        layer.backgroundColor = RGBAColor(red: 0, green: 0, blue: 0, alpha: 0.65)
        layer.backgroundPadding = 0.08
        let label = try Self.labels.texture(for: TitleDocument(layers: [layer]), size: size, device: context.device)
        let position = p.point("position")
        var uniforms = Uniforms(rect: .zero, opacity: p.number("amount") / 100)
        let width = Float(size.width) / Float(input.width), height = Float(size.height) / Float(input.height)
        uniforms.rect = SIMD4(position.x - width / 2, position.y - height / 2, width, height)
        return try context.run(Self.pipeline(context.device), inputs: [input, label], uniforms: uniforms)
    }

    private struct Uniforms { var rect: SIMD4<Float>; var opacity: Float }
    private static let labels = TitleTextures()
    private static let layerID = UUID()

    static func warmUp(_ device: RenderDevice) throws { _ = try pipeline(device) }
    private static func pipeline(_ device: RenderDevice) throws -> any MTLRenderPipelineState {
        try device.pipeline(fragment: "kinema_timecode", source: """
            struct TimecodeUniforms { float4 rect; float opacity; };
            fragment float4 kinema_timecode(KinemaVertex in [[stage_in]], texture2d<float> pic [[texture(0)]],
                                            texture2d<float> label [[texture(1)]], sampler s [[sampler(0)]],
                                            constant TimecodeUniforms &u [[buffer(0)]]) {
                float4 p = pic.sample(s, in.uv);
                float2 uv = (in.uv - u.rect.xy) / u.rect.zw;
                if (any(uv < 0.0) || any(uv > 1.0)) return p;
                float4 f = label.sample(s, uv) * u.opacity;
                return f + p * (1.0 - f.a);
            }
            """)
    }
}
