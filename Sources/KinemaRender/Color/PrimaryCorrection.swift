import KinemaCore
import PrismColorCore
import Synchronization

/// Fuse Prism's linear exposure and code-value corrections into a native layer
/// draw. More general plans (including white balance) use GradeProgram.
struct PrimaryCorrection {
    private static let specs = ColorEffects.all.first { $0.descriptor.id == "color.lumetri" }!.descriptor.parameters
    private static let controls = Set(["exposure", "contrast", "pivot", "saturation"])
    private static let otherControls = specs.filter { !controls.contains($0.id) }
    private static let cache = Mutex<[([String: ParamValue], Coefficients)]>([])

    struct Coefficients {
        let exposure: SIMD3<Float>
        let red, green, blue, offset: SIMD3<Float>

        init?(_ grade: PrismGrade) {
            guard let light = try? grade.linearGrade(),
                  case .primaryGrade(let contrast) = try? grade.contrast(),
                  case .primaryGrade(let saturation) = try? grade.saturation() else { return nil }
            // A stop change is a diagonal scale in linear light. Code-value
            // contrast followed by saturation is affine. Evaluate the origin
            // and unit vectors once, with Prism's CPU reference, per setting.
            exposure = .init(light.evaluate(.one))
            func apply(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
                saturation.evaluate(contrast.evaluate(rgb))
            }
            let zero = apply(.zero)
            red = .init(apply(.init(1, 0, 0)) - zero)
            green = .init(apply(.init(0, 1, 0)) - zero)
            blue = .init(apply(.init(0, 0, 1)) - zero)
            offset = .init(zero)
        }
    }

    private let coefficients: Coefficients
    init?(_ effect: ResolvedEffect) {
        guard effect.typeID == "color.lumetri" else { return nil }
        let params = effect.params
        guard Self.otherControls.allSatisfy({ (params[$0.id] ?? $0.defaultValue) == $0.defaultValue }) else { return nil }
        if let hit = Self.cache.withLock({ $0.first { $0.0 == params }?.1 }) {
            coefficients = hit
            return
        }
        guard let value = Coefficients(PrismGrade(params, specs: Self.specs)) else { return nil }
        coefficients = value
        Self.cache.withLock {
            if $0.count == 8 { $0.removeFirst() }
            $0.append((params, value))
        }
    }

    struct Uniforms {
        let source: SourceConversion.Uniforms
        let grade: Coefficients
        let opacity: Float
    }

    func uniforms(for source: SourceConversion, opacity: Float = 1) -> Uniforms {
        Uniforms(source: source.uniforms, grade: coefficients, opacity: opacity)
    }

    static let shader = """
    struct PrimaryUniforms { SourceUniforms source; float3 exposure, red, green, blue, offset; float opacity; };

    static half4 primaryGrade(float4 value, constant PrimaryUniforms &u) {
        float3 c = float3(half3(value.rgb));
        c = kinema_from_linear(kinema_to_linear(c) * u.exposure);
        return half4(half3(float3x3(u.red, u.green, u.blue) * c + u.offset), 1);
    }

    // The native path is always bi-planar. Use GPU bilinear filtering at
    // Prism's sample positions, keeping the same matrix and edge extension.
    static float4 nativeColor(float2 uv, texture2d<float, access::read> picture, texture2d<float> chroma,
                              constant SourceUniforms &u) {
        constexpr sampler linear(coord::pixel, address::clamp_to_edge, filter::linear);
        uint2 p = sourcePosition(uv, u);
        float2 scale = float2(u.source.chroma == 0 ? 1 : 2, u.source.chroma == 2 ? 2 : 1);
        float2 pos = (float2(p) - u.source.chromaOffset) / scale + 0.5;
        float4 v = float4(picture.read(p).r, chroma.sample(linear, pos).rg, 1);
        return sourceRGB(v, u);
    }

    fragment half4 kinema_source_grade(KinemaVertex in [[stage_in]], texture2d<float, access::read> picture [[texture(0)]],
                                       texture2d<float> chroma [[texture(1)]],
                                       constant PrimaryUniforms &u [[buffer(0)]]) {
        return primaryGrade(nativeColor(in.uv, picture, chroma, u.source), u);
    }
    fragment float4 kinema_source_grade_over(KinemaVertex in [[stage_in]], texture2d<float, access::read> picture [[texture(0)]],
                                            texture2d<float> chroma [[texture(1)]],
                                            constant PrimaryUniforms &u [[buffer(0)]]) {
        return float4(primaryGrade(nativeColor(in.uv, picture, chroma, u.source), u)) * u.opacity;
    }
    fragment float4 kinema_source_grade_output(KinemaVertex in [[stage_in]], texture2d<float, access::read> picture [[texture(0)]],
                                               texture2d<float> chroma [[texture(1)]],
                                               constant PrimaryUniforms &u [[buffer(0)]]) {
        return quantize(float4(primaryGrade(nativeColor(in.uv, picture, chroma, u.source), u)), in.position.xy);
    }
    """
}
