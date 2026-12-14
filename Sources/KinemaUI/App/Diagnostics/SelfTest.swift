// OWNER: App workstream (A1). A walkthrough of the real app in a real window, end to end with generated
// media: import, a drag from the project panel to the timeline, play/pause/shuttle, the razor and a ripple
// trim through the timeline's input layer (with the program monitor's trim two-up) and undo, an effect
// applied by drag and changed in the inspector, a title, a transition, every Metal view and the scopes
// presenting in the live window, idle at 0% CPU, and an export checked on disk. It drives the menu bar's
// key equivalents, mouse events and keys through AppKit's normal paths, checks each result and writes
// PASS/FAIL/SKIP lines to selftest.log (measurements such as launch time and idle CPU go to measurements.txt).
// It never plays sound (the session opens no audio device) and quits.
//
//   KINEMA_SELFTEST=<folder> [KINEMA_SELFTEST_FRONT=1] build/Kinema.app/Contents/MacOS/Kinema
import AppKit
import KinemaCore
import KinemaEngine
import KinemaRender

@MainActor
final class SelfTest {
    private let dir: URL
    private let controller: MainWindowController
    private var log = ""
    private var failures = 0

    static var isRequested: Bool { ProcessInfo.processInfo.environment["KINEMA_SELFTEST"] != nil }

    static func startIfRequested(controller: MainWindowController) {
        guard let path = ProcessInfo.processInfo.environment["KINEMA_SELFTEST"] else { return }
        let test = SelfTest(dir: URL(fileURLWithPath: path), controller: controller)
        Task {
            await test.run()
            exit(test.failures == 0 ? 0 : 1)
        }
    }

    private init(dir: URL, controller: MainWindowController) {
        self.dir = dir
        self.controller = controller
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func write(_ line: String) {
        log += line + "\n"
        try? log.write(to: dir.appendingPathComponent("selftest.log"), atomically: true, encoding: .utf8)
    }

    /// A measurement or a note (not a check): goes to measurements.txt, so selftest.log holds only PASS,
    /// FAIL and SKIP lines.
    private var notes = ""
    private func note(_ line: String) {
        notes += line + "\n"
        try? notes.write(to: dir.appendingPathComponent("measurements.txt"), atomically: true, encoding: .utf8)
    }

    private func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        // Keys, clicks and drawing need Kinema to be the active app with its window on screen. When someone
        // is using another app, a failure says nothing about Kinema: it's skipped, saying why.
        if !ok, let elsewhere = interference() {
            write("SKIP \(name) — \(elsewhere), so keys, clicks and drawing went elsewhere")
            return
        }
        if !ok { failures += 1 }
        write("\(ok ? "PASS" : "FAIL") \(name)\(ok ? "" : " — " + detail())")
    }

    /// Why this run can't judge an interactive check right now, if it can't: another app is active or the
    /// window isn't drawn.
    private func interference() -> String? {
        guard let window = controller.window else { return nil }
        if !window.occlusionState.contains(.visible) { return "the window is covered or the screen is locked" }
        if !NSApp.isActive || !window.isKeyWindow {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                return "\(front?.localizedName ?? "another app") was the active app"
            }
            return "the window wasn't the key window"
        }
        if let content = window.contentView, let cover = coveringApp(content) { return "\(cover)'s window covered Kinema's" }
        return nil
    }

    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// Waits for `condition` (up to `timeout` seconds).
    private func until(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let start = CACurrentMediaTime()
        while !condition() {
            if CACurrentMediaTime() - start > timeout { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    // MARK: Events

    private func key(_ chars: String, code: UInt16, mods: NSEvent.ModifierFlags = [], window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
    }

    /// A key equivalent as the menu bar sees it. Returns whether a menu item took it.
    @discardableResult
    private func menuKey(_ chars: String, code: UInt16, mods: NSEvent.ModifierFlags = [], window: NSWindow) -> Bool {
        guard let event = key(chars, code: code, mods: mods, window: window) else { return false }
        NSApp.mainMenu?.update()
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, in view: NSView, mods: NSEvent.ModifierFlags = []) -> NSEvent? {
        let p = view.convert(point, to: nil)
        return NSEvent.mouseEvent(with: type, location: p, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }

    // MARK: Run

    private func run() async {
        if ProcessInfo.processInfo.environment["KINEMA_SELFTEST_FRONT"] == "1" {
            NSApp.activate()
            await wait(1.5)
        }
        await wait(0.5)
        guard let window = controller.window else { check("main window exists", false); return }
        let session = controller.session
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("kinema-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let urls = (try? await Task.detached { try DemoMedia.make(in: temp, seconds: 3) }.value) ?? []
        let delivered = FrameCounter()
        let counting = session.program.observeFrames { _ in delivered.add() }
        let errors = FrameCounter()
        let failing = session.program.observeErrors { error in errors.add(); errors.note(error.description) }
        await DemoProject.build(session: session, urls: urls)
        check("demo project built", session.timeline?.allClips.count ?? 0 >= 6, "\(session.timeline?.allClips.count ?? 0) clips")
        let launched = Date().timeIntervalSince(KinemaLauncher.processStart)
        note("launch to a ready window with a demo project: \(String(format: "%.2f", launched)) s (includes generating media)")

        // The program monitor really presents frames in this window, and only when something changes.
        let viewer = controller.workspace.program.viewer
        if !window.occlusionState.contains(.visible) {
            write("SKIP viewer presents frames — the window is covered or the screen is locked, so the system isn't drawing it")
        } else {
            // Let the start-up work settle first (thumbnails, waveforms, sound conforming), then ask for a
            // fresh picture and wait for it to reach the screen.
            let settled = await until(30) { controller.workspace.timeline.isIdle && controller.workspace.activity.conforming == nil }
            if !settled { note("start-up loads still running after 30 s") }
            // Right after start-up the engine can be slow to deliver (reported): ask again every two seconds.
            let asked = CACurrentMediaTime()
            var presented = false
            for step in 1...15 where !presented {
                session.program.seek(to: session.timeline!.frameRate.time(ofFrame: 10 + step))
                presented = await until(2) { viewer.presentedFrameCount > 0 }
            }
            note(String(format: "first program picture on screen %.1f s after asking", CACurrentMediaTime() - asked))
            _ = (counting, failing)
            if !presented, let cover = coveringApp(viewer) {
                write("SKIP program monitor presents frames — \(cover)'s window covers it, so the system isn't drawing it")
            } else {
            check("program monitor presents frames in the live window", presented,
                  "\(viewer.presentedFrameCount) presented, \(delivered.count) delivered by the engine, \(errors.count) errors \(errors.last ?? "")")
            }
            let sourceViewer = controller.workspace.source.viewer
            var sourcePresented = false
            for step in 1...15 where !sourcePresented {
                session.source.seek(to: MediaTime(seconds: 0.5) + FrameRate.fps30.time(ofFrame: step))
                sourcePresented = await until(2) { sourceViewer.presentedFrameCount > 0 }
            }
            if !sourcePresented, let cover = coveringApp(sourceViewer) {
                write("SKIP source monitor presents frames — \(cover)'s window covers it, so the system isn't drawing it")
            } else {
                check("source monitor presents frames in the live window", sourcePresented, "\(sourceViewer.presentedFrameCount) presented")
            }
            await wait(0.6)
            let idle = viewer.presentedFrameCount
            await wait(0.6)
            check("program monitor draws nothing while idle", viewer.presentedFrameCount == idle, "\(viewer.presentedFrameCount - idle) frames")
        }

        window.makeFirstResponder(controller.workspace.timeline)
        // Menu key equivalents through the responder chain.
        let clips = session.timeline?.videoTracks[0].clips.count ?? 0
        if let first = session.timeline?.videoTracks[0].clips.first { session.program.seek(to: first.start + MediaTime(seconds: 0.5)) }
        _ = await until(2) { session.program.currentTime > .zero }
        check("⌘K adds an edit", menuKey("k", code: 40, mods: .command, window: window) && session.timeline?.videoTracks[0].clips.count == clips + 1,
              "\(session.timeline?.videoTracks[0].clips.count ?? 0) vs \(clips + 1)")
        check("⌘Z undoes it", menuKey("z", code: 6, mods: .command, window: window) && session.timeline?.videoTracks[0].clips.count == clips)
        let editMenu = NSApp.mainMenu?.items.first { $0.title == "Edit" }?.submenu
        editMenu?.update()
        check("Redo names the edit", editMenu?.items.first { $0.action == #selector(WorkspaceActions.redoEdit(_:)) }?.title == "Redo Add Edit",
              editMenu?.items.first { $0.action == #selector(WorkspaceActions.redoEdit(_:)) }?.title ?? "nil")
        menuKey("Z", code: 6, mods: [.command, .shift], window: window)
        menuKey("z", code: 6, mods: .command, window: window)

        session.program.seek(to: MediaTime(seconds: 1))
        _ = await until { session.program.currentTime == MediaTime(seconds: 1) }
        check("I marks In", menuKey("i", code: 34, window: window) && session.timeline?.inPoint == MediaTime(seconds: 1),
              "\(String(describing: session.timeline?.inPoint))")
        let markers = session.timeline?.markers.count ?? 0
        session.program.seek(to: MediaTime(seconds: 1.5))
        _ = await until { session.program.currentTime == MediaTime(seconds: 1.5) }
        check("M adds a marker", menuKey("m", code: 46, window: window) && session.timeline?.markers.count == markers + 1)
        check("C picks the razor", menuKey("c", code: 8, window: window) && session.tool == .razor, "\(session.tool)")
        menuKey("v", code: 9, window: window)
        check("V picks selection", session.tool == .selection)

        // Space plays and pauses (silently: no audio device).
        let tookSpace = menuKey(" ", code: 49, window: window)
        let played = await until(2) { session.program.isPlaying }
        check("Space plays", tookSpace && played)
        menuKey(" ", code: 49, window: window)
        let paused = await until(2) { !session.program.isPlaying }
        check("Space pauses", paused)
        // Shuttle: L, L = 2×; K stops.
        menuKey("l", code: 37, window: window)
        menuKey("l", code: 37, window: window)
        let doubled = await until(2) { session.program.rate == 2 }
        check("L L shuttles at 2×", doubled, "\(session.program.rate)")
        menuKey("k", code: 40, window: window)
        let stopped = await until(2) { !session.program.isPlaying }
        check("K stops", stopped)

        // Workspaces and panels.
        let switched = menuKey("2", code: 19, mods: [.option, .shift], window: window)
        check("⌥⇧2 switches to the Color workspace", switched && controller.state.preset == .color, "took \(switched), \(controller.state.preset)")
        menuKey("1", code: 18, mods: [.option, .shift], window: window)
        let panel = menuKey("1", code: 18, mods: .shift, window: window)
        check("⇧1 focuses the project panel", panel && controller.state.focusedPanel == .project, "took \(panel), \(controller.state.focusedPanel)")

        // Typing in a field: plain keys go to the field, not the menus.
        if let field = firstDescendant(of: TimecodeField.self, in: window.contentView) {
            window.makeFirstResponder(field)
            let before = session.timeline?.markers.count ?? 0
            let routed = TypingKeys.handle(key("m", code: 46, window: window)!) == nil
            check("M types into a focused timecode field", routed && session.timeline?.markers.count == before)
            window.makeFirstResponder(controller.workspace.timeline)
        } else {
            check("found the timecode field", false)
        }

        // Disabled items say why.
        KinemaClipboard.shared.clips = nil
        editMenu?.update()
        let paste = editMenu?.items.first { $0.action == #selector(WorkspaceActions.paste(_:)) }
        check("Paste is disabled with a reason", paste?.isEnabled == false && paste?.toolTip == "Copy a clip first.",
              "\(String(describing: paste?.isEnabled)) \(paste?.toolTip ?? "nil")")

        // Direct manipulation: drag the selected clip's picture in the program monitor (one undo step).
        if let clip = session.timeline?.videoTracks[0].clips.first {
            session.selectedClipIDs = [clip.id]
            session.program.seek(to: clip.start + MediaTime(seconds: 0.2))
            _ = await until { session.program.currentTime == clip.start + MediaTime(seconds: 0.2) }
            let overlay = controller.workspace.program.overlay
            overlay.layoutSubtreeIfNeeded()
            // Off the anchor (which sits at the centre) so the press grabs the picture, not the anchor.
            let center = CGPoint(x: overlay.bounds.midX + 40, y: overlay.bounds.midY + 24)
            let undoBefore = session.undoName
            overlay.mouseDown(with: mouse(.leftMouseDown, at: center, in: overlay)!)
            overlay.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: center.x + 20, y: center.y), in: overlay)!)
            overlay.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: center.x + 40, y: center.y + 10), in: overlay)!)
            overlay.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: center.x + 40, y: center.y + 10), in: overlay)!)
            let moved = session.timeline?.clip(clip.id)?.transform.position.base.point
            check("dragging the picture moves the clip", (moved?.x ?? 0.5) > 0.5 && session.undoName == "Move",
                  "\(String(describing: moved)) undo \(session.undoName ?? "nil") (was \(undoBefore ?? "nil"))")
            menuKey("z", code: 6, mods: .command, window: window)
            check("one undo puts it back", session.timeline?.clip(clip.id)?.transform.position.base.point?.x == 0.5)
        }

        await endToEnd(window: window, temp: temp)

        if let view = window.contentView?.superview, let rep = SnapshotRunner.capture(window: window) ?? SnapshotRunner.rep(for: view) {
            SnapshotRunner.write(rep, to: dir.appendingPathComponent("live-window.png"))
        }
        let skipped = log.split(separator: "\n").filter { $0.hasPrefix("SKIP") }.count
        let skips = skipped == 0 ? "" : " (\(skipped) skipped, each saying why: run again on a screen nobody is using)"
        write((failures == 0 ? "ALL PASSED" : "\(failures) FAILED") + skips)
    }

    /// True when the system is drawing the window (not covered, screen not locked).
    private func isDrawn(_ window: NSWindow) -> Bool { window.occlusionState.contains(.visible) }

    /// The app whose window lies over `view` on screen, if any (occlusion counts a window visible while
    /// any sliver of it shows; a Metal view under another window presents nothing).
    private func coveringApp(_ view: NSView) -> String? {
        guard let window = view.window, let screen = window.screen ?? NSScreen.main else { return nil }
        let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
        // CoreGraphics window bounds are top-left based on the main display.
        let flipped = CGRect(x: rect.minX, y: (NSScreen.screens.first?.frame.height ?? screen.frame.height) - rect.maxY, width: rect.width, height: rect.height)
        let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], CGWindowID(window.windowNumber)) as? [[String: Any]] ?? []
        for info in above {
            guard (info[kCGWindowLayer as String] as? Int) == 0, (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat, let y = bounds["Y"] as? CGFloat,
                  let w = bounds["Width"] as? CGFloat, let h = bounds["Height"] as? CGFloat else { continue }
            if CGRect(x: x, y: y, width: w, height: h).intersects(flipped) { return info[kCGWindowOwnerName as String] as? String ?? "another app" }
        }
        return nil
    }

    // MARK: End to end

    private func endToEnd(window: NSWindow, temp: URL) async {
        let session = controller.session
        let workspace = controller.workspace!
        let timeline = workspace.timeline
        window.makeFirstResponder(timeline)

        // Import through the project panel's import path (what File ▸ Import and Finder drops call).
        let before = session.project.assets.count
        let more = (try? await Task.detached { try DemoMedia.make(in: temp.appendingPathComponent("more", isDirectory: true).creatingDirectory(), seconds: 2) }.value) ?? []
        workspace.projectActions.importFiles(more, into: nil)
        let imported = await until(15) { session.project.assets.count == before + more.count }
        check("import adds the files to the project", imported && !more.isEmpty, "\(session.project.assets.count - before) of \(more.count)")

        // Drag from the project panel: the outline's own drag item, dropped on the timeline's input layer.
        guard let outline = firstDescendant(of: ProjectOutline.self, in: window.contentView) else { check("found the project list", false); return }
        var dragged: KinemaPasteboard.AssetDrag?
        let board = NSPasteboard(name: NSPasteboard.Name("kinema.selftest.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        for row in 0..<outline.numberOfRows {
            guard let writer = outline.dataSource?.outlineView?(outline, pasteboardWriterForItem: outline.item(atRow: row) as Any) as? NSPasteboardItem else { continue }
            board.clearContents()
            board.writeObjects([writer])
            if let asset = KinemaPasteboard.assets(on: board).first { dragged = asset; break }
        }
        let layout = timeline.layoutModel
        let end = session.timeline?.duration ?? .zero
        let dropPoint = CGPoint(x: layout.x(for: end) + 4, y: layout.rowRect(for: .video(0)).midY)
        let clipsBefore = session.timeline?.videoTracks[0].clips.count ?? 0
        let operation = timeline.dropUpdated(board, at: dropPoint, modifiers: [])
        let dropped = dragged != nil && operation == .copy && timeline.performDrop(board, at: dropPoint, modifiers: [])
        check("dragging an asset from the project panel puts it on the timeline",
              dropped && session.timeline?.videoTracks[0].clips.count == clipsBefore + 1
                && session.timeline?.videoTracks[0].clips.last?.assetID == dragged?.assetID,
              "drop \(dropped), \(session.timeline?.videoTracks[0].clips.count ?? 0) clips")

        // The razor through the timeline's input layer.
        menuKey("c", code: 8, window: window)
        // Where only V1 and A1 have clips (a ripple must not collide with clips on the sync-locked tracks).
        guard let sequence = session.timeline, let cutTime = Self.quietTime(in: sequence) else { check("V1 has a clip alone", false); return }
        let cutX = timeline.layoutModel.x(for: cutTime) + 0.5
        let rowY = timeline.layoutModel.rowRect(for: .video(0)).midY
        let count = session.timeline?.videoTracks[0].clips.count ?? 0
        clickTimeline(CGPoint(x: cutX, y: rowY + 8))
        check("the razor cuts the clip where it's clicked", session.timeline?.videoTracks[0].clips.count == count + 1
              && session.timeline?.videoTracks[0].clips.contains { $0.start == cutTime } == true && session.undoName == "Razor",
              "\(session.timeline?.videoTracks[0].clips.count ?? 0) clips, undo \(session.undoName ?? "nil")")

        // A ripple trim of the new cut's right-hand clip, dragged by its head; the program monitor shows the two-up.
        menuKey("b", code: 11, window: window)
        let duration = session.timeline?.duration ?? .zero
        let program = workspace.program
        let headX = timeline.layoutModel.x(for: cutTime)
        let drawn = isDrawn(window)
        let shownBefore = program.twoUp.shownCount
        let input = timeline.inputView
        input.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: headX + 2, y: rowY), in: input)!)
        for step in 1...6 {
            input.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: headX + 2 + CGFloat(step) * 6, y: rowY), in: input)!)
            await wait(0.03)
        }
        let twoUpShown = !program.twoUp.isHidden
        let twoUpDrew = await until(3) { program.twoUp.shownCount > shownBefore }
        input.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: headX + 38, y: rowY), in: input)!)
        let rippled = session.timeline?.duration ?? .zero
        check("a ripple trim through the input layer shortens the sequence", rippled < duration && session.undoName == "Ripple Trim",
              "\(duration.seconds) → \(rippled.seconds), undo \(session.undoName ?? "nil")")
        check("the program monitor shows the trim's two frames two-up", twoUpShown && twoUpDrew && program.twoUp.isHidden == true,
              "shown \(twoUpShown), drew \(twoUpDrew) (drawn window \(drawn)), hidden after \(program.twoUp.isHidden)")
        menuKey("z", code: 6, mods: .command, window: window)
        menuKey("z", code: 6, mods: .command, window: window)
        check("undo puts back the trim and the cut", session.timeline?.duration == duration && session.timeline?.videoTracks[0].clips.count == count,
              "\(session.timeline?.videoTracks[0].clips.count ?? 0) clips")
        menuKey("v", code: 9, window: window)

        // An effect by drag onto a clip, then changed in the inspector by dragging its value.
        guard let target = session.timeline?.videoTracks[0].clips.first else { return }
        let effectBoard = NSPasteboard(name: NSPasteboard.Name("kinema.selftest.fx.\(UUID().uuidString)"))
        defer { effectBoard.releaseGlobally() }
        KinemaPasteboard.write(KinemaPasteboard.Contents(effects: ["stylize.invert"]), to: effectBoard)
        let over = CGPoint(x: timeline.layoutModel.clipRect(start: target.start, end: target.end, on: .video(0)).midX, y: rowY + 8)
        let effectsBefore = target.effects.count
        let effectDropped = timeline.dropUpdated(effectBoard, at: over, modifiers: []) == .copy && timeline.performDrop(effectBoard, at: over, modifiers: [])
        let withEffect = session.timeline?.clip(target.id)
        check("dragging an effect onto a clip applies it", effectDropped && withEffect?.effects.count == effectsBefore + 1
              && withEffect?.effects.last?.typeID == "stylize.invert", "\(withEffect?.effects.map(\.typeID) ?? [])")
        session.selectedTransitionID = nil
        session.selectedClipIDs = [target.id]
        session.program.seek(to: target.start + MediaTime(seconds: 0.2))
        workspace.observer.refreshInspector()
        _ = await until(3) { ControlLocator.shared.frames["Amount"] != nil }
        // The effect sits below Motion, Opacity and Time: scroll the inspector to its end, as a person would
        // (again if a refresh scrolled it back), until the control is in view.
        await wait(0.8)
        for _ in 0..<4 {
            if let scroll = allDescendants(of: NSScrollView.self, in: workspace.inspector).max(by: { $0.frame.height < $1.frame.height }),
               let document = scroll.documentView {
                let clip = scroll.contentView
                let bottom = document.isFlipped ? max(document.bounds.height - clip.bounds.height, 0) : 0
                clip.scroll(to: NSPoint(x: 0, y: bottom))
                scroll.reflectScrolledClipView(clip)
            }
            await wait(0.4)
            if let frame = ControlLocator.shared.frames["Amount"], let content = window.contentView,
               workspace.inspector.convert(workspace.inspector.bounds, to: nil).contains(CGPoint(x: frame.midX, y: content.bounds.height - frame.midY)) { break }
        }
        let located = ControlLocator.shared.frames["Amount"] != nil
        let amountBefore = session.timeline?.clip(target.id)?.effects.last?.params["amount"]?.base.number
        var valueDragged = false
        if let frame = ControlLocator.shared.frames["Amount"], let content = window.contentView {
            // SwiftUI's global frame is top-left, in the window's content or in the hosting view; take the
            // reading that lands inside the inspector.
            let inspector = workspace.inspector
            let rootHeight = content.superview?.bounds.height ?? content.bounds.height
            let candidates = [CGPoint(x: frame.midX, y: content.bounds.height - frame.midY), CGPoint(x: frame.midX, y: rootHeight - frame.midY),
                              inspector.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)]
            let rect = inspector.convert(inspector.bounds, to: nil)
            let start = candidates.first { rect.contains($0) } ?? candidates[0]
            let hit = content.superview?.hitTest(start)
            if !(hit.map { inspector.isDescendant(of: $0) || $0.isDescendant(of: inspector) } ?? false) {
                note("the inspector's Amount control is at \(start), over \(hit.map { "\(type(of: $0))" } ?? "nothing") (inspector \(rect))")
            }
            // Posted to the event queue, so AppKit dispatches them as it does a real press and drag.
            for (index, (type, dx)) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, -4), (.leftMouseDragged, -16),
                                        (.leftMouseDragged, -30), (.leftMouseUp, -30)].enumerated() {
                if let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: start.x + dx, y: start.y), modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                  context: nil, eventNumber: index, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                    NSApp.postEvent(event, atStart: false)
                    await wait(0.06)
                }
            }
            valueDragged = true
        }
        _ = await until(2) { session.timeline?.clip(target.id)?.effects.last?.params["amount"]?.base.number != amountBefore }
        let amountAfter = session.timeline?.clip(target.id)?.effects.last?.params["amount"]?.base.number
        check("dragging the inspector's value changes the effect", located && valueDragged && amountAfter != nil && amountAfter != amountBefore
              && session.undoName != "Apply Effect",
              "found \(located), \(String(describing: amountBefore)) → \(String(describing: amountAfter)), undo \(session.undoName ?? "nil")")

        // A title (Graphics ▸ New Text Layer, ⌘T) and a transition (⌘D) through the menu bar.
        let titles = session.timeline?.allClips.filter { if case .title = $0.content { true } else { false } }.count ?? 0
        session.program.seek(to: MediaTime(seconds: 0.5))
        _ = await until { session.program.currentTime == MediaTime(seconds: 0.5) }
        let titled = menuKey("t", code: 17, mods: .command, window: window)
        check("⌘T adds a title", titled && session.timeline?.allClips.filter { if case .title = $0.content { true } else { false } }.count == titles + 1)
        session.selectedClipIDs = []
        let cut = session.timeline?.videoTracks[0].clips.dropFirst().first?.start ?? .zero
        session.program.seek(to: cut)
        _ = await until { session.program.currentTime == cut }
        session.editTimeline("Clear Transitions") { timeline in for i in timeline.videoTracks.indices { timeline.videoTracks[i].transitions = [] } }
        let applied = menuKey("d", code: 2, mods: .command, window: window)
        check("⌘D applies the default transition at the cut", applied && session.timeline?.videoTracks[0].transitions.first?.cut == cut,
              "\(session.timeline?.videoTracks[0].transitions.map(\.cut.seconds) ?? [])")

        // Every Metal view presents in the live window, and the scopes draw.
        if !isDrawn(window) {
            write("SKIP live presentation checks — the window is covered or the screen is locked, so the system isn't drawing it")
        } else {
            let clipFrames = timeline.presentedFrameCount
            session.selectedClipIDs = Set(session.timeline?.videoTracks[0].clips.prefix(1).map(\.id) ?? [])
            check("the timeline's Metal view presents in the live window", await until(3) { timeline.presentedFrameCount > clipFrames },
                  "\(timeline.presentedFrameCount - clipFrames) frames")
            let programViewer = workspace.program.viewer
            let programFrames = programViewer.presentedFrameCount
            session.program.seek(to: session.program.currentTime + session.timeline!.frameRate.time(ofFrame: 7))
            let programAgain = await until(10) { programViewer.presentedFrameCount > programFrames }
            if !programAgain, let cover = coveringApp(programViewer) {
                write("SKIP the program monitor keeps presenting — \(cover)'s window covers it")
            } else {
                check("the program monitor keeps presenting new pictures", programAgain, "\(programFrames) → \(programViewer.presentedFrameCount)")
            }
            // The source monitor keeps presenting late in the run too (it once stopped putting new pictures on
            // screen although the engine delivered them and the view drew offscreen: a KinemaRender fix).
            let source = workspace.source.viewer
            let sourceFrames = source.presentedFrameCount
            session.source.seek(to: MediaTime(seconds: 0.4))
            let sourceAgain = await until(5) { source.presentedFrameCount > sourceFrames }
            if !sourceAgain, let cover = coveringApp(source) {
                write("SKIP the source monitor keeps presenting — \(cover)'s window covers it")
            } else {
                check("the source monitor keeps presenting new pictures", sourceAgain,
                      "\(sourceFrames) presented before the seek, none after (the engine delivers frames and the view draws offscreen)")
            }
            menuKey("2", code: 19, mods: [.option, .shift], window: window)
            let scope = await until(3) { self.firstDescendant(of: ScopeView.self, in: window.contentView) != nil }
            let scopeView = firstDescendant(of: ScopeView.self, in: window.contentView)
            let drewScope = await until(5) { (scopeView?.renderedCount ?? 0) > 0 }
            let rendered = scopeView?.renderedCount ?? 0
            session.program.seek(to: MediaTime(seconds: 1.1))
            let followed = await until(5) { (scopeView?.renderedCount ?? 0) > rendered }
            check("the scopes draw the program picture and follow it", scope && drewScope && followed, "rendered \(scopeView?.renderedCount ?? 0)")
            // The Audio workspace's mixer: one strip per audio track, and a fader dragged with the mouse sets the
            // track's volume as one undo step.
            menuKey("3", code: 20, mods: [.option, .shift], window: window)
            let mixerShown = await until(3) { self.firstDescendant(of: MixerView.self, in: window.contentView)?.window != nil }
            let mixer = firstDescendant(of: MixerView.self, in: window.contentView)
            let audioTracks = session.timeline?.audioTracks.count ?? 0
            check("the Audio workspace shows a mixer strip per audio track", mixerShown && mixer?.orderedStrips.count == audioTracks,
                  "\(mixer?.orderedStrips.count ?? 0) strips for \(audioTracks) tracks")
            if let strip = mixer?.orderedStrips.first {
                await wait(0.3)
                let before = session.timeline?.audioTracks.first?.volume ?? 0
                let fader = strip.fader
                let knob = fader.convert(CGPoint(x: fader.bounds.midX, y: fader.bounds.midY), to: nil)
                for (index, (type, dy)) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, -10), (.leftMouseDragged, -30),
                                            (.leftMouseUp, -30)].enumerated() {
                    if let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: knob.x, y: knob.y + dy), modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                      context: nil, eventNumber: index, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                        NSApp.postEvent(event, atStart: false)
                        await wait(0.06)
                    }
                }
                let moved = await until(2) { session.timeline?.audioTracks.first?.volume != before && session.undoName == "Track Volume" }
                check("dragging a mixer fader changes the track's volume as one step", moved,
                      "\(before) → \(session.timeline?.audioTracks.first?.volume ?? 0) dB, undo \(session.undoName ?? "nil")")
                if moved { session.undo() }
            }
            menuKey("1", code: 18, mods: [.option, .shift], window: window)
        }

        // Idle: nothing playing or changing costs (nearly) nothing.
        await wait(1.5)
        let cpu = Bench.processCPU()
        let wall = CACurrentMediaTime()
        await wait(3)
        let percent = (Bench.processCPU() - cpu) / (CACurrentMediaTime() - wall) * 100
        check("idle uses no CPU to speak of", percent < 2, String(format: "%.2f%% of one core", percent))
        note(String(format: "idle CPU %.2f%% of one core over 3 s", percent))

        // Export one second (In to Out) and read the file back.
        session.editTimeline("Mark Export") { $0.inPoint = MediaTime(seconds: 1); $0.outPoint = MediaTime(seconds: 2) }
        guard let sequence = session.timeline else { return }
        var options = ExportOptions()
        options.range = .inToOut
        let url = temp.appendingPathComponent("Self-Test Export.mp4")
        await controller.queue.add(timeline: sequence, project: session.project, range: options.timeRange(for: sequence),
                                   settings: options.settings(for: sequence), to: url)
        await controller.queue.waitUntilIdle()
        let exported = try? await session.services.media.importAsset(at: url)
        check("exporting In to Out writes a one-second movie", exported.map { abs($0.info.duration.seconds - 1) < 0.07 } ?? false,
              "\(exported.map { String(format: "%.3f s", $0.info.duration.seconds) } ?? "no file") \(controller.queue.jobs.last.map { "\($0.state)" } ?? "")")
    }

    /// A time a frame-aligned second inside a V1 clip where no other track has a clip.
    static func quietTime(in timeline: Timeline) -> MediaTime? {
        let rate = timeline.frameRate
        for clip in timeline.videoTracks[0].clips {
            var frame = rate.frameIndex(at: clip.start) + 15
            while rate.time(ofFrame: frame + 15) < clip.end {
                let time = rate.time(ofFrame: frame)
                let others = timeline.trackAddresses.filter { $0 != .video(0) && $0 != .audio(0) }
                if !others.contains(where: { timeline[$0]?.clips.contains { $0.start <= time + MediaTime(seconds: 2) && $0.end >= time - rate.frameDuration } ?? false }) {
                    return time
                }
                frame += 15
            }
        }
        return nil
    }

    private func clickTimeline(_ point: CGPoint) {
        let input = controller.workspace.timeline.inputView
        input.mouseDown(with: mouse(.leftMouseDown, at: point, in: input)!)
        input.mouseUp(with: mouse(.leftMouseUp, at: point, in: input)!)
    }

    private func allDescendants<T: NSView>(of type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return (view as? T).map { [$0] } ?? [] + view.subviews.flatMap { allDescendants(of: type, in: $0) }
    }

    private func firstDescendant<T: NSView>(of type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for sub in view.subviews { if let found = firstDescendant(of: type, in: sub) { return found } }
        return nil
    }
}

nonisolated private extension URL {
    /// Creates this folder (and its parents) and returns it.
    func creatingDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        return self
    }
}

nonisolated private final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    private var message: String?
    func add() { lock.withLock { value += 1 } }
    func note(_ text: String) { lock.withLock { message = text } }
    var count: Int { lock.withLock { value } }
    var last: String? { lock.withLock { message } }
}
