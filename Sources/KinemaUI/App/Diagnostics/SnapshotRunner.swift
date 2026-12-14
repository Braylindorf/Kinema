// OWNER: App workstream (W7). Design check (the house pattern from Spectra): renders the main window, every
// workspace, panel state and dialog offscreen to PNGs in light and dark, at 1440×900 and 1920×1200, with a
// generated demo project, then quits. Nothing appears on screen and no sound plays.
//
//   KINEMA_SNAPSHOT=<folder> [KINEMA_SNAPSHOT_MEDIA=<folder of media>] build/Kinema.app/Contents/MacOS/Kinema
import AppKit
import KinemaCore
import KinemaEngine
import KinemaRender
import SwiftUI

/// A view that can draw itself offscreen, Metal content included (`cacheDisplay` can't see Metal). The
/// snapshot runner draws each one's own image into the capture in place of what `cacheDisplay` drew.
@MainActor public protocol OffscreenSnapshotting: AnyObject {
    func snapshotImage(scale: CGFloat) -> CGImage?
}

extension TimelinePanelView: OffscreenSnapshotting {}

@MainActor
private final class ImageBox { var image: CGImage? }

@MainActor
enum SnapshotRunner {
    static func startIfRequested() -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["KINEMA_SNAPSHOT"] else { return false }
        let dir = URL(fileURLWithPath: folder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSApp.setActivationPolicy(.accessory)
        Task {
            await run(dir: dir, media: env["KINEMA_SNAPSHOT_MEDIA"].map { URL(fileURLWithPath: $0) })
            exit(0)
        }
        return true
    }

    static func run(dir: URL, media: URL?) async {
        log(dir, "snapshot run started")
        guard let services = try? EngineServices() else { log(dir, "no engine services"); return }
        try? await services.compositor.warmUp()
        let session = EditorSession(services: services, usesAudioDevice: false)
        let scratchDefaults = "kinema.diagnostics.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: scratchDefaults) }
        let controller = MainWindowController(session: session, frame: NSRect(x: -30_000, y: -30_000, width: 1440, height: 900),
                                              layoutDefaults: UserDefaults(suiteName: scratchDefaults) ?? .standard)
        guard let window = controller.window else { return }
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFrontRegardless()

        // Empty states.
        for size in sizes { await shootWindow(controller, "empty", size: size, dir: dir) }

        // A demo project.
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("kinema-snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        var urls: [URL] = []
        if let media {
            urls = (try? FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil))?.filter(MediaFiles.isMedia) ?? []
        }
        if urls.isEmpty {
            do { urls = try await Task.detached(priority: .userInitiated) { try DemoMedia.make(in: temp) }.value }
            catch { log(dir, "demo media failed: \(error)") }
        }
        await DemoProject.build(session: session, urls: urls)
        controller.workspace.observer.refreshAll()
        await waitForPicture(controller)
        for size in sizes { await shootWindow(controller, "editing", size: size, dir: dir) }

        // Other workspaces.
        for preset in [WorkspacePreset.color, .audio, .effects] {
            controller.state.preset = preset
            controller.workspace.presetChanged()
            await shootWindow(controller, "workspace-\(preset.rawValue)", size: sizes[0], dir: dir)
        }
        controller.state.preset = .editing
        controller.workspace.presetChanged()

        // Project panel as icons, and a search.
        controller.state.projectViewIsGrid = true
        await shootWindow(controller, "project-grid", size: sizes[0], dir: dir, appearances: ["dark"])
        controller.state.projectViewIsGrid = false
        controller.state.projectSearch = "a"
        await shootWindow(controller, "project-search", size: sizes[0], dir: dir, appearances: ["dark"])
        controller.state.projectSearch = ""

        // Inspector states: a title, a transition, nothing, every control kind.
        if let title = session.timeline?.allClips.first(where: { if case .title = $0.content { true } else { false } }) {
            session.selectedClipIDs = [title.id]
            session.program.seek(to: title.start + MediaTime(seconds: 0.5))
            await settle(controller, frames: 10)
            await shootWindow(controller, "inspector-title", size: sizes[1], dir: dir)
        }
        if let transition = session.timeline?.videoTracks.flatMap(\.transitions).first {
            session.selectedClipIDs = []
            session.selectedTransitionID = transition.id
            await shootWindow(controller, "inspector-transition", size: sizes[0], dir: dir, appearances: ["dark"])
            session.selectedTransitionID = nil
        }
        session.selectedClipIDs = []
        await shootWindow(controller, "inspector-sequence", size: sizes[0], dir: dir, appearances: ["light"])
        EffectCatalog.extraEffects = [probeDescriptor]
        if let clip = session.timeline?.videoTracks[0].clips.first {
            SessionCommands(session).applyEffect(probeDescriptor, to: [clip.id])
            session.selectedClipIDs = [clip.id]
            session.program.seek(to: clip.start + MediaTime(seconds: 0.4))
            await settle(controller, frames: 10)
            controller.workspace.observer.refreshInspector()
            await shootWindow(controller, "inspector-controls", size: sizes[1], dir: dir)
            // The whole inspector at once, taller than any window, to check every control kind.
            let inspector = AnyView(InspectorView(session: session, facts: controller.workspace.observer.inspector, observer: controller.workspace.observer,
                                                  state: controller.state, library: .shared).frame(width: 340, height: 1500))
            for appearance in ["dark", "light"] { await shootView(inspector, name: "inspector-probe-\(appearance)", appearance: appearance, dir: dir) }
            // At the panel's narrowest: names truncate, numbers never wrap.
            let narrow = AnyView(InspectorView(session: session, facts: controller.workspace.observer.inspector, observer: controller.workspace.observer,
                                               state: controller.state, library: .shared).frame(width: Theme.inspectorMinWidth, height: 900))
            await shootView(narrow, name: "inspector-narrow-dark", appearance: "dark", dir: dir)
        }

        // The colour wheels of the Color effect, with a warm gain and a cool lift.
        if let grade = EffectCatalog.descriptor(for: "color.lumetri"), let clip = session.timeline?.videoTracks[0].clips.first {
            var effect = grade.makeInstance()
            effect.params["gain"] = AnimatedValue(.color(RGBAColor(red: 0.6, green: 0.52, blue: 0.42)))
            effect.params["lift"] = AnimatedValue(.color(RGBAColor(red: 0.46, green: 0.5, blue: 0.56)))
            var graded = clip
            graded.effects = [effect]
            let wheels = AnyView(ColorWheelsRow(specs: ColorWheelMath.wheelParameters(grade), effect: effect, clip: graded, time: graded.start,
                                                editor: ParamEditor(session: session)).frame(width: 340))
            for appearance in ["dark", "light"] { await shootView(wheels, name: "color-wheels-\(appearance)", appearance: appearance, dir: dir) }
        }

        // Safe margins and a zoomed program monitor.
        controller.state.showsSafeMargins = true
        if let clip = session.timeline?.videoTracks.last(where: { !$0.clips.isEmpty })?.clips.first { session.selectedClipIDs = [clip.id] }
        await shootWindow(controller, "program-overlays", size: sizes[0], dir: dir, appearances: ["dark"])
        controller.state.showsSafeMargins = false

        // Dialogs and windows on their own.
        let dialogs: [(String, WorkspaceDialog)] = [("dialog-export", .export), ("dialog-new-sequence", .newSequence),
                                                   ("dialog-speed", .speedDuration), ("dialog-gain", .audioGain),
                                                   ("dialog-paste-attributes", .pasteAttributes), ("dialog-color-matte", .colorMatte)]
        if let clip = session.timeline?.videoTracks[0].clips.first {
            session.selectedClipIDs = [clip.id]
            SessionCommands(session).copy()
        }
        for (name, dialog) in dialogs {
            for appearance in ["dark", "light"] { await shootView(controller.dialogView(dialog), name: "\(name)-\(appearance)", appearance: appearance, dir: dir) }
        }
        if let marker = session.timeline?.markers.first {
            await shootView(controller.dialogView(.editMarker(marker.id)), name: "dialog-marker-dark", appearance: "dark", dir: dir)
        }
        let entries = NSApp.mainMenu.map { MainMenu.shortcuts(in: $0) } ?? MainMenu.shortcuts(in: MainMenu.build())
        for appearance in ["dark", "light"] {
            await shootView(AnyView(SettingsView(settings: AppSettings(defaults: UserDefaults(suiteName: "kinema.snapshot") ?? .standard), media: services.media)),
                            name: "settings-\(appearance)", appearance: appearance, dir: dir)
            await shootView(AnyView(ShortcutsView(entries: entries)), name: "shortcuts-\(appearance)", appearance: appearance, dir: dir)
        }
        let queue = ExportJobs(services: services)
        if let timeline = session.timeline {
            await queue.add(timeline: timeline, project: session.project, range: TimeRange(start: .zero, duration: MediaTime(seconds: 1)),
                            settings: ExportSettings(), to: temp.appendingPathComponent("Queue Check.mp4"), estimatedBytes: 4_000_000)
            await queue.waitUntilIdle()
        }
        await shootView(AnyView(ExportQueueView(queue: queue)), name: "export-queue-dark", appearance: "dark", dir: dir)
        EffectCatalog.extraEffects = []
        log(dir, "done")
    }

    static let sizes = [NSSize(width: 1440, height: 900), NSSize(width: 1920, height: 1200)]

    /// Every control kind the inspector can draw, to check its generated layout.
    static let probeDescriptor = EffectDescriptor(
        id: "probe.controls", name: "Control Layout Check", category: "Probe", kind: .video,
        parameters: [
            .slider("amount", "Amount", min: 0, max: 100, default: 50, unit: "%", group: "Basic"),
            ParameterSpec(id: "angle", name: "Angle", kind: .angle, defaultValue: .number(30), group: "Basic"),
            ParameterSpec(id: "center", name: "Center", kind: .point, defaultValue: .point(0.5, 0.5), group: "Basic"),
            ParameterSpec(id: "tint", name: "Tint", kind: .color, defaultValue: .color(RGBAColor(red: 0.9, green: 0.5, blue: 0.2)), group: "Look"),
            ParameterSpec(id: "invert", name: "Invert Mask", kind: .toggle, defaultValue: .bool(false), group: "Look"),
            ParameterSpec(id: "mode", name: "Mode", kind: .choice(["Soft", "Hard", "Linear"]), defaultValue: .choice(0), group: "Look", isAnimatable: false),
            ParameterSpec(id: "label", name: "Label", kind: .text, defaultValue: .text("Shot 12A"), group: "Look", isAnimatable: false),
            ParameterSpec(id: "lut", name: "LUT", kind: .file(extensions: ["cube"]), defaultValue: .text(""), group: "Look", isAnimatable: false),
            ParameterSpec(id: "curve", name: "Curve", kind: .curve,
                          defaultValue: .curve([CurvePoint(x: 0, y: 0), CurvePoint(x: 0.3, y: 0.22), CurvePoint(x: 0.7, y: 0.82), CurvePoint(x: 1, y: 1)]), group: "Curves"),
        ])

    // MARK: Capture

    static func settle(_ controller: MainWindowController, frames: Int = 6) async {
        for _ in 0..<frames {
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            controller.window?.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Waits (up to ten seconds, on a busy machine the first decode compiles pipelines) for both monitors
    /// to show a frame.
    static func waitForPicture(_ controller: MainWindowController) async {
        let workspace = controller.workspace!
        for _ in 0..<200 where workspace.program.viewer.currentFrame == nil || workspace.source.viewer.currentFrame == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    static func shootWindow(_ controller: MainWindowController, _ name: String, size: NSSize, dir: URL, appearances: [String] = ["dark", "light"]) async {
        guard let window = controller.window else { return }
        window.setContentSize(size)
        for appearance in appearances {
            let look = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
            NSApp.appearance = look
            window.appearance = look
            await settle(controller)
            let label = "\(name)-\(Int(size.width))-\(appearance)"
            let pictures = await viewerPictures(in: window)
            if let image = capture(window: window, viewerPictures: pictures) { write(image, to: dir.appendingPathComponent("\(label).png")) }
        }
    }

    static func shootView(_ content: AnyView, name: String, appearance: String, dir: URL) async {
        let look = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        NSApp.appearance = look
        let host = NSHostingView(rootView: content.background(Theme.surface))
        host.appearance = look
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = look
        window.contentView = host
        window.orderFrontRegardless()
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
        if let rep = rep(for: host) { write(rep, to: dir.appendingPathComponent("\(name).png")) }
        window.orderOut(nil)
    }

    /// Each visible monitor's own offscreen drawing (stage, picture, guides), by view.
    static func viewerPictures(in window: NSWindow) async -> [ObjectIdentifier: CGImage] {
        var result: [ObjectIdentifier: CGImage] = [:]
        func viewers(_ view: NSView) -> [ViewerView] {
            if view.isHiddenOrHasHiddenAncestor { return [] }
            return (view as? ViewerView).map { [$0] } ?? [] + view.subviews.flatMap(viewers)
        }
        for viewer in viewers(window.contentView?.superview ?? NSView()) where viewer.bounds.width > 0 {
            // Bounded: a drawing that doesn't finish in time leaves the monitor to the on-screen picture.
            let box = ImageBox()
            Task { box.image = try? await viewer.snapshotImage() }
            let deadline = CACurrentMediaTime() + 3
            while box.image == nil, CACurrentMediaTime() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            if let image = box.image { result[ObjectIdentifier(viewer)] = image }
        }
        return result
    }

    /// The window's frame view (title bar and toolbar included) with the monitors' pictures and any
    /// offscreen-drawn panels composited in.
    static func capture(window: NSWindow, viewerPictures: [ObjectIdentifier: CGImage] = [:]) -> NSBitmapImageRep? {
        guard let content = window.contentView else { return nil }
        let root = content.superview ?? content
        guard let rep = rep(for: root) else { return nil }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return rep }
        func place(_ view: NSView, _ rect: CGRect) -> CGRect {
            let r = view.convert(rect, to: root)
            return CGRect(x: r.minX, y: root.isFlipped ? root.bounds.height - r.maxY : r.minY, width: r.width, height: r.height)
        }
        func overlay(_ view: NSView) {
            guard view.bounds.width > 0, let layer = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: layer)
            if let cg = layer.cgImage { context.cgContext.draw(cg, in: place(view, view.bounds)) }
        }
        func visit(_ view: NSView) {
            if view.isHiddenOrHasHiddenAncestor { return }
            if let viewer = view as? ViewerView, let drawn = viewerPictures[ObjectIdentifier(viewer)] {
                context.cgContext.interpolationQuality = .high
                context.cgContext.draw(drawn, in: place(viewer, viewer.bounds))
                for sibling in viewer.superview?.subviews.drop(while: { $0 !== viewer }).dropFirst() ?? [] where sibling is MonitorOverlayView {
                    overlay(sibling)
                }
            } else if let viewer = view as? ViewerView, let frame = viewer.currentFrame, let image = PixelBuffers.cgImage(from: frame.pixelBuffer) {
                context.cgContext.interpolationQuality = .high
                context.cgContext.draw(image, in: place(viewer, viewer.pictureRect))
                // Redraw what sits above the picture (the overlay with handles and margins).
                for sibling in viewer.superview?.subviews.drop(while: { $0 !== viewer }).dropFirst() ?? [] where sibling is MonitorOverlayView {
                    overlay(sibling)
                }
            }
            if let snapshotting = view as? OffscreenSnapshotting, let image = snapshotting.snapshotImage(scale: 2) {
                context.cgContext.draw(image, in: place(view, view.bounds))
                return  // the view drew its whole subtree
            }
            if let scope = view as? ScopeView, let frame = scope.lastImage, let image = PixelBuffers.cgImage(from: frame.pixelBuffer) {
                context.cgContext.draw(image, in: place(scope, scope.bounds))
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        context.flushGraphics()
        return rep
    }

    static func rep(for view: NSView) -> NSBitmapImageRep? {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    static func write(_ rep: NSBitmapImageRep, to url: URL) {
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    static func log(_ dir: URL, _ line: String) {
        let url = dir.appendingPathComponent("snapshot.log")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + line + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// A small, realistic project for snapshots, the self-test and the bench.
@MainActor
enum DemoProject {
    static func build(session: EditorSession, urls: [URL]) async {
        let assets = await session.importMedia(urls)
        let commands = SessionCommands(session)
        let movies = assets.filter { $0.kind == .video }
        session.addTimeline(Timeline(name: "Harbor Story", settings: TimelineSettings(size: .hd1080, frameRate: .fps30)))
        // Bins.
        let footage = commands.newBin(named: "Footage")
        let sound = commands.newBin(named: "Sound")
        commands.move(assets: Set(movies.prefix(3).map(\.id)), bins: [], into: footage)
        commands.move(assets: Set(assets.filter { $0.kind == .audio }.map(\.id)), bins: [], into: sound)
        if let first = movies.first { commands.setAssetLabel(.mango, for: [first.id]) }
        if movies.count > 1 { commands.setAssetLabel(.cerulean, for: [movies[1].id]) }
        guard let timeline = session.timeline else { return }
        // V1/A1: the movies back to back; V2: the last one over the middle.
        var cursor = MediaTime.zero
        var placed: [PlacedClip] = []
        for asset in movies.prefix(3) {
            let clips = timeline.makeClips(for: asset, at: cursor, videoTrack: 0, audioTrack: 0)
            placed += clips
            cursor = clips.map(\.clip.end).max() ?? cursor
        }
        if let overlay = movies.dropFirst(3).first {
            var clips = timeline.makeClips(for: overlay, at: MediaTime(seconds: 5), videoTrack: 1, audioTrack: 1)
            for index in clips.indices where clips[index].address.kind == .video {
                clips[index].clip.transform.scale = .point(0.42, 0.42)
                clips[index].clip.transform.position = .point(0.74, 0.28)
            }
            placed += clips
        }
        if let tone = assets.first(where: { $0.kind == .audio }) {
            placed += timeline.makeClips(for: tone, at: .zero, videoTrack: nil, audioTrack: 2)
        }
        session.editTimeline("Assemble") { $0.place(placed, mode: .overwrite) }
        // A dissolve at the first cut, a title, markers, marks, an effect, and animated opacity.
        if let first = session.timeline?.videoTracks[0].clips.first {
            session.program.seek(to: first.end)
            commands.applyDefaultTransition(.video)
        }
        session.program.seek(to: MediaTime(seconds: 1))
        commands.newTitle(text: "Harbor Story", duration: MediaTime(seconds: 4))
        for (seconds, name, color) in [(2.0, "Wide", LabelColor.green), (6.5, "Interview", .mango), (10.0, "B-roll", .cerulean)] {
            session.program.seek(to: MediaTime(seconds: seconds))
            commands.addMarker(name: name, color: color)
        }
        session.editTimeline("Mark") { $0.inPoint = MediaTime(seconds: 3); $0.outPoint = MediaTime(seconds: 9) }
        if let second = session.timeline?.videoTracks[0].clips.dropFirst().first, let invert = EffectCatalog.descriptor(for: "stylize.invert") {
            commands.applyEffect(invert, to: [second.id])
            session.editTimeline("Animate") { timeline in
                timeline.updateClip(second.id) { clip in
                    let a = clip.sourceTime(at: clip.start), b = clip.sourceTime(at: clip.start + MediaTime(seconds: 1.5))
                    clip.transform.opacity = AnimatedValue(.number(1), keyframes: [Keyframe(time: a, value: .number(0.2), interpolation: .easeOut),
                                                                                  Keyframe(time: b, value: .number(1))])
                }
            }
            session.selectedTransitionID = nil
            session.selectedClipIDs = SessionCommands(session).expandLinks([second.id])
            session.program.seek(to: second.start + MediaTime(seconds: 0.6))
        }
        if let source = movies.first {
            session.openInSource(source.id)
            session.edit("Mark Source") { project in
                guard let index = project.assets.firstIndex(where: { $0.id == source.id }) else { return }
                project.assets[index].markIn = MediaTime(seconds: 0.5)
                project.assets[index].markOut = MediaTime(seconds: 3)
            }
            session.source.seek(to: MediaTime(seconds: 1.2))
        }
        session.statusMessage = "Imported \(assets.count) files"
    }
}
