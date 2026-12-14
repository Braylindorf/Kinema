// OWNER: Timeline workstream. Stereo peak meters at the panel's right edge: bars with peak hold and clip
// indicators, drawn as layers and fed from `PlaybackEngine.takeAudioLevels()` by a display link that runs
// only while playing. The scale (dB ticks) is drawn once by AppKit; per-frame work only moves layers.
import AppKit
import KinemaCore
import KinemaEngine

@MainActor
final class AudioMetersView: NSView {
    let engine: PlaybackEngine
    /// The scale: −60 dBFS at the bottom to +6 at the top.
    static let floorDB: Float = -60
    static let ceilingDB: Float = 6
    static let ticks: [Float] = [6, 0, -6, -12, -18, -24, -36, -48, -60]
    /// Peak hold lasts this long before falling.
    static let holdSeconds = 1.5
    /// Bars fall at this rate (dB per second) between peaks, like a PPM's return.
    static let fallDBPerSecond: Float = 24

    private var bars: [CALayer] = []
    private var holds: [CALayer] = []
    private var clips: [CALayer] = []
    private(set) var levels: [Float] = [AudioMetersView.floorDB, AudioMetersView.floorDB]
    private(set) var peaks: [Float] = [AudioMetersView.floorDB, AudioMetersView.floorDB]
    private var peakTimes: [CFTimeInterval] = [0, 0]
    private(set) var clipped: [Bool] = [false, false]
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private(set) var ticksRun = 0

    init(engine: PlaybackEngine) {
        self.engine = engine
        super.init(frame: .zero)
        wantsLayer = true
        for _ in 0..<2 {
            let bar = CALayer()
            let hold = CALayer()
            let clip = CALayer()
            for layer in [bar, hold, clip] {
                layer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "backgroundColor": NSNull(), "hidden": NSNull()]
                self.layer?.addSublayer(layer)
            }
            bars.append(bar)
            holds.append(hold)
            clips.append(clip)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel("Audio meters")
        toolTip = "Audio levels. Click the red clip lights to reset them."
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }

    /// Runs the display link while true (playback); when it turns false the bars drop and the link stops.
    var isMetering = false {
        didSet {
            guard isMetering != oldValue else { return }
            if isMetering {
                lastTick = CACurrentMediaTime()
                if link == nil, window != nil {
                    let created = displayLink(target: MeterTick(self), selector: #selector(MeterTick.tick))
                    created.add(to: .main, forMode: .common)
                    link = created
                }
                link?.isPaused = false
            } else {
                link?.isPaused = true
                levels = [AudioMetersView.floorDB, AudioMetersView.floorDB]
                peaks = [AudioMetersView.floorDB, AudioMetersView.floorDB]
                updateLayers()
            }
        }
    }

    var isLinkRunning: Bool { link.map { !$0.isPaused } ?? false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        if isMetering, window != nil {
            let created = displayLink(target: MeterTick(self), selector: #selector(MeterTick.tick))
            created.add(to: .main, forMode: .common)
            link = created
        }
    }

    fileprivate func tick() {
        ticksRun += 1
        let now = CACurrentMediaTime()
        apply(engine.takeAudioLevels(), now: now, elapsed: now - lastTick)
        lastTick = now
    }

    /// Feeds one reading (linear peaks per channel). Mono feeds both bars.
    func apply(_ linear: [Float], now: CFTimeInterval, elapsed: CFTimeInterval) {
        for channel in 0..<2 {
            let value = linear.isEmpty ? 0 : linear[min(channel, linear.count - 1)]
            let dB = value > 0.000_001 ? max(20 * log10(value), Self.floorDB) : Self.floorDB
            let fallen = levels[channel] - Self.fallDBPerSecond * Float(elapsed)
            levels[channel] = max(dB, fallen, Self.floorDB)
            if dB >= peaks[channel] || now - peakTimes[channel] > Self.holdSeconds {
                peaks[channel] = dB
                peakTimes[channel] = now
            }
            if value >= 1 { clipped[channel] = true }
        }
        updateLayers()
    }

    private var meterRect: CGRect { CGRect(x: 6, y: Theme.Timeline.rulerHeight + 10, width: 14, height: max(bounds.height - Theme.Timeline.rulerHeight - 10 - Theme.Timeline.zoomBarHeight - 6, 10)) }

    static func position(_ dB: Float) -> CGFloat { CGFloat((min(max(dB, floorDB), ceilingDB) - floorDB) / (ceilingDB - floorDB)) }

    private func updateLayers() {
        let rect = meterRect
        let barWidth = (rect.width - 2) / 2
        let appearance = effectiveAppearance
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for channel in 0..<2 {
            let x = rect.minX + CGFloat(channel) * (barWidth + 2)
            let height = rect.height * Self.position(levels[channel])
            bars[channel].frame = CGRect(x: x, y: rect.maxY - height, width: barWidth, height: height)
            bars[channel].backgroundColor = (levels[channel] > -6 ? Theme.NS.meterHot : Theme.NS.meter).cgColor(in: appearance)
            let holdY = rect.maxY - rect.height * Self.position(peaks[channel])
            holds[channel].frame = CGRect(x: x, y: holdY - 1, width: barWidth, height: 2)
            holds[channel].backgroundColor = Theme.NS.fg.cgColor(in: appearance)
            holds[channel].isHidden = peaks[channel] <= Self.floorDB
            clips[channel].frame = CGRect(x: x, y: rect.minY - 7, width: barWidth, height: 5)
            clips[channel].backgroundColor = (clipped[channel] ? Theme.NS.meterClip : Theme.NS.line).cgColor(in: appearance)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        updateLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayers()
    }

    override func mouseDown(with event: NSEvent) {
        clipped = [false, false]
        updateLayers()
    }

    override func draw(_ dirtyRect: NSRect) { BenchProbe.measure("meters draw") { drawContents(dirtyRect) } }

    private func drawContents(_ dirtyRect: NSRect) {
        Theme.NS.surface.setFill()
        bounds.fill()
        Theme.NS.line.setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
        let rect = meterRect
        Theme.NS.stage.setFill()
        NSRect(x: rect.minX - 1, y: rect.minY - 1, width: rect.width + 2, height: rect.height + 2).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular),
                                                         .foregroundColor: Theme.NS.muted]
        for tick in Self.ticks {
            let y = rect.maxY - rect.height * Self.position(tick)
            Theme.NS.lineStrong.setFill()
            NSRect(x: rect.maxX + 1, y: y, width: 3, height: 1).fill()
            let text = NSAttributedString(string: tick > 0 ? "+\(Int(tick))" : "\(Int(tick))", attributes: attributes)
            text.draw(at: NSPoint(x: rect.maxX + 5, y: y - text.size().height / 2))
        }
    }

    /// Draws the layers' current state into a snapshot (`cacheDisplay` doesn't capture plain sublayers).
    func drawSnapshot(in context: CGContext, frame: CGRect) {
        for layer in bars + holds + clips where !layer.isHidden {
            context.setFillColor(layer.backgroundColor ?? .clear)
            context.fill(layer.frame.offsetBy(dx: frame.minX, dy: frame.minY))
        }
    }

    isolated deinit { link?.invalidate() }
}

@MainActor
private final class MeterTick: NSObject {
    private weak var view: AudioMetersView?
    init(_ view: AudioMetersView) { self.view = view }
    @objc func tick() { view?.tick() }
}
