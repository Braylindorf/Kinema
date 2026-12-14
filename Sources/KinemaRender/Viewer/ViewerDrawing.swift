import CoreGraphics
import Foundation
import KinemaCore
import Metal
import QuartzCore

struct ViewerDrawing: Sendable {
    struct Uniforms: Sendable {
        var rect: SIMD4<Float>
        var stage: SIMD4<Float>
        var flags: UInt32
    }

    var frame: VideoFrame?
    var uniforms: Uniforms
    var size: PixelSize

    func encode(into target: any MTLTexture, command: any MTLCommandBuffer, device: RenderDevice) throws -> EffectContext {
        let context = EffectContext(device: device, commandBuffer: command, frameSize: size, renderScale: 1,
                                    time: frame?.time ?? .zero)
        let pipeline = try Self.pipeline(device, format: target.pixelFormat)
        if let frame, uniforms.flags & 1 != 0 {
            let source = try SourceConversion(frame, device: device)
            let width = max(1, Int(min(Float(source.size.width), uniforms.rect.z.rounded(.up))))
            let height = max(1, Int(min(Float(source.size.height), uniforms.rect.w.rounded(.up))))
            let texture = try source.texture(at: PixelSize(width: width, height: height), in: context)
            try context.draw(pipeline, inputs: [texture], uniforms: uniforms, into: target)
            command.addCompletedHandler { _ in withExtendedLifetime(frame) {} }
        } else {
            // The shader doesn't read this texture without the picture flag. The 1×1 placeholder
            // keeps the binding valid even with Metal API validation enabled.
            let unused = try context.makeTexture(width: 1, height: 1)
            try context.draw(pipeline, inputs: [unused], uniforms: uniforms, into: target)
        }
        return context
    }

    static func warmUp(_ device: RenderDevice) throws {
        _ = try pipeline(device, format: .rgba16Float)
        _ = try pipeline(device, format: .bgra8Unorm)
    }

    private static func pipeline(_ device: RenderDevice, format: MTLPixelFormat) throws -> any MTLRenderPipelineState {
        try device.pipeline(fragment: "kinema_viewer", source: shader, format: format)
    }

    private static let shader = """
    struct ViewerUniforms { float4 rect, stage; uint flags; };
    fragment float4 kinema_viewer(KinemaVertex in [[stage_in]], texture2d<float> image [[texture(0)]],
                                  sampler linear [[sampler(0)]], sampler nearest [[sampler(1)]],
                                  constant ViewerUniforms &u [[buffer(0)]]) {
        float2 p = in.position.xy - u.rect.xy;
        if (!(u.flags & 1) || any(p < 0.0) || any(p >= u.rect.zw)) return u.stage;
        float2 uv = p / u.rect.zw;
        float4 c = (u.flags & 2) ? image.sample(nearest, uv) : image.sample(linear, uv);
        float4 base = u.stage;
        if (u.flags & 4) {
            uint2 tile = uint2(p / 12.0);
            base = float4(float3(((tile.x + tile.y) & 1) ? 0.41 : 0.25), 1.0);
        }
        c += base * (1.0 - c.a);

        float2 margin = min(uv, 1.0 - uv), edge = margin * u.rect.zw;
        float mask = 0.0;
        if (u.flags & 8) {
            float2 action = abs(edge - u.rect.zw * 0.05);
            float2 title = abs(edge - u.rect.zw * 0.10);
            if (all(margin >= 0.05 - 0.5 / u.rect.zw)) mask = max(mask, 1.0 - saturate(min(action.x, action.y)));
            if (all(margin >= 0.10 - 0.5 / u.rect.zw)) mask = max(mask, 1.0 - saturate(min(title.x, title.y)));
        }
        if (u.flags & 16) {
            float2 d = abs(p - 0.5 * u.rect.zw);
            if (max(d.x, d.y) <= 9.0) mask = max(mask, 1.0 - saturate(min(d.x, d.y)));
        }
        if (u.flags & 32) {
            float2 d = abs(fract(uv * 3.0 + 0.5) - 0.5) * u.rect.zw / 3.0;
            mask = max(mask, 1.0 - saturate(min(d.x, d.y)));
        }
        float guide = kinema_luma(c.rgb) > 0.5 ? 0.0 : 1.0;
        return float4(mix(c.rgb, float3(guide), mask * 0.68), c.a);
    }
    """
}

/// The layer is configured on the main actor; drawable acquisition and GPU encoding run on this
/// serial queue. The mailbox retains only the newest pending request during a live resize or stall.
final class ViewerPresenter: @unchecked Sendable {
    enum Outcome: Sendable { case presented, retry, failed }

    typealias Draw = @Sendable (ViewerDrawing, CAMetalLayer, @Sendable () -> Bool,
                                @escaping @Sendable (Outcome) -> Void) -> Void

    // Drawing and identity are immutable across queues. The layer is owned and configured by
    // AppKit; the worker only acquires its drawables.
    private struct Request: @unchecked Sendable {
        var drawing: ViewerDrawing
        weak var layer: CAMetalLayer?
        var generation: UInt64
        var serial: UInt64
        var retries = 0
    }

    private let queue = DispatchQueue(label: "Kinema monitor presentation", qos: .userInitiated)
    private let lock = NSLock()
    private let draw: Draw
    private var pending: Request?
    private var running = false
    private var generation: UInt64 = 0
    private var serial: UInt64 = 0
    private var lastPresented: UInt64 = 0
    private var frameOnScreen: VideoFrame?
    private var count = 0

    convenience init() { self.init(draw: Self.present) }
    init(draw: @escaping Draw) { self.draw = draw }

    var presentedCount: Int { lock.withLock { count } }
    var presentedFrame: VideoFrame? { lock.withLock { frameOnScreen } }

    func invalidate() {
        lock.withLock {
            generation &+= 1
            pending = nil
            frameOnScreen = nil
        }
    }

    func submit(_ drawing: ViewerDrawing, layer: CAMetalLayer) {
        let shouldStart = lock.withLock {
            serial &+= 1
            pending = Request(drawing: drawing, layer: layer, generation: generation, serial: serial)
            if running { return false }
            running = true
            return true
        }
        if shouldStart { queue.async { [self] in drain() } }
    }

    private func drain() {
        while let request = takeRequest() {
            autoreleasepool {
                let valid: @Sendable () -> Bool = { [self] in lock.withLock { generation == request.generation } }
                guard let layer = request.layer, valid() else { return }
                draw(request.drawing, layer, valid) { [weak self] outcome in
                    self?.finished(request, outcome: outcome)
                }
            }
        }
    }

    private func takeRequest() -> Request? {
        lock.withLock {
            if let pending {
                self.pending = nil
                return pending
            }
            running = false
            return nil
        }
    }

    private func finished(_ request: Request, outcome: Outcome) {
        switch outcome {
        case .presented:
            lock.withLock {
                guard generation == request.generation else { return }
                if request.serial >= lastPresented {
                    lastPresented = request.serial
                    frameOnScreen = request.drawing.frame
                }
                count += 1
            }
        case .retry:
            // A timeout or resize can strand a paused monitor's only frame. Try again with
            // backoff, until the view is hidden or a newer request takes over.
            guard lock.withLock({ generation == request.generation && serial == request.serial }) else { return }
            var next = request
            next.retries = min(request.retries + 1, 5)
            let retry = next
            queue.asyncAfter(deadline: .now() + .milliseconds(8 << retry.retries)) { [weak self] in
                guard let self else { return }
                let shouldStart = self.lock.withLock {
                    guard self.generation == retry.generation, self.serial == retry.serial,
                          self.lastPresented < retry.serial, self.pending == nil else { return false }
                    self.pending = retry
                    if self.running { return false }
                    self.running = true
                    return true
                }
                if shouldStart { self.drain() }
            }
        case .failed:
            break
        }
    }

    private static func present(_ drawing: ViewerDrawing, layer: CAMetalLayer, valid: @Sendable () -> Bool,
                                completion: @escaping @Sendable (Outcome) -> Void) {
        guard let drawable = layer.nextDrawable(),
              drawable.texture.width == drawing.size.width, drawable.texture.height == drawing.size.height else {
            completion(.retry)
            return
        }
        guard valid(), let device = try? RenderDevice.shared(), let command = device.queue.makeCommandBuffer(),
              let context = try? drawing.encode(into: drawable.texture, command: command, device: device) else {
            completion(.failed)
            return
        }
        guard valid() else { return }
        drawable.addPresentedHandler { drawable in
            completion(drawable.presentedTime > 0 ? .presented : .retry)
        }
        command.addCompletedHandler { command in
            if command.status == .error { completion(.retry) }
        }
        command.present(drawable)
        context.commit()
    }
}
