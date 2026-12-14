// OWNER: lead (contract). The public API is fixed. The Render workstream owns the body.
import AppKit
import CoreVideo
import KinemaCore
import QuartzCore

/// The picture area of a monitor: shows composited frames, fitted or zoomed.
@MainActor
public final class ViewerView: NSView {
    public enum Zoom: Hashable, Sendable {
        /// The whole picture, as large as fits.
        case fit
        /// Screen pixels per picture pixel: 1 = 100%.
        case scale(Double)
    }

    /// Picture-relative guides drawn in the same pass as the monitor image.
    public struct Overlays: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let safeMargins = Self(rawValue: 1 << 3)
        public static let centerCross = Self(rawValue: 1 << 4)
        public static let ruleOfThirds = Self(rawValue: 1 << 5)
    }

    private let metalLayer = CAMetalLayer()
    private let presenter: ViewerPresenter
    private let windowIsVisible: @MainActor (NSWindow) -> Bool
    private var pictureSize = PixelSize(width: 16, height: 9)
    private var requestedFrame: VideoFrame?
    private var refreshPending = false

    /// Where frames go to be shown. Sendable, so the playback engine's frame callback can hold it:
    /// `engine.observeFrames { [sink = viewer.frameSink] in sink.enqueue($0) }`.
    public nonisolated let frameSink = FrameSink()

    public override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, presenter: ViewerPresenter()) { $0.occlusionState.contains(.visible) }
    }

    init(frame frameRect: NSRect, presenter: ViewerPresenter, windowIsVisible: @escaping @MainActor (NSWindow) -> Bool) {
        self.presenter = presenter
        self.windowIsVisible = windowIsVisible
        super.init(frame: frameRect)
        metalLayer.device = try? RenderDevice.shared().device
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        layer = metalLayer
        wantsLayer = true
        frameSink.attach(self)
    }

    isolated deinit {
        frameSink.stopDirect()
        presenter.invalidate()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("ViewerView is created in code") }

    public var zoom: Zoom = .fit { didSet { requestFrame() } }

    /// When zoomed in, the offset of the picture's centre from the view's centre, in points.
    public var panOffset: CGPoint = .zero { didSet { requestFrame() } }

    /// The colour around the picture (the stage).
    public var stageColor: CGColor = CGColor(gray: 0.08, alpha: 1) { didSet { requestFrame() } }

    /// Show a checkerboard through transparent pixels inside the picture.
    public var showsTransparency = false { didSet { requestFrame() } }

    /// Guides rendered over the picture.
    public var overlays: Overlays = [] { didSet { requestFrame() } }

    /// Shows `frame` (nil clears to the stage colour).
    public func display(_ frame: VideoFrame?) {
        _ = frameSink.take()
        accept(frame)
        requestFrame()
    }

    /// Shows `frame` at the next display refresh. Callable from any thread; when several arrive before
    /// a refresh, only the newest is shown.
    public nonisolated func enqueue(_ frame: VideoFrame) { frameSink.enqueue(frame) }

    /// The frame on screen.
    public var currentFrame: VideoFrame? { presenter.presentedFrame }

    /// The picture's aspect ratio is taken from the frames shown; before the first frame arrives, set
    /// the timeline's size here so overlays and the fitted rectangle are right from the start.
    public func setPictureSize(_ size: PixelSize) {
        guard !size.isEmpty, size != pictureSize else { return }
        pictureSize = size
        requestFrame()
    }

    /// Where the picture sits in the view's coordinates, for overlays drawn by the UI (safe margins,
    /// transform handles, title editing).
    public var pictureRect: CGRect {
        let size = CGSize(width: pictureSize.width, height: pictureSize.height)
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale: CGFloat
        switch zoom {
        case .fit: scale = min(bounds.width / size.width, bounds.height / size.height)
        case .scale(let value): scale = value.isFinite ? max(0, CGFloat(value)) / backingScale : 0
        }
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        let offset = zoom == .fit ? CGPoint.zero : panOffset
        return CGRect(x: bounds.midX - fitted.width / 2 + offset.x, y: bounds.midY - fitted.height / 2 + offset.y,
                      width: fitted.width, height: fitted.height)
    }

    /// How many frames this view has put on screen (the self-test checks a live window really draws).
    public var presentedFrameCount: Int { presenter.presentedCount }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    public override func layout() {
        super.layout()
        requestFrame()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        frameSink.stopDirect()
        presenter.invalidate()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        requestFrame()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestFrame()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        frameSink.stopDirect()
        presenter.invalidate()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        requestFrame()
    }

    @objc private func occlusionChanged() {
        if canPresent { requestFrame() }
        else {
            frameSink.stopDirect()
            presenter.invalidate()
        }
    }

    private func accept(_ frame: VideoFrame?) {
        requestedFrame = frame
        if let frame { pictureSize = frame.viewerDisplaySize }
    }

    fileprivate func requestFrame() {
        frameSink.stopDirect()
        guard canPresent, !refreshPending else { return }
        refreshPending = true
        // This only updates the viewport and submits work. Core Animation schedules the drawable
        // on a display refresh, so a per-view display link needn't wake first.
        DispatchQueue.main.async { [weak self] in
            self?.refreshPresentation()
        }
    }

    private var canPresent: Bool {
        window.map(windowIsVisible) == true && !isHiddenOrHasHiddenAncestor
    }

    private func refreshPresentation() {
        refreshPending = false
        guard canPresent else { return }
        if let frame = frameSink.take() { accept(frame) }
        guard let drawing = drawing(scale: backingScale) else {
            presenter.invalidate()
            return
        }
        metalLayer.contentsScale = backingScale
        let size = CGSize(width: drawing.size.width, height: drawing.size.height)
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
        frameSink.submit(drawing, for: pictureSize, layer: metalLayer, presenter: presenter)
    }

    /// Draws the complete monitor including stage, zoom and guides, without requiring a visible window.
    public func snapshotImage() async throws -> CGImage? {
        if let frame = frameSink.take() {
            accept(frame)
            requestFrame()
        }
        guard let drawing = drawing(scale: backingScale) else { return nil }
        return try await Task.detached(priority: .userInitiated) {
            let device = try RenderDevice.shared()
            let buffer = try PixelBuffers.make(size: drawing.size)
            guard let command = device.queue.makeCommandBuffer() else { throw KinemaError("Couldn't start the monitor snapshot.") }
            let target = try device.texture(for: buffer, format: .bgra8Unorm, renderTarget: true)
            let context = try drawing.encode(into: target, command: command, device: device)
            await context.commitAndWait()
            guard command.status == .completed else { throw KinemaError("Couldn't finish the monitor snapshot.") }
            let image = PixelBuffers.cgImage(from: buffer)
            guard let space = CGColorSpace(name: CGColorSpace.itur_709) else { return image }
            return image?.copy(colorSpace: space)
        }.value
    }

    private func drawing(scale: CGFloat) -> ViewerDrawing? {
        let width = (bounds.width * scale).rounded()
        let height = (bounds.height * scale).rounded()
        guard width >= 1, width <= 16_384, height >= 1, height <= 16_384 else { return nil }
        let rect = pictureRect
        var flags = overlays.rawValue
        if requestedFrame != nil, rect.width > 0, rect.height > 0 { flags |= 1 }
        if rect.width * scale / CGFloat(max(pictureSize.width, 1)) > 2 { flags |= 2 }
        if showsTransparency { flags |= 4 }
        let space = CGColorSpace(name: CGColorSpace.itur_709)
        let components = space.flatMap { stageColor.converted(to: $0, intent: .relativeColorimetric, options: nil)?.components }
        let stage = components.flatMap { $0.count >= 3 ? SIMD4(Float($0[0]), Float($0[1]), Float($0[2]), 1) : nil }
            ?? SIMD4(0.08, 0.08, 0.08, 1)
        let pixels = SIMD4(Float((rect.minX - bounds.minX) * scale), Float((bounds.maxY - rect.maxY) * scale),
                           Float(rect.width * scale), Float(rect.height * scale))
        return ViewerDrawing(frame: requestedFrame, uniforms: .init(rect: pixels, stage: stage, flags: flags),
                             size: PixelSize(width: Int(width), height: Int(height)))
    }
}

/// Carries frames from any thread to a `ViewerView`. Holds the view weakly.
public final class FrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: VideoFrame?
    private var wakePending = false
    private weak var view: ViewerView?

    private struct Presentation {
        var drawing: ViewerDrawing
        var pictureSize: PixelSize
        weak var layer: CAMetalLayer?
        weak var presenter: ViewerPresenter?
    }

    private var presentation: Presentation?

    init() {}

    @MainActor func attach(_ view: ViewerView) { lock.withLock { self.view = view } }

    fileprivate func take() -> VideoFrame? {
        lock.withLock {
            defer { frame = nil }
            return frame
        }
    }

    fileprivate func stopDirect() { lock.withLock { presentation = nil } }

    @MainActor
    fileprivate func submit(_ drawing: ViewerDrawing, for size: PixelSize, layer: CAMetalLayer, presenter: ViewerPresenter) {
        lock.withLock {
            var drawing = drawing
            if let frame, frame.viewerDisplaySize == size {
                drawing.frame = frame
                drawing.uniforms.flags |= 1
            }
            presenter.submit(drawing, layer: layer)
            // The main actor refreshed the viewport. Matching subsequent frames can go straight
            // to the drawable worker and let Core Animation present them on the next refresh.
            if drawing.frame != nil, drawing.uniforms.rect.z > 0, drawing.uniforms.rect.w > 0 {
                drawing.frame = nil
                presentation = Presentation(drawing: drawing, pictureSize: size, layer: layer, presenter: presenter)
            }
        }
    }

    /// Shows `frame` at the next display refresh. When several arrive before a refresh, only the
    /// newest is shown.
    public func enqueue(_ frame: VideoFrame) {
        let needsWake = lock.withLock {
            self.frame = frame
            if let presentation, presentation.pictureSize == frame.viewerDisplaySize,
               let presenter = presentation.presenter, let layer = presentation.layer {
                var drawing = presentation.drawing
                drawing.frame = frame
                presenter.submit(drawing, layer: layer)
                return false
            }
            presentation = nil
            if wakePending { return false }
            wakePending = true
            return true
        }
        if needsWake {
            DispatchQueue.main.async { [self] in
                let target = lock.withLock {
                    wakePending = false
                    return view
                }
                target?.requestFrame()
            }
        }
    }
}

private extension VideoFrame {
    var viewerDisplaySize: PixelSize {
        let encoded = size
        return (rotationDegrees / 90).isMultiple(of: 2) ? encoded : PixelSize(width: encoded.height, height: encoded.width)
    }
}
