// OWNER: App workstream (A1). Two things the program monitor shows over its picture, both AppKit and fed
// from the engine without touching SwiftUI per frame:
// - the playback performance overlay (View ▸ Playback Performance, or the monitor's menu): dropped
//   frames, decode and composite times and queue depth from `PlaybackEngine.observeStatistics`, coalesced
//   to one main-thread update per display frame and observed only while shown;
// - the trim two-up: while a trim, slip or slide is dragged in the timeline (`onTrimPreview`), the frames
//   either side of the edit side by side, rendered by `PlaybackEngine.renderFrame` at half size, the
//   newest request winning, shown as IOSurface layer contents (no pixel copies).
import AppKit
import KinemaCore
import KinemaEngine
import QuartzCore

@MainActor
final class PlaybackStatsView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var observation: EngineObservation?
    private let flag = CoalescingFlag()
    private let latest = LatestValue<PlaybackStatistics>()
    private(set) var updates = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Theme.radiusSmall
        layer?.backgroundColor = NSColor(white: 0, alpha: 0.62).cgColor
        label.font = Theme.nsSmallDataFont
        label.textColor = NSColor(white: 1, alpha: 0.92)
        label.maximumNumberOfLines = 3
        addSubview(label)
        setAccessibilityLabel("Playback performance")
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows the overlay and follows `engine`'s statistics, or hides it and stops observing.
    func follow(_ engine: PlaybackEngine?) {
        guard let engine else {
            observation = nil
            isHidden = true
            return
        }
        isHidden = false
        guard observation == nil else { return }
        show(nil, dropped: engine.droppedFrameCount, quality: engine.quality)
        let (flag, latest) = (flag, latest)
        observation = engine.observeStatistics { [weak self] stats in
            latest.set(stats)
            guard flag.raise() else { return }
            DispatchQueue.main.async {
                flag.lower()
                MainActor.assumeIsolated {
                    guard let self, let stats = latest.get() else { return }
                    self.show(stats, dropped: stats.droppedFrameCount, quality: stats.quality)
                }
            }
        }
    }

    private func show(_ stats: PlaybackStatistics?, dropped: Int, quality: PlaybackQuality) {
        updates += 1
        func ms(_ d: Duration) -> String { String(format: "%.1f", Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000) }
        let resolution = quality == .full ? "Full" : quality == .half ? "1/2" : "1/4"
        var lines = ["\(dropped) dropped · \(resolution) resolution"]
        if let stats {
            lines.append("Decode \(ms(stats.decodeTime)) ms · Composite \(ms(stats.compositeTime)) ms")
            lines.append("Frame \(ms(stats.totalTime)) ms · Queue \(stats.queueDepth)")
        } else {
            lines.append("Play to measure")
        }
        label.stringValue = lines.joined(separator: "\n")
        label.sizeToFit()
        let size = NSSize(width: ceil(label.frame.width) + Theme.space2 * 2, height: ceil(label.frame.height) + Theme.space1 * 2)
        frame.size = size
        label.frame.origin = CGPoint(x: Theme.space2, y: Theme.space1)
    }
}

@MainActor
final class TrimTwoUpView: NSView {
    private let outgoing = CALayer()
    private let incoming = CALayer()
    private let outLabel = NSTextField(labelWithString: "")
    private let inLabel = NSTextField(labelWithString: "")
    private var pending: TimelineTrimPreview?
    private var rendering = false
    weak var engine: PlaybackEngine?
    var rate: FrameRate = .fps30
    var pictureAspect: CGFloat = 16.0 / 9
    /// Frames shown since the view appeared (tests and the self-test).
    private(set) var shownCount = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for picture in [outgoing, incoming] {
            picture.contentsGravity = .resizeAspect
            picture.backgroundColor = NSColor.black.cgColor
            picture.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
            layer?.addSublayer(picture)
        }
        for label in [outLabel, inLabel] {
            label.font = Theme.nsSmallDataFont
            label.textColor = NSColor(white: 1, alpha: 0.9)
            addSubview(label)
        }
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() { BenchProbe.measure("monitor overlays layout") { layoutContents() } }

    private func layoutContents() {
        super.layout()
        let gap = Theme.space2
        let width = (bounds.width - gap * 3) / 2
        let height = min(width / pictureAspect, bounds.height - 40)
        let y = (bounds.height - height) / 2
        outgoing.frame = CGRect(x: gap, y: y, width: width, height: height)
        incoming.frame = CGRect(x: gap * 2 + width, y: y, width: width, height: height)
        outLabel.sizeToFit()
        inLabel.sizeToFit()
        outLabel.frame.origin = CGPoint(x: outgoing.frame.minX, y: outgoing.frame.maxY + Theme.space1)
        inLabel.frame.origin = CGPoint(x: incoming.frame.minX, y: incoming.frame.maxY + Theme.space1)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = Theme.NS.viewerStage.cgColor(in: effectiveAppearance)
    }

    /// Shows the frames either side of an edit, or hides the view (nil).
    func show(_ preview: TimelineTrimPreview?) {
        guard let preview, preview.outgoingFrame != nil || preview.incomingFrame != nil else {
            pending = nil
            isHidden = true
            outgoing.contents = nil
            incoming.contents = nil
            return
        }
        if isHidden {
            isHidden = false
            viewDidChangeEffectiveAppearance()
            needsLayout = true
        }
        outLabel.stringValue = preview.outgoingFrame.map { "Out  " + Timecode.string(for: $0, rate: rate) } ?? ""
        inLabel.stringValue = preview.incomingFrame.map { "In  " + Timecode.string(for: $0, rate: rate) } ?? ""
        needsLayout = true
        pending = preview
        renderNext()
    }

    /// Renders the newest request; requests that arrive meanwhile replace each other.
    private func renderNext() {
        guard !rendering, let preview = pending, let engine else { return }
        pending = nil
        rendering = true
        Task { [weak self] in
            async let out = preview.outgoingFrame.asyncMap { try? await engine.renderFrame(at: $0, scale: 0.5) }
            async let into = preview.incomingFrame.asyncMap { try? await engine.renderFrame(at: $0, scale: 0.5) }
            let (a, b) = await (out, into)
            guard let self else { return }
            self.rendering = false
            if !self.isHidden {
                self.outgoing.contents = a.flatMap { $0 }.flatMap { CVPixelBufferGetIOSurface($0.pixelBuffer)?.takeUnretainedValue() }
                self.incoming.contents = b.flatMap { $0 }.flatMap { CVPixelBufferGetIOSurface($0.pixelBuffer)?.takeUnretainedValue() }
                self.shownCount += 1
            }
            self.renderNext()
        }
    }
}

extension Optional where Wrapped: Sendable {
    nonisolated func asyncMap<T: Sendable>(_ transform: @Sendable (Wrapped) async -> T) async -> T? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}
