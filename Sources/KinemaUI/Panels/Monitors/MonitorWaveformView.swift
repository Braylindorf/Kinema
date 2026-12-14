// OWNER: App workstream (W7). The source monitor's picture for a sound-only clip: its waveform, one lane
// per channel, with the playhead as a layer. Peaks come from `MediaLibrary.waveform` off the main thread
// and are redrawn only when the asset or the view's width changes.
import AppKit
import KinemaCore
import KinemaMedia

@MainActor
final class MonitorWaveformView: NSView {
    private let media: MediaLibrary
    private var asset: MediaAsset?
    private var peaks: [[WaveformColumn]] = []
    private var loadedWidth = 0
    private var loadTask: Task<Void, Never>?
    private let playhead = CALayer()
    var time: MediaTime = .zero { didSet { placePlayhead() } }
    var onSeek: ((MediaTime, Bool) -> Void)?

    init(media: MediaLibrary) {
        self.media = media
        super.init(frame: .zero)
        wantsLayer = true
        playhead.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
        layer?.addSublayer(playhead)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Waveform")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("MonitorWaveformView is created in code") }

    override var isFlipped: Bool { true }

    func show(_ asset: MediaAsset?) {
        guard asset?.id != self.asset?.id else { return }
        self.asset = asset
        peaks = []
        loadedWidth = 0
        needsDisplay = true
        load()
    }

    override func layout() {
        super.layout()
        if Int(bounds.width) != loadedWidth { load() }
        placePlayhead()
    }

    private func load() {
        loadTask?.cancel()
        guard let asset, bounds.width > 8 else { return }
        let columns = Int(bounds.width * (window?.backingScaleFactor ?? 2))
        loadedWidth = Int(bounds.width)
        let media = self.media
        loadTask = Task { [weak self] in
            // Conforming may be needed first: ask for the sound (a background job), then the peaks.
            if media.cachedAudio(for: asset) == nil { _ = try? await media.audio(for: asset, sampleRate: asset.info.audio?.sampleRate ?? 48_000) }
            let result = await Task.detached(priority: .utility) {
                await media.waveform(for: asset, range: TimeRange(start: .zero, duration: asset.info.duration), columns: columns)
            }.value
            guard !Task.isCancelled else { return }
            self?.peaks = result
            self?.needsDisplay = true
        }
    }

    private func placePlayhead() {
        let duration = asset?.info.duration.ticks ?? 0
        let x = duration > 0 ? CGFloat(Double(time.ticks) / Double(duration)) * bounds.width : 0
        playhead.backgroundColor = Theme.NS.playhead.cgColor(in: effectiveAppearance)
        playhead.frame = CGRect(x: x.rounded() - 0.5, y: 0, width: 1, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("monitor waveform draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.viewerStage.setFill()
        bounds.fill()
        guard !peaks.isEmpty else {
            let text = asset == nil ? "" : "Reading the waveform…"
            let attributes: [NSAttributedString.Key: Any] = [.font: Theme.nsLabelFont, .foregroundColor: Theme.NS.muted]
            let size = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
            return
        }
        let lanes = CGFloat(peaks.count)
        let laneHeight = bounds.height / lanes
        let scale = window?.backingScaleFactor ?? 2
        Theme.NS.waveform.setFill()
        for (index, channel) in peaks.enumerated() {
            let mid = laneHeight * (CGFloat(index) + 0.5)
            let half = laneHeight * 0.45
            for (column, peak) in channel.enumerated() {
                let x = CGFloat(column) / scale
                let top = mid - CGFloat(peak.max) * half
                let bottom = mid - CGFloat(peak.min) * half
                CGRect(x: x, y: top, width: 1 / scale, height: max(bottom - top, 1 / scale)).fill()
            }
            Theme.NS.line.setFill()
            CGRect(x: 0, y: mid, width: bounds.width, height: 1 / scale).fill()
            Theme.NS.waveform.setFill()
        }
    }

    override func mouseDown(with event: NSEvent) { seek(event, scrub: true) }
    override func mouseDragged(with event: NSEvent) { seek(event, scrub: true) }
    override func mouseUp(with event: NSEvent) { seek(event, scrub: false) }

    private func seek(_ event: NSEvent, scrub: Bool) {
        guard let duration = asset?.info.duration, bounds.width > 0 else { return }
        let x = min(max(convert(event.locationInWindow, from: nil).x / bounds.width, 0), 1)
        onSeek?(MediaTime(ticks: Int64(Double(duration.ticks) * Double(x))), scrub)
    }
}
