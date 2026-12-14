// OWNER: App workstream (W7). Menu validation (with the reason a command can't run), the responder-chain
// forwarding to the timeline panel, the menu bar's shortcuts, shuttle speeds, the pasteboard types W8
// reads, the session observer's narrow facts, and that every SF Symbol the app names exists.
import AppKit
import Foundation
import Observation
import Testing
import KinemaCore
import KinemaEngine
@testable import KinemaUI

/// A stand-in timeline panel that implements one timeline command.
@MainActor final class FakeTimelinePanel: NSView {
    var addEdits = 0
    @objc func addEdit(_ sender: Any?) { addEdits += 1 }
}

@MainActor @Suite(.serialized) struct MenuValidationTests {
    @Test func sourceMonitorCollapsesAndReopensWithFiniteLabelBounds() throws {
        let session = EditorSession(services: try EngineServices(), usesAudioDevice: false)
        let monitor = MonitorView(session: session, target: .source, state: WorkspaceState(),
                                  observer: SessionObserver(session: session))
        let hints = monitor.subviews.compactMap { $0 as? NSTextField }.filter { $0.cell?.wraps == true }
        try #require(!hints.isEmpty)
        for width: CGFloat in [420, 0, 420] {
            monitor.frame = NSRect(x: 0, y: 0, width: width, height: 320)
            monitor.layoutSubtreeIfNeeded()
            for label in hints {
                #expect(label.frame.minX.isFinite && label.frame.minY.isFinite)
                #expect(width == 0 ? label.frame == .zero : label.frame.width > 0)
            }
        }
    }

    @Test func reasonsFollowTheSessionState() async throws {
        let empty = EditorSession(services: try EngineServices(), usesAudioDevice: false)
        let actions = WorkspaceActions(session: empty, state: WorkspaceState(), settings: AppSettings(defaults: UserDefaults(suiteName: "kinema.tests.\(UUID())")!))
        #expect(actions.problem(for: #selector(WorkspaceActions.undoEdit(_:))) == "There's nothing to undo.")
        #expect(actions.problem(for: #selector(WorkspaceActions.addEdit(_:))) == "Open a sequence first.")
        #expect(actions.problem(for: #selector(WorkspaceActions.exportMedia(_:))) == "Open a sequence first.")
        #expect(actions.problem(for: #selector(WorkspaceActions.insertFromSource(_:))) == "Open a clip in the source monitor first.")
        #expect(actions.problem(for: #selector(WorkspaceActions.revertProject(_:))) == "The project hasn't been saved yet.")
        #expect(actions.problem(for: #selector(WorkspaceActions.newSequence(_:))) == nil)
        #expect(actions.problem(for: #selector(WorkspaceActions.importMedia(_:))) == nil)

        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        KinemaClipboard.shared.clips = nil
        let live = WorkspaceActions(session: fx.session, state: WorkspaceState(), settings: actions.settings)
        #expect(live.problem(for: #selector(WorkspaceActions.addEdit(_:))) == nil)
        #expect(live.problem(for: #selector(WorkspaceActions.copy(_:))) == "Select a clip in the timeline first.")
        #expect(live.problem(for: #selector(WorkspaceActions.paste(_:))) == "Copy a clip first.")
        #expect(live.problem(for: #selector(WorkspaceActions.lift(_:))) == "Mark an In and an Out point, or select clips, first.")
        #expect(live.problem(for: #selector(WorkspaceActions.zoomIn(_:))) == "Click in the timeline first.")
        #expect(live.problem(for: #selector(WorkspaceActions.goToNextMarker(_:))) == "There's no marker after the playhead.")
        fx.session.selectedClipIDs = [fx.timeline.videoTracks[0].clips[0].id]
        #expect(live.problem(for: #selector(WorkspaceActions.copy(_:))) == nil)
        #expect(live.problem(for: #selector(WorkspaceActions.audioGain(_:))) == "Select an audio clip first.")
        live.copy(nil)
        #expect(live.problem(for: #selector(WorkspaceActions.paste(_:))) == nil)
        // With the project panel focused, labels and duplicates act on its selection.
        live.state.focusedPanel = .project
        #expect(live.problem(for: #selector(WorkspaceActions.duplicate(_:))) == "Select an item in the project panel first.")
        // A dialog open blocks commands.
        live.state.dialog = .export
        #expect(live.problem(for: #selector(WorkspaceActions.addEdit(_:))) == "Close the open dialog first.")
        live.state.dialog = nil
        // Validation sets the tooltip and the live titles.
        let undo = NSMenuItem(title: "Undo", action: #selector(WorkspaceActions.undoEdit(_:)), keyEquivalent: "z")
        #expect(live.validateMenuItem(undo) && undo.title == "Undo \(fx.session.undoName ?? "")")
        fx.session.selectedClipIDs = []
        let paste = NSMenuItem(title: "Paste", action: #selector(WorkspaceActions.lift(_:)), keyEquivalent: "")
        #expect(!live.validateMenuItem(paste) && paste.toolTip == "Mark an In and an Out point, or select clips, first.")
        let snap = NSMenuItem(title: "Snap", action: #selector(WorkspaceActions.toggleSnapping(_:)), keyEquivalent: "")
        _ = live.validateMenuItem(snap)
        #expect(snap.state == .on)
    }

    @Test func timelineCommandsGoToThePanelWhenItHasThem() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let actions = WorkspaceActions(session: fx.session, state: WorkspaceState())
        let panel = FakeTimelinePanel()
        actions.timelinePanel = { panel }
        fx.session.program.seek(to: Fixture.f(15))
        actions.addEdit(nil)
        #expect(panel.addEdits == 1 && fx.timeline.videoTracks[0].clips.count == 3, "the panel did it, not the fallback")
        #expect(WorkspaceActions.implements(panel, #selector(TimelineCommands.addEdit(_:))))
        #expect(!WorkspaceActions.implements(panel, #selector(TimelineCommands.selectAll(_:))), "NSView's own selectAll: doesn't count")
        // A command the panel doesn't implement runs through the session.
        actions.addEditToAllTracks(nil)
        #expect(fx.timeline.videoTracks[0].clips.count == 4)
        actions.timelinePanel = { nil }
        actions.addEdit(nil)
        #expect(fx.timeline.videoTracks[0].clips.count == 4, "on a cut nothing more is cut")
    }

    @Test func playbackAndViewActions() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let state = WorkspaceState()
        let settings = AppSettings(defaults: UserDefaults(suiteName: "kinema.tests.\(UUID())")!)
        let actions = WorkspaceActions(session: fx.session, state: state, settings: settings)
        actions.stepForwardFive(nil)
        #expect(fx.session.program.currentTime == Fixture.f(5))
        actions.goToEnd(nil)
        #expect(fx.session.program.currentTime == Fixture.f(90))
        actions.goToStart(nil)
        #expect(fx.session.program.currentTime == .zero)
        // The source engine takes the keys when the source monitor has focus.
        fx.session.openInSource(fx.assets[0].id)
        state.focusedPanel = .source
        actions.stepForward(nil)
        #expect(fx.session.source.currentTime == Fixture.f(1) && fx.session.program.currentTime == .zero)
        state.focusedPanel = .project
        state.activeMonitor = .program
        #expect(state.transportTarget() == .program)
        let item = NSMenuItem()
        item.tag = 1
        actions.setPlaybackResolution(item)
        #expect(fx.session.program.quality == .half && settings.playbackQuality == .half)
        item.tag = 3
        actions.setMonitorZoom(item)
        #expect(state.programZoom == .p75)
        item.tag = 2
        actions.setWorkspace(item)
        #expect(state.preset == .audio)
        let tool = NSMenuItem()
        tool.representedObject = EditTool.razor.rawValue
        actions.selectTool(tool)
        #expect(fx.session.tool == .razor)
    }

    @Test func menuBarShortcutsAreUniqueAndReadable() {
        let menu = MainMenu.build()
        var seen: [String: String] = [:]
        func visit(_ menu: NSMenu) {
            for item in menu.items {
                if let sub = item.submenu { visit(sub); continue }
                guard !item.keyEquivalent.isEmpty else { continue }
                let key = MainMenu.shortcutText(item)
                #expect(seen[key] == nil, "\(key) is both \(seen[key] ?? "") and \(item.title)")
                seen[key] = item.title
                #expect(item.target == nil || item.action == #selector(NSDocumentController.clearRecentDocuments(_:)), "\(item.title) travels the responder chain")
            }
        }
        visit(menu)
        #expect(seen["⌘K"] == "Add Edit" && seen["I"] == "Mark In" && seen["⇧D"] == "Apply Default Transitions to Selection")
        #expect(seen["Space"] == "Play/Pause" && seen["⌥⌫"] == "Ripple Delete" && seen["⌘M"] == "Media…" && seen["⇧⌘/"] == "Duplicate")
        let entries = MainMenu.shortcuts(in: menu)
        #expect(entries.contains { $0.0 == "Sequence ▸ Tools" && $0.1 == "Razor" && $0.2 == "C" })
        #expect(menu.items.map(\.title) == ["Kinema", "File", "Edit", "Clip", "Sequence", "Markers", "Graphics", "View", "Window", "Help"])
        // Every timeline command has a menu item.
        var actions: Set<String> = []
        func collect(_ menu: NSMenu) { for item in menu.items { if let s = item.submenu { collect(s) } else if let a = item.action { actions.insert(NSStringFromSelector(a)) } } }
        collect(menu)
        for selector in TimelineCommandSelectors.all { #expect(actions.contains(NSStringFromSelector(selector)), "\(selector)") }
    }

    @Test func shuttleSpeeds() {
        #expect(Shuttle.nextRate(after: 0, forward: true) == 1)
        #expect(Shuttle.nextRate(after: 1, forward: true) == 2)
        #expect(Shuttle.nextRate(after: 4, forward: true) == 8)
        #expect(Shuttle.nextRate(after: 8, forward: true) == 8)
        #expect(Shuttle.nextRate(after: 2, forward: false) == -1, "J while going forward starts backward")
        #expect(Shuttle.nextRate(after: -2, forward: false) == -4)
    }

    @Test func pasteboardRoundTrip() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("kinema.tests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let a = UUID(), b = UUID(), s = UUID()
        pasteboard.clearContents()
        pasteboard.writeObjects([KinemaPasteboard.item(for: .init(assetID: a)), KinemaPasteboard.item(for: .init(assetID: b, includesVideo: false)),
                                 KinemaPasteboard.item(sequence: s), KinemaPasteboard.item(effect: "stylize.invert"),
                                 KinemaPasteboard.item(transition: BuiltIn.crossDissolve)])
        #expect(KinemaPasteboard.assets(on: pasteboard) == [.init(assetID: a), .init(assetID: b, includesVideo: false)])
        #expect(KinemaPasteboard.sequences(on: pasteboard) == [s])
        #expect(KinemaPasteboard.effects(on: pasteboard) == ["stylize.invert"] && KinemaPasteboard.transitions(on: pasteboard) == [BuiltIn.crossDissolve])
        #expect(KinemaPasteboard.effectPresets(on: pasteboard).isEmpty)
    }
}

@MainActor @Suite(.serialized) struct SessionObserverTests {
    @Test func factsChangeOnlyWhenTheirSliceDoes() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let observer = SessionObserver(session: fx.session)
        var projectChanges = 0
        observer.onProjectChange = { _ in projectChanges += 1 }
        var listened = 0
        let token = observer.addListener { listened += 1 }
        #expect(observer.project.assets.count == 3 && observer.project.sequences.count == 1)

        // Watch the assets slice: a drag preview mustn't touch it.
        final class Flag: @unchecked Sendable { var value = false }
        let assetsChanged = Flag()
        withObservationTracking { _ = observer.project.assets } onChange: { assetsChanged.value = true }
        let clip = fx.timeline.videoTracks[0].clips[0]
        let base = try #require(fx.session.beginInteractiveEdit())
        var moved = base
        moved.move([clip.id], by: Fixture.f(3))
        fx.session.previewInteractiveEdit(moved)
        await Self.hop()
        #expect(projectChanges == 1 && listened == 1, "the timeline panel and listeners hear every preview")
        #expect(!assetsChanged.value)
        fx.session.cancelInteractiveEdit()
        await Self.hop()

        // The inspector follows the selection: one clip of each kind leads.
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(clip.id)
        await Self.hop()
        observer.refreshInspector()
        #expect(observer.inspector.videoClip?.id == clip.id && observer.inspector.audioClip != nil && observer.inspector.hasSelection)
        fx.session.selectedClipIDs = []
        observer.refreshInspector()
        #expect(!observer.inspector.hasSelection && observer.inspector.timelineName == "Test")
        // Importing changes the assets slice.
        fx.commands.newBin()
        await Self.hop()
        #expect(observer.project.bins.count == 1)
        _ = token
    }

    static func hop() async {
        for _ in 0..<3 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }
}

@MainActor @Suite struct SymbolTests {
    /// Every SF Symbol name written in the app's sources exists on this system (a missing name draws nothing).
    @Test func everySymbolExists() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KinemaUI")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        let pattern = try NSRegularExpression(pattern: #"(?:systemName|symbol|systemSymbolName): "([a-z0-9.]+)""#)
        var names: Set<String> = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text) { names.insert(String(text[range])) }
            }
        }
        #expect(names.count > 40)
        for name in names.sorted() {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }
}
