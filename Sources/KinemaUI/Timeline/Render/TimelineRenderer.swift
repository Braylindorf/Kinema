// OWNER: Timeline workstream. Encodes one clip-area frame: the scene's instance arrays go into one pooled
// buffer and draw in up to eight instanced calls (shapes under, thumbnails, waveforms, shapes over, labels,
// top overlay, and the drag readout's box and text above everything). Pipelines are compiled once, on the shared `RenderDevice` (one device, one queue for the app).
import AppKit
import Metal
import KinemaRender
import simd

/// Everything one frame draws, in device pixels. Arrays are kept between frames (`removeAll(keepingCapacity:)`)
/// so building a frame allocates nothing once the view has settled.
struct TimelineScene {
    var background = SIMD4<Float>(0, 0, 0, 1)
    var under: [ShapeInstance] = []
    var thumbnails: [SpriteInstance] = []
    var waves: [WaveInstance] = []
    var columns: [SIMD2<Float>] = []
    var over: [ShapeInstance] = []
    var labels: [SpriteInstance] = []
    var top: [ShapeInstance] = []
    /// The drag readout (its box, then its characters), drawn last.
    var hud: [ShapeInstance] = []
    var hudLabels: [SpriteInstance] = []

    mutating func reset(background: SIMD4<Float>) {
        self.background = background
        under.removeAll(keepingCapacity: true)
        thumbnails.removeAll(keepingCapacity: true)
        waves.removeAll(keepingCapacity: true)
        columns.removeAll(keepingCapacity: true)
        over.removeAll(keepingCapacity: true)
        labels.removeAll(keepingCapacity: true)
        top.removeAll(keepingCapacity: true)
        hud.removeAll(keepingCapacity: true)
        hudLabels.removeAll(keepingCapacity: true)
    }

    var instanceCount: Int { under.count + thumbnails.count + waves.count + over.count + labels.count + top.count + hud.count + hudLabels.count }
}

@MainActor
final class TimelineRenderer {
    static let pixelFormat: MTLPixelFormat = .bgra8Unorm

    let device: RenderDevice
    private let shapePipeline: any MTLRenderPipelineState
    private let labelPipeline: any MTLRenderPipelineState
    private let thumbnailPipeline: any MTLRenderPipelineState
    private let wavePipeline: any MTLRenderPipelineState
    let labels: LabelAtlas
    let thumbnails: ThumbnailCache
    let waveforms: WaveformCache
    private let buffers: BufferPool

    /// Compiled pipelines, shared by every panel (compiled once per process); caches belong to each panel.
    private struct Pipelines {
        let shape, label, thumbnail, wave: any MTLRenderPipelineState
    }
    private static var compiled: Pipelines?

    private static func pipelines(_ mtl: any MTLDevice) throws -> Pipelines {
        if let compiled { return compiled }
        let library: any MTLLibrary
        do { library = try mtl.makeLibrary(source: TimelineShaders.source, options: nil) }
        catch { throw KinemaRenderFailure("The timeline's shaders didn't compile: \(error.localizedDescription)") }
        func pipeline(_ vertex: String, _ fragment: String) throws -> any MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = Self.pixelFormat
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try mtl.makeRenderPipelineState(descriptor: descriptor)
        }
        let made = Pipelines(shape: try pipeline("timeline_shape_vertex", "timeline_shape_fragment"),
                             label: try pipeline("timeline_sprite_vertex", "timeline_label_fragment"),
                             thumbnail: try pipeline("timeline_sprite_vertex", "timeline_thumbnail_fragment"),
                             wave: try pipeline("timeline_wave_vertex", "timeline_wave_fragment"))
        compiled = made
        return made
    }

    private var pressureSource: (any DispatchSourceMemoryPressure)?

    convenience init() throws { try self.init(device: RenderDevice.shared()) }

    init(device: RenderDevice) throws {
        self.device = device
        let mtl = device.device
        let pipelines = try Self.pipelines(mtl)
        shapePipeline = pipelines.shape
        labelPipeline = pipelines.label
        thumbnailPipeline = pipelines.thumbnail
        wavePipeline = pipelines.wave
        labels = try LabelAtlas(device: mtl)
        thumbnails = ThumbnailCache(device: mtl)
        waveforms = WaveformCache()
        buffers = BufferPool(device: mtl)
        // Caches empty on memory pressure (AGENTS.md: every cache has a budget and empties under pressure).
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.purge() } }
        source.resume()
        pressureSource = source
    }

    isolated deinit { pressureSource?.cancel() }

    /// Encodes `scene` into `target`. The pass overwrites every pixel (clear), so nothing is loaded.
    func encode(_ scene: TimelineScene, target: any MTLTexture, commandBuffer: any MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let bg = scene.background
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: Double(bg.w))
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { encoder.endEncoding() }

        var layout = BufferLayout()
        let underOffset = layout.reserve(ShapeInstance.self, scene.under.count)
        let thumbOffset = layout.reserve(SpriteInstance.self, scene.thumbnails.count)
        let waveOffset = layout.reserve(WaveInstance.self, scene.waves.count)
        let columnOffset = layout.reserve(SIMD2<Float>.self, scene.columns.count)
        let overOffset = layout.reserve(ShapeInstance.self, scene.over.count)
        let labelOffset = layout.reserve(SpriteInstance.self, scene.labels.count)
        let topOffset = layout.reserve(ShapeInstance.self, scene.top.count)
        let hudOffset = layout.reserve(ShapeInstance.self, scene.hud.count)
        let hudLabelOffset = layout.reserve(SpriteInstance.self, scene.hudLabels.count)
        guard layout.length > 0, let buffer = buffers.take(minimumLength: layout.length) else { return }
        BufferLayout.write(scene.under, to: buffer, at: underOffset)
        BufferLayout.write(scene.thumbnails, to: buffer, at: thumbOffset)
        BufferLayout.write(scene.waves, to: buffer, at: waveOffset)
        BufferLayout.write(scene.columns, to: buffer, at: columnOffset)
        BufferLayout.write(scene.over, to: buffer, at: overOffset)
        BufferLayout.write(scene.labels, to: buffer, at: labelOffset)
        BufferLayout.write(scene.top, to: buffer, at: topOffset)
        BufferLayout.write(scene.hud, to: buffer, at: hudOffset)
        BufferLayout.write(scene.hudLabels, to: buffer, at: hudLabelOffset)
        let pool = buffers
        nonisolated(unsafe) let used = buffer
        commandBuffer.addCompletedHandler { _ in pool.recycle(used) }

        var uniforms = TimelineUniforms(size: SIMD2(Float(target.width), Float(target.height)))
        let uniformLength = MemoryLayout<TimelineUniforms>.stride

        func shapes(_ count: Int, _ offset: Int) {
            guard count > 0 else { return }
            encoder.setRenderPipelineState(shapePipeline)
            encoder.setVertexBuffer(buffer, offset: offset, index: 0)
            encoder.setVertexBytes(&uniforms, length: uniformLength, index: 1)
            encoder.setFragmentBuffer(buffer, offset: offset, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
        }
        func sprites(_ pipeline: any MTLRenderPipelineState, _ texture: (any MTLTexture)?, _ count: Int, _ offset: Int) {
            guard count > 0, let texture else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(buffer, offset: offset, index: 0)
            encoder.setVertexBytes(&uniforms, length: uniformLength, index: 1)
            encoder.setFragmentBuffer(buffer, offset: offset, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
        }

        shapes(scene.under.count, underOffset)
        sprites(thumbnailPipeline, thumbnails.texture, scene.thumbnails.count, thumbOffset)
        if !scene.waves.isEmpty {
            encoder.setRenderPipelineState(wavePipeline)
            encoder.setVertexBuffer(buffer, offset: waveOffset, index: 0)
            encoder.setVertexBytes(&uniforms, length: uniformLength, index: 1)
            encoder.setFragmentBuffer(buffer, offset: waveOffset, index: 0)
            encoder.setFragmentBuffer(buffer, offset: columnOffset, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.waves.count)
        }
        shapes(scene.over.count, overOffset)
        sprites(labelPipeline, labels.texture, scene.labels.count, labelOffset)
        shapes(scene.top.count, topOffset)
        shapes(scene.hud.count, hudOffset)
        sprites(labelPipeline, labels.texture, scene.hudLabels.count, hudLabelOffset)
    }

    /// A private render target for offscreen frames (tests, snapshots), readable from the CPU.
    func makeOffscreenTarget(width: Int, height: Int) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return device.device.makeTexture(descriptor: descriptor)
    }

    /// The pixels of a finished `.bgra8Unorm` shared texture as an sRGB image.
    static func image(from texture: any MTLTexture) -> CGImage? {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        bytes.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Empties every cache (memory pressure).
    func purge() {
        thumbnails.purge()
        waveforms.purge()
        labels.reset()
    }
}

struct KinemaRenderFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Offsets of each array in the frame's one buffer (256-byte aligned, as Metal wants for buffer offsets).
struct BufferLayout {
    private(set) var length = 0

    mutating func reserve<T>(_ type: T.Type, _ count: Int) -> Int {
        let offset = (length + 255) & ~255
        length = offset + MemoryLayout<T>.stride * count
        return offset
    }

    static func write<T>(_ values: [T], to buffer: any MTLBuffer, at offset: Int) {
        guard !values.isEmpty else { return }
        values.withUnsafeBytes { bytes in
            (buffer.contents() + offset).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
    }
}

/// Reuses shared-storage buffers between frames; a buffer returns when the GPU finishes with it.
nonisolated final class BufferPool: @unchecked Sendable {
    // Protected by `lock`: `recycle` runs on Metal's completion thread.
    private let lock = NSLock()
    private var idle: [any MTLBuffer] = []
    private let device: any MTLDevice

    init(device: any MTLDevice) { self.device = device }

    func take(minimumLength: Int) -> (any MTLBuffer)? {
        lock.lock()
        if let index = idle.firstIndex(where: { $0.length >= minimumLength }) {
            let buffer = idle.remove(at: index)
            lock.unlock()
            return buffer
        }
        lock.unlock()
        // Round up so a slowly growing scene doesn't allocate every frame.
        let length = max(64 << 10, Int(1) << (Int.bitWidth - (minimumLength - 1).leadingZeroBitCount))
        return device.makeBuffer(length: length, options: [.storageModeShared, .cpuCacheModeWriteCombined])
    }

    func recycle(_ buffer: any MTLBuffer) {
        lock.lock()
        defer { lock.unlock() }
        if idle.count < 4 { idle.append(buffer) }
    }
}
