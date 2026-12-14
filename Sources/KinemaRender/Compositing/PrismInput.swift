import KinemaCore
import Metal
import PrismColorCore
import PrismColorMetal
import Synchronization

/// The timeline uses Rec.709 code values. No display matching is baked into the export.
enum PrismInput {
    static func rgba(width: Int, height: Int) throws -> VideoSourceDescriptor {
        var signal = ColorInfo.rec709.prismSignal
        signal.matrix = .identity
        signal.range = .full
        return try VideoSourceDescriptor(pixelFormat: PixelFormats.rgba16Float, width: width, height: height,
                                         layout: .interleavedRGBA, chroma: .yuv444, packing: .normalizedFloat,
                                         signal: signal, hasAlpha: true)
    }

    static func plan(_ signal: VideoSignalDescription, masteringPeak: Double?) throws -> TransformPlan {
        guard let input = signal.rgbEncoding(), let working = ColorInfo.rec709.prismSignal.rgbEncoding() else {
            throw KinemaError("The picture's color encoding is unsupported.")
        }
        func withTone(_ primaries: RGBEncoding, _ tone: GrayEncoding) throws -> RGBEncoding {
            try RGBEncoding(red: primaries.red, green: primaries.green, blue: primaries.blue, tone: tone)
        }
        guard signal.transfer == .pq || signal.transfer == .hlg else {
            let tone = try GrayEncoding(transfer: .bt709, reference: input.tone.reference)
            return try EncodingConversion(from: input, to: withTone(working, tone)).transformPlan()
        }
        // Render HDR in absolute linear BT.2020, then encode the SDR timeline.
        // Without mastering metadata retain the entire PQ range. The reference
        // HLG display has a 1000 cd/m² peak.
        let pqPeak = min(10000, max(100, masteringPeak ?? 10000))
        let peak = signal.transfer == .hlg ? 1000 : pqPeak
        let wide = ColorPipeline.linearRec2020
        let nits = try GrayEncoding(transfer: .gamma(1), referenceWhite: .candelasPerSquareMetre(1))
        let display = try withTone(wide, nits)
        let sdr = try withTone(working, GrayEncoding(transfer: .bt709, referenceWhite: .candelasPerSquareMetre(100)))
        var stages = try EncodingConversion(from: input, to: signal.transfer == .hlg ? wide : display).transformPlan().stages
        if signal.transfer == .hlg {
            guard let gamma = HLGDisplay.systemGamma(peak: peak) else { throw KinemaError("Invalid HLG display peak.") }
            stages.append(.hlgDisplay(peak: peak, gamma: gamma, inverse: false))
        }
        stages.append(.bt2390ToneMap(try BT2390ToneMap(sourcePeak: peak, targetPeak: 100)))
        stages += try EncodingConversion(from: display, to: sdr).transformPlan().stages
        return try TransformPlan(inputs: 3, stages: stages)
    }

    private struct Key: Hashable {
        let descriptor: VideoSourceDescriptor
        let straight: Bool
        let masteringPeak: Double?
    }

    // Immutable after construction. Metal retains the bound resources during flight.
    private struct Kernel: @unchecked Sendable {
        let pipeline: any MTLComputePipelineState
        let uniforms: VideoUniforms
        let tables: MetalTables

        init(_ key: Key, device: any MTLDevice) throws {
            let kernel = try FusedVideoKernel(descriptor: key.descriptor, plan: plan(key.descriptor.signal, masteringPeak: key.masteringPeak),
                                               alpha: key.straight ? .straight : .associatedEmissive())
            let library = try device.makeLibrary(source: kernel.source, options: VideoUniforms.compileOptions())
            guard let function = library.makeFunction(name: FusedVideoKernel.functionName) else {
                throw KinemaError("Couldn't load the PrismColor video shader.")
            }
            pipeline = try device.makeComputePipelineState(function: function)
            uniforms = kernel.uniforms
            tables = try MetalTables(kernel.program, device: device)
        }
    }

    private static let kernels = Mutex<[(Key, Kernel)]>([])
    static func purge() { kernels.withLock { $0.removeAll() } }

    static func convert(_ descriptor: VideoSourceDescriptor, masteringPeak: Double?, planes: [any MTLTexture], straight: Bool,
                        in context: EffectContext) throws -> any MTLTexture {
        let key = Key(descriptor: descriptor, straight: straight, masteringPeak: masteringPeak)
        let kernel = try kernels.withLock { entries in
            if let i = entries.firstIndex(where: { $0.0 == key }) {
                let hit = entries.remove(at: i)
                entries.append(hit)
                return hit.1
            }
            let new = try Kernel(key, device: context.device.device)
            if entries.count == 16 { entries.removeFirst() }
            entries.append((key, new))
            return new
        }
        let output = try context.makeTexture(width: descriptor.width, height: descriptor.height)
        guard let encoder = context.commandBuffer.makeComputeCommandEncoder() else {
            throw KinemaError("Couldn't start the PrismColor video pass.")
        }
        encoder.setComputePipelineState(kernel.pipeline)
        encoder.setTexture(planes[0], index: 0)
        encoder.setTexture(planes[1], index: 1)
        encoder.setTexture(output, index: 3)
        kernel.tables.bind(to: encoder)
        var uniforms = kernel.uniforms
        encoder.setBytes(&uniforms, length: MemoryLayout<VideoUniforms>.stride, index: 1)
        encoder.dispatchThreads(.init(width: output.width, height: output.height, depth: 1),
                                threadsPerThreadgroup: .init(width: kernel.pipeline.threadExecutionWidth, height: 4, depth: 1))
        encoder.endEncoding()
        return output
    }
}
