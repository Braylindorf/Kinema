// OWNER: App workstream (W7). The one main window: the workspace, a slim unified toolbar with the workspace
// presets and Export, the title with the project name and edited dot, the sheets, panel focus, and the
// document commands (new, open, save, revert, import, export frame, autosave, unsaved-changes prompts).
import AppKit
import KinemaCore
import KinemaEngine
import KinemaMedia
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, DocumentCommands {
    public private(set) var session: EditorSession
    public let state = WorkspaceState()
    public let queue: ExportJobs
    public let settings: AppSettings
    public private(set) var actions: WorkspaceActions
    public private(set) var workspace: WorkspaceView!
    private var sheet: NSWindow?
    private var auxiliary: [String: NSWindow] = [:]
    private var autosaveTimer: Timer?
    /// True once the person chose not to save (closing then quitting doesn't ask twice).
    public private(set) var discarded = false
    private var firstResponderObservation: NSKeyValueObservation?
    public static let projectType = UTType(exportedAs: ProjectFile.typeIdentifier, conformingTo: .package)

    public init(session: EditorSession, settings: AppSettings = .shared, frame: NSRect = NSRect(x: 0, y: 0, width: 1440, height: 900),
                showsToolbar: Bool = true, layoutDefaults: UserDefaults = .standard) {
        self.session = session
        self.settings = settings
        queue = ExportJobs(services: session.services)
        state.defaults = layoutDefaults
        actions = WorkspaceActions(session: session, state: state, settings: settings)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 1100, height: 680)
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.titlebarSeparatorStyle = .line
        super.init(window: window)
        window.delegate = self
        if showsToolbar { installToolbar(window) }
        buildWorkspace()
        queue.report = { [weak self] message in self?.session.statusMessage = message }
        trackTitle()
        trackDialogs()
        TypingKeys.onKHeld = { [weak self] held in self?.actions.shuttle.isKHeld = held }
        session.program.quality = settings.playbackQuality
        session.source.quality = settings.playbackQuality
        settings.applyAudioDevice()
        settings.applyCaches(to: session.services.media)
        scheduleAutosave()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("MainWindowController is created in code") }

    /// (Re)builds the workspace for the current session.
    private func buildWorkspace() {
        actions.session = session
        actions.documents = self
        workspace = WorkspaceView(session: session, state: state, queue: queue, actions: actions,
                                  openQueue: { [weak self] in self?.showExportQueue() })
        workspace.projectActions.window = window
        actions.onLayoutChange = { [weak self] in
            guard let self else { return }
            self.workspace.presetChanged()
        }
        actions.revealPanel = { [weak self] panel in self?.workspace.reveal(panel) }
        window?.contentView = workspace
        // The end of the responder chain: window → this controller → the actions.
        nextResponder = actions
        firstResponderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, let view = window.firstResponder as? NSView, let panel = self.workspace.panel(containing: view) else { return }
                if self.state.focusedPanel != panel { self.state.focusedPanel = panel }
                if panel == .source || panel == .program { self.state.activeMonitor = panel == .source ? .source : .program }
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.workspace.timeline)
        }
    }

    // MARK: Toolbar

    private func installToolbar(_ window: NSWindow) {
        let toolbar = NSToolbar(identifier: "KinemaMain")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
    }

    private static let workspaceItem = NSToolbarItem.Identifier("workspace")
    private static let exportItem = NSToolbarItem.Identifier("export")
    private static let importItem = NSToolbarItem.Identifier("import")

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.importItem, .flexibleSpace, Self.workspaceItem, .flexibleSpace, Self.exportItem]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case Self.workspaceItem:
            let switcher = NSHostingView(rootView: WorkspaceSwitcher(state: state) { [weak self] preset in
                guard let self else { return }
                self.state.preset = preset
                self.workspace.presetChanged()
            })
            switcher.frame.size = switcher.fittingSize
            item.view = switcher
            item.label = "Workspace"
        case Self.exportItem:
            item.label = "Export"
            item.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Export")
            item.toolTip = "Export media (⌘M)"
            item.action = #selector(WorkspaceActions.exportMedia(_:))
            item.isBordered = true
        case Self.importItem:
            item.label = "Import"
            item.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "Import")
            item.toolTip = "Import media (⌘I)"
            item.action = #selector(WorkspaceActions.importMedia(_:))
            item.isBordered = true
        default:
            return nil
        }
        return item
    }


    // MARK: Title

    private var displayName: String {
        let name = workspace?.observer.project.projectName ?? session.project.name
        return session.fileURL.map { $0.deletingPathExtension().lastPathComponent } ?? (name.isEmpty ? "Untitled" : name)
    }

    /// Follows narrow facts only (not `session.project`, which changes on every drag preview).
    private func trackTitle() {
        withObservationTracking {
            let facts = workspace.observer.project
            window?.title = displayName
            window?.subtitle = facts.sequences.first { $0.id == facts.activeTimelineID }?.name ?? ""
            window?.isDocumentEdited = session.hasUnsavedChanges
            window?.representedURL = session.fileURL
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.trackTitle() } }
        }
    }

    // MARK: Sheets

    private func trackDialogs() {
        withObservationTracking {
            _ = state.dialog
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.presentDialog()
                    self?.trackDialogs()
                }
            }
        }
    }

    private func presentDialog() {
        if let sheet, state.dialog == nil {
            window?.endSheet(sheet)
            self.sheet = nil
            return
        }
        guard let dialog = state.dialog, sheet == nil, let window else { return }
        let content = dialogView(dialog)
        let controller = NSHostingController(rootView: content)
        let panel = NSWindow(contentViewController: controller)
        panel.styleMask = [.titled]
        sheet = panel
        window.beginSheet(panel) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sheet = nil
                if self?.state.dialog != nil { self?.state.dialog = nil }
            }
        }
    }

    /// The SwiftUI view for a sheet (also used by the snapshot runner).
    public func dialogView(_ dialog: WorkspaceDialog) -> AnyView {
        let close: () -> Void = { [weak self] in self?.state.dialog = nil }
        switch dialog {
        case .export: return AnyView(ExportDialog(session: session, queue: queue, preview: previewImage(), close: close))
        case .newSequence: return AnyView(NewSequenceDialog(session: session, close: close))
        case .sequenceSettings: return AnyView(SequenceSettingsSheet(session: session, close: close))
        case .speedDuration: return AnyView(SpeedDurationDialog(session: session, close: close))
        case .audioGain: return AnyView(AudioGainDialog(session: session, close: close))
        case .renameClip(let id): return AnyView(RenameClipDialog(session: session, clipID: id, close: close))
        case .pasteAttributes: return AnyView(PasteAttributesDialog(session: session, close: close))
        case .colorMatte: return AnyView(ColorMatteDialog(session: session, close: close))
        case .editMarker(let id): return AnyView(MarkerDialog(session: session, markerID: id, close: close))
        }
    }

    /// The program monitor's frame, for the export dialog.
    func previewImage() -> CGImage? {
        workspace.program.viewer.currentFrame.flatMap { PixelBuffers.cgImage(from: $0.pixelBuffer) }
    }

    // MARK: Auxiliary windows

    private func showWindow(_ key: String, title: String, content: @autoclosure () -> AnyView) {
        if let existing = auxiliary[key] {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let controller = NSHostingController(rootView: content())
        let panel = NSWindow(contentViewController: controller)
        panel.title = title
        panel.styleMask = [.titled, .closable]
        panel.isReleasedWhenClosed = false
        panel.center()
        auxiliary[key] = panel
        panel.makeKeyAndOrderFront(nil)
    }

    public func showSettings() {
        showWindow("settings", title: "Settings", content: AnyView(SettingsView(settings: settings, media: session.services.media)))
    }

    public func showShortcuts() {
        let entries = NSApp.mainMenu.map { MainMenu.shortcuts(in: $0) } ?? []
        showWindow("shortcuts", title: "Keyboard Shortcuts", content: AnyView(ShortcutsView(entries: entries)))
    }

    public func showExportQueue() {
        showWindow("queue", title: "Export Queue", content: AnyView(ExportQueueView(queue: queue)))
    }

    // MARK: Documents

    /// Asks to save unsaved changes; calls `then` unless the person cancels.
    public func confirmDiscard(_ verb: String, onCancel: (() -> Void)? = nil, then: @escaping () -> Void) {
        guard session.hasUnsavedChanges, let window else { then(); return }
        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes you made to “\(displayName)”?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don't Save")
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                switch response {
                case .alertFirstButtonReturn:
                    self?.save { saved in if saved { then() } else { onCancel?() } }
                case .alertThirdButtonReturn:
                    self?.discarded = true
                    then()
                default:
                    onCancel?()
                }
            }
        }
    }

    public func newProject() {
        confirmDiscard("New Project") { [weak self] in self?.replaceSession(EditorSession(services: self!.session.services)) }
    }

    /// Starts over with `session` (a new, empty project).
    public func replaceSession(_ new: EditorSession) {
        session.program.pause()
        session.source.pause()
        session = new
        buildWorkspace()
        trackTitle()
    }

    public func openProject() {
        confirmDiscard("Open") { [weak self] in
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [Self.projectType]
            panel.treatsFilePackagesAsDirectories = false
            guard let self, let window = self.window else { return }
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    guard response == .OK, let url = panel.url else { return }
                    self.open(url)
                }
            }
        }
    }

    /// Opens a project (or imports media files dropped on the Dock icon).
    public func open(_ url: URL) {
        guard url.pathExtension.lowercased() == ProjectFile.fileExtension else {
            Task { await session.importMedia([url]) }
            return
        }
        do {
            try session.open(url)
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            session.statusMessage = "Opened \(url.deletingPathExtension().lastPathComponent)"
            let session = self.session
            Task { if let report = await SessionCommands(session).offlineReport() { session.statusMessage = report } }
            offerAutosave(for: url)
        } catch {
            session.statusMessage = "\(error)"
        }
    }

    public func saveProject() { save { _ in } }
    public func saveProjectAs() { saveAs { _ in } }

    private func save(_ done: @escaping (Bool) -> Void) {
        guard let url = session.fileURL else { saveAs(done); return }
        write(to: url, done)
    }

    private func saveAs(_ done: @escaping (Bool) -> Void) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.projectType]
        panel.nameFieldStringValue = displayName
        guard let window else { done(false); return }
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { done(false); return }
                self?.write(to: url, done)
            }
        }
    }

    private func write(to url: URL, _ done: (Bool) -> Void) {
        do {
            try session.save(to: url)
            try? FileManager.default.removeItem(at: Self.autosaveURL(for: url))
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            session.statusMessage = "Saved \(url.deletingPathExtension().lastPathComponent)"
            done(true)
        } catch {
            session.statusMessage = "\(error)"
            done(false)
        }
    }

    public func revertProject() {
        guard let url = session.fileURL, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Revert to the last saved version of “\(displayName)”?"
        alert.informativeText = "Your current changes will be lost."
        alert.addButton(withTitle: "Revert")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn, let self else { return }
                do { try self.session.open(url) } catch { self.session.statusMessage = "\(error)" }
            }
        }
    }

    public func importMedia() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = MediaLibrary.importableTypes
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let self else { return }
                self.workspace.projectActions.importFiles(panel.urls, into: nil)
            }
        }
    }

    /// File ▸ Export ▸ Frame: the exact frame under the program playhead at full size, through
    /// `PlaybackEngine.exportStill` (rendered fresh, whatever the monitor's playback resolution), as PNG,
    /// JPEG or TIFF by the name's extension.
    public func exportFrame() {
        guard let timeline = session.timeline, timeline.duration > .zero, let window else {
            session.statusMessage = "There's no frame on the program monitor to export."
            return
        }
        let time = session.program.currentTime
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff]
        panel.nameFieldStringValue = "\(timeline.name) \(Timecode.string(for: time, rate: timeline.frameRate).replacingOccurrences(of: ":", with: ".")).png"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url, let self else { return }
                self.exportFrame(at: time, to: url)
            }
        }
    }

    /// Writes the program's frame at `time` to `url` (the format from its extension).
    public func exportFrame(at time: MediaTime, to url: URL) {
        let format: StillExportFormat = switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": .jpeg
        case "tif", "tiff": .tiff
        default: .png
        }
        let engine = session.program
        let session = self.session
        Task {
            do {
                try await engine.exportStill(at: time, to: url, format: format)
                session.statusMessage = "Exported \(url.lastPathComponent)"
            } catch {
                session.statusMessage = "Couldn't export the frame: \(error)"
            }
        }
    }

    public func exportInterchange(_ format: InterchangeFormat) {
        let commands = SessionCommands(session)
        guard let text = commands.interchangeText(format), let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: SessionCommands.fileExtension(format)) ?? .plainText]
        panel.nameFieldStringValue = (session.timeline?.name ?? "Sequence") + "." + SessionCommands.fileExtension(format)
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                do {
                    try text.write(to: url, atomically: true, encoding: .utf8)
                    self?.session.statusMessage = "Exported \(url.lastPathComponent)"
                } catch {
                    self?.session.statusMessage = "Couldn't save \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
    }

    public func importInterchange() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "xml") ?? .xml, UTType(filenameExtension: "edl") ?? .plainText]
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url, let self else { return }
                do { try SessionCommands(self.session).importInterchange(from: url) } catch { self.session.statusMessage = "\(error)" }
            }
        }
    }

    public func revealInFinder() {
        workspace.projectActions.reveal(Array(session.selectedAssetIDs))
    }

    public func relinkMedia() {
        guard let id = session.selectedAssetIDs.first else { return }
        workspace.projectActions.relink(id)
    }

    // MARK: Autosave

    /// Autosaves live inside the project package (or in Application Support for an untitled project).
    static func autosaveURL(for project: URL?) -> URL {
        if let project { return project.appendingPathComponent("Autosave") }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("Kinema/Autosave/Untitled.kinema")
    }

    private func scheduleAutosave() {
        autosaveTimer?.invalidate()
        guard settings.autosaveMinutes > 0 else { return }
        let timer = Timer(timeInterval: Double(settings.autosaveMinutes) * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autosave() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        autosaveTimer = timer
    }

    func autosave() {
        guard session.hasUnsavedChanges else { return }
        let url = Self.autosaveURL(for: session.fileURL)
        let project = session.project
        Task.detached(priority: .utility) {
            try? ProjectFile.write(project, to: url)
        }
    }

    /// When a project's autosave is newer than its last save, offers to restore it.
    private func offerAutosave(for url: URL) {
        let autosave = Self.autosaveURL(for: url)
        let saved = (try? url.appendingPathComponent("project.json").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let auto = (try? autosave.appendingPathComponent("project.json").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let auto, let saved, auto > saved, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Restore the autosaved changes to “\(url.deletingPathExtension().lastPathComponent)”?"
        alert.informativeText = "Kinema autosaved changes after the project was last saved."
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Keep Saved Version")
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn, let self, let restored = try? ProjectFile.read(from: autosave) else { return }
                self.session.edit("Restore Autosave") { $0 = restored }
                self.session.statusMessage = "Restored the autosaved changes"
            }
        }
    }

    // MARK: Window

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard session.hasUnsavedChanges else { return true }
        confirmDiscard("Close") { [weak self] in
            guard let self else { return }
            self.session.program.pause()
            self.discarded = true
            sender.close()
        }
        return false
    }

    public func windowWillClose(_ notification: Notification) {
        session.program.pause()
        session.source.pause()
        NSApp.terminate(nil)
    }
}

/// The sequence settings as a sheet (Sequence ▸ Sequence Settings…).
struct SequenceSettingsSheet: View {
    let session: EditorSession
    var close: () -> Void

    var body: some View {
        DialogFrame(title: "Sequence Settings", primary: "Done", width: 440, onCancel: close, onPrimary: close) {
            if let timeline = session.timeline {
                SequenceSettingsForm(session: session, timelineID: timeline.id, name: timeline.name, settings: timeline.settings)
                    .frame(height: 200)
            }
        }
    }
}
