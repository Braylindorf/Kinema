// OWNER: App workstream (W7). Starts the app on the AppKit lifecycle so menus validate through the responder
// chain. `KinemaLauncher.run()` is what main.swift calls.
import AppKit
import KinemaCore
import KinemaEngine
import KinemaMedia

public enum KinemaLauncher {
    /// Runs the app until it quits. Call once from `main`.
    @MainActor public static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    /// When the process started, for launch-time measurements.
    nonisolated static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }()
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controller: MainWindowController?
    private var pendingOpens: [URL] = []
    private let recents = RecentProjectsMenu()

    func applicationWillFinishLaunching(_ notification: Notification) {
        AppSettings.shared.apply()
        Self.applyAppearanceOverride()
        let menu = MainMenu.build()
        recents.install(in: menu) { [weak self] url in self?.open([url]) }
        NSApp.mainMenu = menu
        TypingKeys.install()
        _ = KinemaLauncher.processStart
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if SnapshotRunner.startIfRequested() || Bench.startIfRequested() { return }
        do {
            // Copied clips go to the system pasteboard in a normal launch; the self-test keeps its own.
            if !SelfTest.isRequested { KinemaClipboard.shared = KinemaClipboard(pasteboard: .general) }
            let services = try EngineServices()
            // Compile the compositor's pipelines now, off the main thread, so the first frame isn't late.
            let compositor = services.compositor
            Task.detached(priority: .userInitiated) { try? await compositor.warmUp() }
            // The self-test never opens a sound device (AGENTS.md: no audible sound).
            let session = EditorSession(services: services, usesAudioDevice: !SelfTest.isRequested)
            let controller = MainWindowController(session: session)
            self.controller = controller
            controller.window?.setFrameAutosaveName("KinemaMainWindow")
            if controller.window?.setFrameUsingName("KinemaMainWindow") != true { controller.window?.center() }
            controller.showWindow(nil)
            NSApp.activate()
            if !pendingOpens.isEmpty { open(pendingOpens); pendingOpens = [] }
            SelfTest.startIfRequested(controller: controller)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Kinema can't start"
            alert.informativeText = "\(error)"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    /// Diagnostics: `KINEMA_APPEARANCE=dark|light` forces the appearance.
    static func applyAppearanceOverride() {
        switch ProcessInfo.processInfo.environment["KINEMA_APPEARANCE"]?.lowercased() {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
    }

    /// Finder double-clicks and drops on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard controller != nil else { pendingOpens += urls; return }
        open(urls)
    }

    private func open(_ urls: [URL]) {
        guard let controller else { return }
        let projects = urls.filter { $0.pathExtension.lowercased() == ProjectFile.fileExtension }
        let media = urls.filter { $0.pathExtension.lowercased() != ProjectFile.fileExtension }
        if let project = projects.first {
            controller.confirmDiscard("Open") { controller.open(project) }
        }
        if !media.isEmpty { controller.workspace.projectActions.importFiles(media, into: nil) }
        controller.showWindow(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { controller?.showWindow(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller, controller.session.hasUnsavedChanges, !controller.discarded else { return .terminateNow }
        controller.confirmDiscard("Quit", onCancel: { NSApp.reply(toApplicationShouldTerminate: false) }) {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

/// File ▸ Open Recent, filled from the system's recent documents.
@MainActor
final class RecentProjectsMenu: NSObject, NSMenuDelegate {
    private var openURL: ((URL) -> Void)?

    func install(in main: NSMenu, open: @escaping (URL) -> Void) {
        openURL = open
        let file = main.items.first { $0.title == "File" }?.submenu
        file?.items.first { $0.title == "Open Recent" }?.submenu?.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let urls = NSDocumentController.shared.recentDocumentURLs
        for url in urls {
            let item = NSMenuItem(title: url.deletingPathExtension().lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            menu.addItem(item)
        }
        if !urls.isEmpty { menu.addItem(.separator()) }
        let clear = NSMenuItem(title: "Clear Menu", action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: "")
        clear.target = NSDocumentController.shared
        menu.addItem(clear)
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        openURL?(url)
    }
}
