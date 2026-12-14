// OWNER: App workstream (A1). The scopes panel for the Color workspace: a waveform, RGB parade, vectorscope
// or histogram of the program monitor's picture, drawn by `ScopeRenderer` off the main thread from the
// program engine's frames (AppKit: the frames never touch SwiftUI state). One render is in flight at a time
// and newer frames replace waiting ones, so playback is never held up. The engine is observed only while
// the panel is in a window and showing; when it appears it renders the frame under the playhead at once.
import AppKit
import KinemaCore
import KinemaEngine
import KinemaRender
import SwiftUI

@MainActor
final class ScopeView: NSView {
    let engine: PlaybackEngine
    private let renderer: ScopeRenderer?
    private let picture = CALayer()
    private var observation: EngineObservation?
    private let inbox = ScopeInbox()
    var kind: ScopeKind = .waveform { didSet { if kind != oldValue { renderLatest() } } }
    var options = ScopeOptions() { didSet { if options != oldValue { renderLatest() } } }
    private(set) var renderedCount = 0

    init(engine: PlaybackEngine) {
        self.engine = engine
        renderer = try? ScopeRenderer()
        super.init(frame: .zero)
        wantsLayer = true
        picture.contentsGravity = .resize
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(picture)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Video scope")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ScopeView is created in code") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.backgroundColor = CGColor(gray: 0.07, alpha: 1)
        followEngine()
    }

    override func viewDidHide() { super.viewDidHide(); followEngine() }
    override func viewDidUnhide() { super.viewDidUnhide(); followEngine() }

    /// Observes the engine while showing in a window, and stops when not.
    private func followEngine() {
        let showing = window != nil && !isHiddenOrHasHiddenAncestor
        guard showing != (observation != nil) else { return }
        guard showing else { observation = nil; return }
        let inbox = self.inbox
        observation = engine.observeFrames { [weak self] frame in
            guard inbox.put(frame) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.renderLatest() } }
        }
        seedWithCurrentFrame()
    }

    /// The picture under the playhead right now (the engine only sends frames when something changes).
    private func seedWithCurrentFrame() {
        let engine = self.engine
        let time = engine.currentTime
        Task { [weak self] in
            guard let frame = try? await engine.renderFrame(at: time, scale: 0.5), let self, self.observation != nil else { return }
            if self.inbox.put(frame) { self.renderLatest() }
        }
    }

    override func layout() {
        super.layout()
        picture.frame = bounds
        picture.contentsScale = window?.backingScaleFactor ?? 2
    }

    private func renderLatest() {
        // Check the view first: claiming a frame marks the inbox busy, and a claim that is then
        // abandoned would stop the scopes for good.
        guard let renderer, !isHiddenOrHasHiddenAncestor, bounds.width > 4,
              let frame = inbox.take() ?? inbox.claimLast() else { return }
        let scale = window?.backingScaleFactor ?? 2
        let size = PixelSize(width: Int(bounds.width * scale), height: Int(bounds.height * scale))
        let kind = self.kind
        let options = self.options
        let inbox = self.inbox
        Task { [weak self] in
            let result = try? await renderer.render(kind, of: frame, size: size, options: options)
            // Released on every path, also when the render failed or the panel went away.
            inbox.finished()
            guard let self else { return }
            if let result {
                self.picture.contents = CVPixelBufferGetIOSurface(result.pixelBuffer)?.takeUnretainedValue()
                self.lastImage = result
                self.renderedCount += 1
            }
            if inbox.hasWaiting { self.renderLatest() }
        }
    }

    private(set) var lastImage: VideoFrame?
}

/// The newest frame waiting for a scope render, and whether one is in flight.
nonisolated private final class ScopeInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: VideoFrame?
    private var busy = false
    private(set) var last: VideoFrame?

    /// Stores the frame; true when the caller should start a render.
    func put(_ frame: VideoFrame) -> Bool {
        lock.withLock {
            waiting = frame
            last = frame
            return !busy
        }
    }

    func take() -> VideoFrame? {
        lock.withLock {
            guard !busy, let frame = waiting else { return nil }
            waiting = nil
            busy = true
            return frame
        }
    }

    /// The last frame again (to redraw after an option changes), claimed like `take`: nil while a
    /// render is in flight.
    func claimLast() -> VideoFrame? {
        lock.withLock {
            guard !busy, let frame = last else { return nil }
            busy = true
            return frame
        }
    }

    func finished() { lock.withLock { busy = false } }
    var hasWaiting: Bool { lock.withLock { waiting != nil } }
}

struct ScopesPanelView: View {
    let session: EditorSession
    @Bindable var state: WorkspaceState
    @State private var brightness = 1.0
    @State private var channels = 0
    @State private var graticule = 0

    private var kind: ScopeKind { ScopeKind.allCases[min(max(state.scopeKind, 0), ScopeKind.allCases.count - 1)] }

    private var options: ScopeOptions {
        ScopeOptions(brightness: Float(brightness),
                     channels: [ScopeOptions.Channels.automatic, .luma, .rgb, .all][min(max(channels, 0), 3)],
                     graticule: [ScopeOptions.Graticule.full, .lines, .none][min(max(graticule, 0), 2)])
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.space2) {
                Picker("", selection: $state.scopeKind) {
                    Text("Waveform").tag(0)
                    Text("RGB Parade").tag(1)
                    Text("Vectorscope").tag(2)
                    Text("Histogram").tag(3)
                }
                .pickerStyle(.menu).labelsHidden().fixedSize().controlSize(.small)
                .help("Scope")
                Spacer(minLength: 0)
                Menu {
                    Picker("Channels", selection: $channels) {
                        Text("Automatic").tag(0)
                        Text("Luma").tag(1)
                        Text("RGB").tag(2)
                        Text("All").tag(3)
                    }
                    Picker("Graticule", selection: $graticule) {
                        Text("Full").tag(0)
                        Text("Lines Only").tag(1)
                        Text("None").tag(2)
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3").font(.system(size: Theme.iconMedium))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Scope channels and graticule")
                .accessibilityLabel("Scope options")
                Slider(value: $brightness, in: 0.25...4).frame(width: 72).controlSize(.mini)
                    .help("Trace brightness")
                    .accessibilityLabel("Trace brightness")
            }
            .padding(.horizontal, Theme.space2)
            .frame(height: Theme.panelHeaderHeight)
            HLine()
            ScopeRepresentable(engine: session.program, kind: kind, options: options)
        }
        .background(Theme.surface)
    }
}

struct ScopeRepresentable: NSViewRepresentable {
    let engine: PlaybackEngine
    let kind: ScopeKind
    let options: ScopeOptions

    func makeNSView(context: Context) -> ScopeView { ScopeView(engine: engine) }
    func updateNSView(_ view: ScopeView, context: Context) {
        view.kind = kind
        view.options = options
    }
}
