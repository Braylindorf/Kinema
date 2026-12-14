import PrismColorCore
import PrismColorMetal
import CoreVideo
import Foundation
import KinemaCore
@preconcurrency import Metal

// Each layout owns tracked bins, a background texture and a pool of output surfaces.
// A separate Metal queue keeps picture submissions independent of the analysis passes.
final class ScopeEngine: @unchecked Sendable {
    let gpu: RenderDevice
    private let queue: any MTLCommandQueue
    private let submission = DispatchQueue(label: "Kinema scope analysis", qos: .utility)
    private let sample: any MTLRenderPipelineState
    private let bin: any MTLComputePipelineState
    private let peak: any MTLComputePipelineState
    private let plot: any MTLRenderPipelineState
    private let lock = NSLock()
    private var layouts: [ScopeKind: (layout: ScopeLayout, used: UInt64)] = [:]
    private var clock: UInt64 = 0
    private let budget = Int(min(64 << 20, ProcessInfo.processInfo.physicalMemory / 512))
    private let pressure = DispatchSource.makeMemoryPressureSource(
        eventMask: [.warning, .critical], queue: .global(qos: .utility))

    init() throws {
        gpu = try .shared()
        guard let queue = gpu.device.makeCommandQueue() else {
            throw KinemaError("Couldn't create a Metal queue for scopes.")
        }
        self.queue = queue
        queue.label = "Kinema scopes"
        sample = try gpu.pipeline(fragment: "scopeSample", source: ScopeShaders.sampling)
        let library = try gpu.device.makeLibrary(
            source: ShaderPrelude.source + ScopeShaders.binning, options: nil)
        guard let count = library.makeFunction(name: "scopeBin"),
            let maximum = library.makeFunction(name: "scopePeak")
        else {
            throw KinemaError("Couldn't load the scope binning shaders.")
        }
        bin = try gpu.device.makeComputePipelineState(function: count)
        peak = try gpu.device.makeComputePipelineState(function: maximum)
        plot = try gpu.pipeline(fragment: "scopePlot", source: ScopeShaders.plot, format: .bgra8Unorm)
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.layouts.removeAll() }
        }
        pressure.resume()
    }

    private func layout(for key: ScopeLayout.Key) throws -> ScopeLayout {
        if let hit = lock.withLock({ () -> ScopeLayout? in
            guard let cached = layouts[key.kind], cached.layout.key == key else { return nil }
            clock &+= 1
            layouts[key.kind] = (cached.layout, clock)
            return cached.layout
        }) {
            return hit
        }
        let layout = try ScopeLayout(key, gpu: gpu)
        lock.withLock {
            clock &+= 1
            layouts[key.kind] = (layout, clock)
            while layouts.values.reduce(0, { $0 + $1.layout.bytes }) > budget,
                let oldest = layouts.min(by: { $0.value.used < $1.value.used })
            {
                layouts.removeValue(forKey: oldest.key)
            }
        }
        return layout
    }

    func render(_ kind: ScopeKind, frame: VideoFrame, size: PixelSize, options: ScopeOptions)
        async throws -> VideoFrame
    {
        try Task.checkCancellation()
        let kernels = try await VideoScopeKernels.load(device: gpu.device)
        return try await withCheckedThrowingContinuation { continuation in
            submission.async { [self] in
                do { try submit(kind, frame: frame, size: size, options: options, kernels: kernels, returning: continuation) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func submit(_ kind: ScopeKind, frame: VideoFrame, size: PixelSize, options: ScopeOptions,
                        kernels: VideoScopeKernels, returning completion: CheckedContinuation<VideoFrame, any Error>) throws
    {
        guard (1...8192).contains(size.width), (1...8192).contains(size.height) else {
            throw KinemaError("Choose a scope size between 1 and 8192 pixels on each side.")
        }
        let key = ScopeLayout.Key(kind: kind, size: size, grid: options.graticule)
        let layout = try layout(for: key)
        let source = try gpu.makeTexture(from: frame)
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, layout.pool, &buffer) == kCVReturnSuccess,
            let buffer
        else {
            throw KinemaError("Couldn't allocate the scope picture.")
        }
        let target = try gpu.texture(for: buffer, format: .bgra8Unorm, renderTarget: true)
        guard let cmd = queue.makeCommandBuffer() else {
            throw KinemaError("Couldn't start the scope command buffer.")
        }
        cmd.label = "Kinema scope \(kind.rawValue)"
        let context = EffectContext(device: gpu, commandBuffer: cmd, frameSize: size, renderScale: 1, time: frame.time)
        // Keep at most about half a million samples. UHD uses one representative pixel per 4×4 cell.
        let step = max(1, (source.width + 959) / 960, (source.height + 539) / 540)
        let src = try context.run(
            sample, inputs: [source], uniforms: UInt32(step),
            width: (source.width + step - 1) / step, height: (source.height + step - 1) / step)
        guard let clear = cmd.makeBlitCommandEncoder() else {
            throw KinemaError("Couldn't clear the scope bins.")
        }
        clear.fill(buffer: layout.counts, range: 0..<layout.counts.length, value: 0)
        if let rgb = layout.rgb { clear.fill(buffer: rgb, range: 0..<rgb.length, value: 0) }
        clear.endEncoding()
        let mode: UInt32 =
            switch kind {
            case .waveform: 0
            case .rgbParade: 1
            case .vectorscope: 2
            case .histogram: 3
            }
        let mask: UInt32 =
            switch options.channels {
            case .automatic: kind == .histogram ? 15 : 8
            case .luma: 8
            case .rgb: 7
            case .all: 15
            }
        let columns = kind == .waveform || kind == .rgbParade ? min(src.width, layout.binsX) : layout.binsX
        var dims = SIMD4<UInt32>(UInt32(columns), UInt32(layout.binsY), mode, mask)
        guard let count = cmd.makeComputeCommandEncoder() else {
            throw KinemaError("Couldn't start the scope analysis.")
        }
        do {
            switch kind {
            case .histogram:
                count.setComputePipelineState(bin)
                count.setTexture(src, index: 0)
                count.setBuffer(layout.counts, offset: 0, index: 0)
                count.setBytes(&dims, length: 16, index: 1)
                count.dispatchThreadgroups(
                    .init(width: (src.width + 31) / 32, height: (src.height + 31) / 32, depth: 1),
                    threadsPerThreadgroup: .init(width: 32, height: 4, depth: 1))
            case .vectorscope:
                let vector = try VideoScopeKernels.Histogram.vectorscope(size: columns, matrix: .bt709, input: .rgb)
                try kernels.dispatch(vector, frame: src, counts: layout.counts, to: count)
            case .waveform, .rgbParade:
                if kind == .waveform && mask & 8 != 0 {
                    let raster = try VideoScopes.Raster(width: columns, height: layout.binsY)
                    let luma = try VideoScopeKernels.Histogram.waveform(raster: raster, layout: .luma,
                        limits: 0...100, matrix: .bt709, input: .rgb)
                    try kernels.dispatch(luma, frame: src, counts: layout.counts, to: count)
                }
                if let rgb = layout.rgb, kind == .rgbParade || mask & 7 != 0 {
                    let raster = try VideoScopes.Raster(width: 3 * columns, height: layout.binsY)
                    let parade = try VideoScopeKernels.Histogram.waveform(raster: raster, layout: .rgbParade,
                        limits: 0...100, matrix: .bt709, input: .rgb)
                    try kernels.dispatch(parade, frame: src, counts: rgb, to: count)
                }
            }
        } catch {
            count.endEncoding()
            throw error
        }
        count.endEncoding()
        if kind == .histogram {
            guard let enc = cmd.makeComputeCommandEncoder() else {
                throw KinemaError("Couldn't scale the histogram.")
            }
            enc.setComputePipelineState(peak)
            enc.setBuffer(layout.counts, offset: 0, index: 0)
            enc.dispatchThreadgroups(
                .init(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: .init(width: 256, height: 1, depth: 1))
            enc.endEncoding()
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else {
            throw KinemaError("Couldn't draw the scope.")
        }
        enc.setRenderPipelineState(plot)
        enc.setFragmentBuffer(layout.counts, offset: 0, index: 0)
        enc.setFragmentBuffer(layout.rgb ?? layout.counts, offset: 0, index: 4)
        enc.setFragmentBytes(&dims, length: 16, index: 1)
        var area = layout.area
        enc.setFragmentBytes(&area, length: 16, index: 2)
        var exposure = SIMD2<Float>(max(0, min(8, options.brightness)), Float(src.width * src.height))
        enc.setFragmentBytes(&exposure, length: 8, index: 3)
        enc.setFragmentTexture(layout.grid, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        let output = VideoFrame(pixelBuffer: buffer, time: frame.time)
        cmd.addCompletedHandler { completed in
            // Keep Core Video from reusing the source IOSurface while the GPU is reading it.
            withExtendedLifetime(frame) {
                if let error = completed.error {
                    completion.resume(throwing: KinemaError("The scope GPU pass failed: \(error.localizedDescription)"))
                } else {
                    completion.resume(returning: output)
                }
            }
        }
        context.commit()
    }
}
