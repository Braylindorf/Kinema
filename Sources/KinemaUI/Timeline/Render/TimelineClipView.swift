// OWNER: Timeline workstream. The clip area: one view backed by a `CAMetalLayer`, drawn on demand.
// Adapted from Spectra's `MetalLayerHost`: AppKit never asks a Metal-backed view to draw, so a change
// un-pauses a display link for exactly one tick; nothing ticks while nothing changes, and a frame skipped
// while the window is hidden is drawn when it shows again.
import AppKit
import KinemaCore
import Metal
import QuartzCore

@MainActor
final class TimelineClipView: NSView {
    /// Builds the scene for a frame (the panel provides it). Nil draws only the background.
    var makeInput: (() -> SceneInput?)?
    private(set) var presentedFrameCount = 0
    private(set) var framesBuilt = 0
    /// CPU time spent building and encoding the last frame, seconds.
    private(set) var lastFrameCPUSeconds: Double = 0
    /// Tests and snapshots: draw into a private texture instead of a drawable.
    var rendersOffscreen = false

    let renderer: TimelineRenderer?
    private var scene = TimelineScene()
    private var link: CADisplayLink?
    private var frameRequested = false
    private var deferredWhileHidden = false
    private var occlusionObserver: (any NSObjectProtocol)?
    private var offscreenTarget: (any MTLTexture)?

    var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    override init(frame: NSRect) {
        renderer = try? TimelineRenderer()
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        renderer?.thumbnails.onLoad = { [weak self] in self?.requestFrame() }
        renderer?.waveforms.onLoad = { [weak self] in self?.requestFrame() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = renderer?.device.device
        layer.pixelFormat = TimelineRenderer.pixelFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        layer.needsDisplayOnBoundsChange = true
        return layer
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        frameRequested = false
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                                                   queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.deferredWhileHidden, self.window?.occlusionState.contains(.visible) == true else { return }
                self.deferredWhileHidden = false
                self.requestFrame()
            }
        }
        requestFrame()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestFrame()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        requestFrame()
    }

    /// Asks for one frame at the next display refresh. Any number of requests before it collapse into one.
    func requestFrame() {
        guard !rendersOffscreen, !frameRequested, window != nil else { return }
        frameRequested = true
        if link == nil {
            let created = displayLink(target: FrameTick(self), selector: #selector(FrameTick.tick))
            created.add(to: .main, forMode: .common)
            link = created
        }
        link?.isPaused = false
    }

    /// True while a frame is waiting for the display link (the link is otherwise paused).
    var isFramePending: Bool { frameRequested }

    fileprivate func tick() {
        link?.isPaused = true
        frameRequested = false
        present()
    }

    override func updateLayer() { present() }

    /// Draws one frame into the next drawable now.
    func present() { BenchProbe.measure("timeline clip frame") { presentFrame() } }

    private func presentFrame() {
        guard let renderer, let layer = metalLayer else { return }
        let scale = backingScale
        let width = (bounds.width * scale).rounded()
        let height = (bounds.height * scale).rounded()
        guard width >= 1, height >= 1 else { return }
        guard let window, window.occlusionState.contains(.visible) else { deferredWhileHidden = true; return }
        layer.contentsScale = scale
        let drawableSize = CGSize(width: width, height: height)
        if layer.drawableSize != drawableSize { layer.drawableSize = drawableSize }
        let started = DispatchTime.now().uptimeNanoseconds
        buildScene(scale: scale)
        guard let drawable = layer.nextDrawable(), let commandBuffer = renderer.device.queue.makeCommandBuffer() else { return }
        renderer.encode(scene, target: drawable.texture, commandBuffer: commandBuffer)
        commandBuffer.present(drawable)
        commandBuffer.commit()
        lastFrameCPUSeconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        presentedFrameCount += 1
    }

    private func buildScene(scale: CGFloat) {
        guard let renderer else { return }
        framesBuilt += 1
        if var input = makeInput?() {
            input.scale = scale
            input.layout.size = bounds.size
            TimelineSceneBuilder(renderer: renderer).build(input, into: &scene)
        } else {
            scene.reset(background: TimelinePalette(appearance: effectiveAppearance).background)
        }
    }

    /// Renders one frame off screen at `scale` and returns it (waits for the GPU). Measures CPU time like
    /// an on-screen frame. Nil when Metal isn't available.
    func renderImage(scale: CGFloat) -> CGImage? {
        guard let renderer else { return nil }
        let width = Int((bounds.width * scale).rounded())
        let height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }
        if offscreenTarget?.width != width || offscreenTarget?.height != height {
            offscreenTarget = renderer.makeOffscreenTarget(width: width, height: height)
        }
        guard let target = offscreenTarget, let commandBuffer = renderer.device.queue.makeCommandBuffer() else { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        buildScene(scale: scale)
        renderer.encode(scene, target: target, commandBuffer: commandBuffer)
        commandBuffer.commit()
        lastFrameCPUSeconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        commandBuffer.waitUntilCompleted()
        presentedFrameCount += rendersOffscreen ? 1 : 0
        return TimelineRenderer.image(from: target)
    }

    /// Builds (but doesn't draw) one frame: for timing the CPU side.
    func buildOnly(scale: CGFloat) -> Double {
        let started = DispatchTime.now().uptimeNanoseconds
        buildScene(scale: scale)
        return Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
    }

    var lastSceneInstanceCount: Int { scene.instanceCount }

    isolated deinit {
        link?.invalidate()
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }
}

/// The display link's target. The link retains it, so it holds the view weakly.
@MainActor
private final class FrameTick: NSObject {
    private weak var view: TimelineClipView?
    init(_ view: TimelineClipView) { self.view = view }
    @objc func tick() { view?.tick() }
}
