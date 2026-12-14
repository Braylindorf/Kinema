import CoreVideo
import KinemaCore
import Metal
import PrismColorCore
import PrismColorMetal
import PrismColorVideo

/// Source planes stay on the decoder's IOSurface. The native path folds Prism's
/// signal matrix into the layer draw. Other encodings use its fused video kernel.
struct SourceConversion {
    struct Uniforms {
        var source: VideoSourceUniforms
        var red: SIMD4<Float> = .zero
        var green: SIMD4<Float> = .zero
        var blue: SIMD4<Float> = .zero
        var rotation: UInt32
        var straight: UInt32
        // Metal rounds nested structs to their alignment before the opacity field.
        var padding: SIMD2<UInt32> = .zero
    }

    let planes: [any MTLTexture]
    let uniforms: Uniforms
    let size: PixelSize
    private let descriptor: VideoSourceDescriptor
    private let convert: Bool
    private let masteringPeak: Double?
    var canFuse: Bool { !convert && descriptor.layout == .biPlanarYCbCr }

    init(_ frame: VideoFrame, device: RenderDevice) throws {
        let format = frame.pixelFormat
        let info = MetalVideoBridge.formatInfo(for: format)
        // BGRA8 is already swizzled to RGBA by Metal and needs no range decode.
        guard format == PixelFormats.bgra8 || info != nil else {
            throw KinemaError("The picture uses an unsupported pixel format.")
        }
        let rgb = info == nil || info?.layout == .interleavedRGBA
        var signal = frame.color.prismSignal
        let metadata = try? VideoColorBridge.metadata(of: frame.pixelBuffer)
        let tags = metadata?.signal
        masteringPeak = metadata?.masteringDisplay?.maxLuminanceCandelas
        // Resolve coding from the decoded surface. A decoder can change range and
        // packing even when the file metadata says full range.
        signal.range = info?.range ?? .full
        if rgb {
            signal.matrix = .identity
        } else {
            signal.chromaLocation = tags?.chromaLocation
        }
        // Retain CICP distinctions that an older project's ColorInfo cannot store.
        if signal.primaries == .bt601_525, tags?.primaries == .bt601_625 { signal.primaries = .bt601_625 }
        if signal.primaries == .p3D65, tags?.primaries == .dciP3 { signal.primaries = .dciP3 }
        if signal.matrix == .bt2020NonConstant, tags?.matrix == .bt2020Constant { signal.matrix = .bt2020Constant }
        let descriptor = try VideoSourceDescriptor(
            pixelFormat: format, width: frame.size.width, height: frame.size.height,
            layout: info?.layout ?? .interleavedRGBA, chroma: info?.chroma ?? .yuv444,
            packing: info?.packing ?? .native(bits: 8), signal: signal, hasAlpha: info?.hasAlpha ?? true)
        self.descriptor = descriptor
        let turns = (frame.rotationDegrees / 90 % 4 + 4) % 4
        size = turns.isMultiple(of: 2) ? frame.size : PixelSize(width: frame.size.height, height: frame.size.width)
        let alpha = rgb ? CVBufferCopyAttachment(frame.pixelBuffer, kCVImageBufferAlphaChannelModeKey, nil) as? String : nil
        let straight = alpha == (kCVImageBufferAlphaChannelMode_StraightAlpha as String)
        var u = Uniforms(source: VideoSourceUniforms(descriptor), rotation: UInt32(turns), straight: straight ? 1 : 0)
        if rgb {
            let texture = try device.makeTexture(from: frame)
            planes = [texture, texture]
        } else {
            guard let info, info.layout == .biPlanarYCbCr else {
                throw KinemaError("The decoder must supply a two-plane video picture.")
            }
            planes = try info.planePixelFormats.enumerated().map {
                try device.texture(for: frame.pixelBuffer, plane: $0.offset, format: $0.element)
            }
        }
        let stages = try descriptor.signalStages()
        if stages.count == 1, case let .matrix(r, g, b) = stages[0] {
            u.red = r
            u.green = g
            u.blue = b
        }
        convert = signal.primaries != .bt709 || signal.transfer != .bt709 || stages.count > 1
        uniforms = u
    }

    func texture(at desiredSize: PixelSize, in context: EffectContext) throws -> any MTLTexture {
        var u = uniforms
        var inputs = planes
        if convert {
            let rgb = try PrismInput.convert(descriptor, masteringPeak: masteringPeak, planes: planes, straight: u.straight != 0, in: context)
            inputs = [rgb, rgb]
            u.source = VideoSourceUniforms(try PrismInput.rgba(width: rgb.width, height: rgb.height))
        }
        if !canFuse && u.rotation == 0 && u.straight == 0 {
            return try context.reduce(inputs[0], toward: desiredSize)
        }
        // Associate straight pixels at native centers before the area filter.
        let pipeline = try context.device.pipeline(fragment: "kinema_source", source: LayerShaders.source)
        let picture = try context.run(pipeline, inputs: inputs, uniforms: u, width: size.width, height: size.height)
        return try context.reduce(picture, toward: desiredSize)
    }

    static let shader = VideoUniforms.mslSource + VideoSourceKernel.fetchSource + """
    struct SourceUniforms {
        PrismVideoSource source;
        float4 red, green, blue;
        uint rotation, straight;
    };
    static uint2 sourcePosition(float2 uv, constant SourceUniforms &u) {
        if (u.rotation == 1) uv = float2(uv.y, 1.0 - uv.x);
        if (u.rotation == 2) uv = 1.0 - uv;
        if (u.rotation == 3) uv = float2(1.0 - uv.y, uv.x);
        return min(uint2(uv * float2(u.source.size)), u.source.size - 1);
    }
    static float4 sourceRGB(float4 v, constant SourceUniforms &u) {
        return float4(dot(u.red, v), dot(u.green, v), dot(u.blue, v), 1);
    }
    static float4 sourceColor(float2 uv, texture2d<float,access::read> picture, texture2d<float,access::read> chroma,
                              constant SourceUniforms &u) {
        uint2 p = sourcePosition(uv, u);
        float4 v = prismFetchSource(picture, chroma, u.source, p);
        if (u.source.hasAlpha) return u.straight ? kinema_premultiply(v) : v;
        return sourceRGB(v, u);
    }
    fragment float4 kinema_source(KinemaVertex in [[stage_in]], texture2d<float,access::read> picture [[texture(0)]],
                                 texture2d<float,access::read> chroma [[texture(1)]],
                                 constant SourceUniforms &u [[buffer(0)]]) {
        return sourceColor(in.uv, picture, chroma, u);
    }

    """
}
