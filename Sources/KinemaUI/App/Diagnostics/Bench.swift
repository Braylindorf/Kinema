// OWNER: App workstream (W7). Release measurements of the app's own paths: launch to a usable window, the
// main thread's time per input event while a timeline drag previews (every panel that watches the session
// re-evaluates then), the inspector's scrub, and idle CPU with nothing playing. Writes bench.txt and quits.
// Run it from a release build:
//
//   KINEMA_BENCH=<folder> build/Kinema.app/Contents/MacOS/Kinema
import AppKit
import Darwin
import KinemaCore
import KinemaEngine

@MainActor
enum Bench {
    static func startIfRequested() -> Bool {
        guard let folder = ProcessInfo.processInfo.environment["KINEMA_BENCH"] else { return false }
        NSApp.setActivationPolicy(.accessory)
        Task {
            let dir = URL(fileURLWithPath: folder)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let report = await run()
            try? report.write(to: dir.appendingPathComponent("bench.txt"), atomically: true, encoding: .utf8)
            exit(0)
        }
        return true
    }

    /// Mouse moves in the drag and value changes in the scrub: 240 (two seconds at 120 Hz), or
    /// `KINEMA_BENCH_EVENTS` to hold each long enough to profile with `sample`.
    static var eventCount: Int { ProcessInfo.processInfo.environment["KINEMA_BENCH_EVENTS"].flatMap(Int.init).map { max($0, 1) } ?? 240 }

    /// CPU time this thread has used, in seconds.
    static func threadCPU() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
    }

    /// CPU time the whole process has used, in seconds.
    static func processCPU() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6 + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    }

    static func run() async -> String {
        var lines: [String] = ["Kinema app bench (\(ProcessInfo.processInfo.processorCount) cores)"]
        func add(_ name: String, _ value: Double, _ unit: String) { lines.append("\(name): \(String(format: "%.3f", value)) \(unit)") }

        // Launch: process start to a laid-out, displayed main window.
        guard let services = try? EngineServices() else { return "no engine services" }
        let session = EditorSession(services: services, usesAudioDevice: false)
        let scratchDefaults = "kinema.diagnostics.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: scratchDefaults) }
        let controller = MainWindowController(session: session, frame: NSRect(x: -30_000, y: -30_000, width: 1440, height: 900),
                                              layoutDefaults: UserDefaults(suiteName: scratchDefaults) ?? .standard)
        guard let window = controller.window else { return "no window" }
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        add("launch_to_window_s", Date().timeIntervalSince(KinemaLauncher.processStart), "s (process start to a displayed window)")

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("kinema-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let urls = (try? await Task.detached { try DemoMedia.make(in: temp, seconds: 3) }.value) ?? []
        await DemoProject.build(session: session, urls: urls)
        // Make the sequence long: 600 more clips on V1 and A1 (2,000 clips' worth of rows is W8's bench).
        if let asset = session.project.assets.first(where: { $0.kind == .video }), let timeline = session.timeline {
            var placed: [PlacedClip] = []
            var cursor = timeline.duration
            for _ in 0..<600 {
                let clips = timeline.makeClips(for: asset, at: cursor, videoTrack: 0, audioTrack: 0)
                placed += clips
                cursor = clips.map(\.clip.end).max() ?? cursor
            }
            session.editTimeline("Bench") { $0.place(placed, mode: .overwrite) }
        }
        for _ in 0..<10 { await pump(window) }
        lines.append("clips: \(session.timeline?.allClips.count ?? 0)")
        // How many AppKit views each panel puts in the window: every layout pass walks all of them.
        func count(_ view: NSView) -> Int { 1 + view.subviews.reduce(0) { $0 + count($1) } }
        if let workspace = controller.workspace {
            let panes: [(String, NSView)] = [("left pane", workspace.left), ("source monitor", workspace.source), ("program monitor", workspace.program),
                                             ("inspector", workspace.inspector), ("timeline", workspace.timeline), ("status bar", workspace.status)]
            lines.append("views: \(window.contentView.map { count($0) } ?? 0) in the window (" + panes.map { "\($0.0) \(count($0.1))" }.joined(separator: ", ") + ")")
        }

        // A timeline drag through the real timeline panel: mouse-down on a clip, 240 mouse moves at 120 Hz,
        // mouse-up (one undo step). The main thread's CPU over the whole drag, divided by the moves, is the
        // cost per input event (it includes coalesced and throttled work that lands between moves); the model
        // operation's own share is measured apart and subtracted.
        // The cadence's own cost: the same 120 Hz loop with nothing changing (run-loop hops, layout and display
        // passes that find nothing to do, timer wake-ups). Subtract it from the per-event numbers below.
        let (idleLoop, idleEvents) = await paced(window, events: 240) { _ in }
        add("pacing_baseline_per_event_ms", idleLoop / Double(idleEvents) * 1000, "ms (the loop alone, nothing changing)")
        await panelDrag(controller: controller, session: session, window: window, baseline: idleLoop / Double(idleEvents), add: add)

        // An inspector scrub: 240 changes of the selected clip's opacity at 120 Hz through the path the
        // inspector's scrubby number takes (an interactive change previewed on every move), with every panel up.
        if let clip = session.timeline?.videoTracks[0].clips.first, let change = InteractiveChange(session) {
            session.selectedTransitionID = nil
            session.selectedClipIDs = [clip.id]
            controller.workspace.observer.refreshInspector()
            for _ in 0..<10 { await pump(window) }
            // The model operation alone (the value change on a copy of the timeline), for the same steps.
            var model = 0.0
            if let base = session.timeline {
                let modelStart = threadCPU()
                for step in 1...240 {
                    var changed = base
                    SessionCommands.apply(.number(Double(step % 100) / 100), for: .opacity, clips: [clip.id], at: clip.start, in: &changed)
                }
                model = (threadCPU() - modelStart) / 240
            }
            let (cpu, events) = await paced(window, events: eventCount) { step in
                BenchProbe.measure("preview (value change and engine sync)") {
                    change.update { SessionCommands.apply(.number(Double(step % 100) / 100), for: .opacity, clips: [clip.id], at: clip.start, in: &$0) }
                }
            }
            add("inspector_scrub_main_thread_per_event_ms", cpu / Double(events) * 1000, "ms (mean, 120 Hz, every panel up)")
            add("inspector_scrub_model_per_event_ms", model * 1000, "ms (the value change alone)")
            add("inspector_scrub_beyond_model_per_event_ms", (cpu / Double(events) - model) * 1000, "ms (everything but the model operation)")
            breakdown("scrub", cpu: cpu, events: events, baseline: idleLoop / Double(idleEvents), add: add)
            change.cancel()
        }

        // Idle: nothing playing, nothing changing, for five seconds.
        for _ in 0..<20 { await pump(window) }
        try? await Task.sleep(for: .seconds(1))
        let viewer = controller.workspace.program.viewer
        let frames = viewer.presentedFrameCount
        let cpu = processCPU()
        let wall = CACurrentMediaTime()
        try? await Task.sleep(for: .seconds(5))
        let idle = (processCPU() - cpu) / (CACurrentMediaTime() - wall) * 100
        add("idle_cpu_percent", idle, "% of one core over 5 s")
        lines.append("idle_viewer_frames: \(viewer.presentedFrameCount - frames)")
        lines.append("idle_meter_running: \(controller.workspace.timeline.meters.isLinkRunning)")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Runs `body` `events` times at 120 Hz, pumping the run loop after each, and returns the main thread's
    /// CPU seconds over the whole run (including whatever the events scheduled for later) and the count.
    static func paced(_ window: NSWindow, events: Int, _ body: (Int) -> Void) async -> (Double, Int) {
        BenchProbe.reset()
        BenchProbe.isEnabled = true
        defer { BenchProbe.isEnabled = false }
        let interval = 1.0 / 120
        let start = threadCPU()
        let began = CACurrentMediaTime()
        for step in 1...events {
            body(step)
            await pump(window)
            let due = began + Double(step) * interval
            let wait = due - CACurrentMediaTime()
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        }
        // Let throttled work (the inspector's 30 Hz refresh) land and be counted.
        try? await Task.sleep(for: .milliseconds(100))
        await pump(window)
        return (threadCPU() - start, events)
    }

    static func panelDrag(controller: MainWindowController, session: EditorSession, window: NSWindow, baseline: Double,
                          add: (String, Double, String) -> Void) async {
        let panel = controller.workspace.timeline
        guard let timeline = session.timeline, let clip = timeline.videoTracks[0].clips.dropFirst().first else { return }
        session.tool = .selection
        session.selectedTransitionID = nil
        session.selectedClipIDs = timeline.linkedClipIDs(clip.id)
        for _ in 0..<5 { await pump(window) }
        // Close enough that a frame is a few points, as when someone drags a clip.
        panel.zoom(to: 120)
        panel.scroll(toStart: max(clip.start - MediaTime(seconds: 1), .zero))
        for _ in 0..<3 { await pump(window) }
        let layout = panel.layoutModel
        let rect = layout.clipRect(start: clip.start, end: clip.end, on: .video(0))
        let start = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.75)
        let input = panel.inputView
        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: input.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // The model operation alone, for the same moves, called as the panel calls it: the linked and grouped
        // clips are added once when the drag begins, then each move is `Timeline.move` on that set.
        let base = timeline
        let ids = base.selectionExpanded(session.selectedClipIDs)
        let modelStart = threadCPU()
        for step in 1...240 {
            var moved = base
            moved.move(ids, by: base.frameRate.time(ofFrame: step % 30), mode: .overwrite)
        }
        let model = (threadCPU() - modelStart) / 240
        input.mouseDown(with: event(.leftMouseDown, start))
        let frame = layout.x(for: base.frameRate.time(ofFrame: 1)) - layout.x(for: .zero)
        let (cpu, events) = await paced(window, events: eventCount) { step in
            BenchProbe.measure("mouse move (gesture, model and engine sync)") { input.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: start.x + 4 + CGFloat(step % 30) * frame, y: start.y))) }
        }
        let probes = BenchProbe.totals
        let outermost = BenchProbe.outermost
        // Release well away from where it started (snapping would pull a short move back to the original edges).
        input.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: start.x + 4 + frame * 45, y: start.y)))
        input.mouseUp(with: event(.leftMouseUp, CGPoint(x: start.x + 4 + frame * 45, y: start.y)))
        let moved = session.undoName == "Move"
        session.undo()
        add("drag_main_thread_per_event_ms", cpu / Double(events) * 1000, "ms (real timeline panel drag at 120 Hz, every panel up, model included)")
        add("drag_model_per_event_ms", model * 1000, "ms (Timeline.move alone)")
        add("drag_panels_per_event_ms", (cpu / Double(events) - model) * 1000, "ms (everything but the model operation)")
        add("drag_recorded_one_move", moved ? 1 : 0, "(1 = the drag left one Move undo step)")
        breakdown("drag", cpu: cpu, events: events, baseline: baseline, probes: probes, outermost: outermost,
                  model: model, add: add)
    }

    /// The per-panel lines: each probed section's main-thread time per event (sections nest: a panel's
    /// SwiftUI pass includes the AppKit views it hosts), then what no section covers, less the pacing loop's
    /// own cost (AppKit's and SwiftUI's display cycle outside any panel: window layout, Core Animation
    /// commits, run-loop observers).
    static func breakdown(_ label: String, cpu: Double, events: Int, baseline: Double, probes: [String: Double]? = nil,
                          outermost: Double? = nil, model: Double? = nil, add: (String, Double, String) -> Void) {
        let probes = probes ?? BenchProbe.totals
        let outermost = outermost ?? BenchProbe.outermost
        let n = Double(events)
        for (name, seconds) in probes.sorted(by: { $0.value > $1.value }) {
            add("  \(label) " + name.replacingOccurrences(of: " ", with: "_"), seconds / n * 1000, "ms per event")
        }
        if let model, let move = probes.first(where: { $0.key.hasPrefix("mouse move") })?.value {
            add("  \(label) gesture_and_engine_sync_(mouse_move_less_model)", (move / n - model) * 1000, "ms per event")
        }
        add("  \(label) unattributed_display_cycle_(less_pacing_baseline)", max(cpu / n - outermost / n - baseline, 0) * 1000, "ms per event")
    }

    /// One turn of the main run loop with layout and display, as after an input event.
    static func pump(_ window: NSWindow) async {
        // Two hops through the main queue: the session observer's coalesced update runs in the first.
        for _ in 0..<2 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
        BenchProbe.measurePass("window layout") { window.contentView?.layoutSubtreeIfNeeded() }
        BenchProbe.measurePass("window display") { window.displayIfNeeded() }
        BenchProbe.measurePass("Core Animation commit") { CATransaction.flush() }
        await Task.yield()
    }
}
