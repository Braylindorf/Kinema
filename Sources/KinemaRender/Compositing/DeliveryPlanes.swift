import PrismColorCore
import PrismColorMetal
import CoreVideo
import KinemaCore
import Metal

enum DeliveryPlanes {
    enum Input {
        case working(any MTLTexture)
        case nativeGrade([any MTLTexture], PrimaryCorrection.Uniforms)
    }

    private struct Pipelines {
        let working: any MTLComputePipelineState
        let nativeGrade: any MTLComputePipelineState
    }

    private static let pipelines = Result<Pipelines, any Error> {
        let device = try RenderDevice.shared().device
        let library = try device.makeLibrary(source: source, options: VideoUniforms.compileOptions())
        func pipeline(_ name: String) throws -> any MTLComputePipelineState {
            guard let write = library.makeFunction(name: name) else {
                throw KinemaError("Couldn't find the GPU encoder input shader.")
            }
            return try device.makeComputePipelineState(function: write)
        }
        return try Pipelines(working: pipeline("kinema_delivery_planes"), nativeGrade: pipeline("kinema_delivery_grade"))
    }

    static func encode(_ input: Input, into buffer: CVPixelBuffer, tenBit: Bool, in context: EffectContext) throws {
        let luma = try context.device.surfaceTexture(for: buffer, plane: 0,
                                                     format: tenBit ? .r16Unorm : .r8Unorm, usage: .shaderWrite)
        let chroma = try context.device.surfaceTexture(for: buffer, plane: 1,
                                                       format: tenBit ? .rg16Unorm : .rg8Unorm, usage: .shaderWrite)
        let available = try pipelines.get()
        guard let encoder = context.commandBuffer.makeComputeCommandEncoder() else {
            throw KinemaError("Couldn't start the GPU encoder input pass.")
        }
        let shader: any MTLComputePipelineState
        switch input {
        case .working(let picture):
            shader = available.working
            encoder.setTexture(picture, index: 0)
        case .nativeGrade(let planes, var grade):
            shader = available.nativeGrade
            for (index, plane) in planes.enumerated() { encoder.setTexture(plane, index: index) }
            encoder.setBytes(&grade, length: MemoryLayout<PrimaryCorrection.Uniforms>.size, index: 1)
        }
        encoder.setComputePipelineState(shader)
        encoder.setTexture(luma, index: 2)
        encoder.setTexture(chroma, index: 3)
        var range = tenBit ? ten : eight
        encoder.setBytes(&range, length: MemoryLayout<RangeUniforms>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: chroma.width, height: chroma.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: shader.threadExecutionWidth, height: 4, depth: 1))
        encoder.endEncoding()
    }

    struct RangeUniforms {
        let pedestal: SIMD3<Float>
        let excursion: SIMD3<Float>
        let unit: Float

        init(bits: Int) throws {
            let range = try VideoRangeTransform(range: .narrow, packing: bits == 8 ? .native(bits: 8) : .msbPacked(bits: 10))
            let zero = try range.quantize(.zero)
            let extent = try range.quantize(.init(1, 0.5, 0.5)) &- zero
            pedestal = SIMD3<Float>(zero)
            excursion = SIMD3<Float>(extent) * SIMD3(1, 2, 2)
            unit = Float(range.encode(.zero).x) / pedestal.x
        }
    }
    private static let eight = try! RangeUniforms(bits: 8)
    private static let ten = try! RangeUniforms(bits: 10)

    // ITU-R BT.709 non-constant-luminance Y′CbCr, video range. The box average locates each
    // 4:2:0 chroma sample at the center of its 2×2 luma block. Apple P010 stores codes in bits 15–6.
    private static let source = ShaderPrelude.source + LayerShaders.source + """

    struct DeliveryRange { float3 pedestal, excursion; float unit; };
    static void deliveryBlock(thread const float3 *pixels, texture2d<float, access::write> luma,
                              texture2d<float, access::write> chroma, constant DeliveryRange &range, uint2 cell) {
        float2 sum = 0;
        for (uint i = 0; i < 4; ++i) {
            uint2 p = cell * 2 + uint2(i & 1, i >> 1);
            float3 c = saturate(pixels[i]);
            float3 ycc = kinema_ycc(c);
            sum += ycc.yz;
            luma.write(float4(round(range.pedestal.x + range.excursion.x * ycc.x) * range.unit), p);
        }
        float2 uv = clamp(sum * 0.25, -0.5, 0.5);
        chroma.write(float4(round(range.pedestal.yz + range.excursion.yz * uv) * range.unit, 0, 0), cell);
    }

    kernel void kinema_delivery_planes(texture2d<float, access::read> picture [[texture(0)]],
                                       texture2d<float, access::write> luma [[texture(2)]],
                                       texture2d<float, access::write> chroma [[texture(3)]],
                                       constant DeliveryRange &range [[buffer(0)]], uint2 cell [[thread_position_in_grid]]) {
        float3 pixels[4];
        for (uint i = 0; i < 4; ++i)
            pixels[i] = picture.read(cell * 2 + uint2(i & 1, i >> 1)).rgb;
        deliveryBlock(pixels, luma, chroma, range, cell);
    }

    kernel void kinema_delivery_grade(texture2d<float, access::read> picture [[texture(0)]], texture2d<float> sourceChroma [[texture(1)]],
                                      texture2d<float, access::write> luma [[texture(2)]],
                                      texture2d<float, access::write> chroma [[texture(3)]],
                                      constant DeliveryRange &range [[buffer(0)]], constant PrimaryUniforms &u [[buffer(1)]],
                                      uint2 cell [[thread_position_in_grid]]) {
        float3 pixels[4];
        float2 inverseSize = 1 / float2(luma.get_width(), luma.get_height());
        for (uint i = 0; i < 4; ++i) {
            float2 center = float2(cell * 2 + uint2(i & 1, i >> 1)) + 0.5;
            float4 rgb = nativeColor(center * inverseSize, picture, sourceChroma, u.source);
            pixels[i] = float3(primaryGrade(rgb, u).rgb);
        }
        deliveryBlock(pixels, luma, chroma, range, cell);
    }
    """
}
