// OWNER: App workstream (W7). The project panel: search, list or icon view, the empty state, and the AppKit
// jobs the rows ask for (import into a bin, relink, reveal, confirm a delete).
import AppKit
import KinemaCore
import KinemaMedia
import SwiftUI
import UniformTypeIdentifiers

/// What the project panel's rows ask the app to do.
@MainActor
final class ProjectPanelActions {
    let session: EditorSession
    let state: WorkspaceState
    weak var workspaceActions: WorkspaceActions?
    weak var window: NSWindow?

    init(session: EditorSession, state: WorkspaceState) {
        self.session = session
        self.state = state
    }

    func takePendingRename() -> UUID? {
        defer { workspaceActions?.pendingRenameBin = nil }
        return workspaceActions?.pendingRenameBin
    }

    /// Imports files and folders (each dropped folder becomes a bin holding its media) into `bin`.
    func importFiles(_ urls: [URL], into bin: UUID?) {
        let groups = MediaFiles.collect(urls)
        Task {
            let commands = SessionCommands(session)
            for group in groups {
                let assets = await session.importMedia(group.files)
                guard !assets.isEmpty else { continue }
                var target = bin
                if let name = group.folder { target = commands.newBin(named: name, in: bin) }
                if target != nil { commands.move(assets: Set(assets.map(\.id)), bins: [], into: target) }
            }
        }
    }

    func reveal(_ assets: [UUID]) {
        let urls = assets.compactMap { session.project.asset($0)?.url }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { session.statusMessage = "The file isn't where the project says. Use Relink Media to find it."; return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func relink(_ asset: UUID) {
        guard let current = session.project.asset(asset) else { return }
        let panel = NSOpenPanel()
        panel.message = "Find “\(current.url.lastPathComponent)” for \(current.name)"
        panel.allowedContentTypes = MediaLibrary.importableTypes
        panel.directoryURL = current.url.deletingLastPathComponent()
        let finish: (NSApplication.ModalResponse) -> Void = { [session] response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { try await SessionCommands(session).relink(asset, to: url) } catch { session.statusMessage = "\(error)" }
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    private func name(of item: ProjectItem) -> String {
        switch item {
        case .asset(let id): session.project.asset(id)?.name ?? "this clip"
        case .bin(let id): session.project.bins.first { $0.id == id }?.name ?? "this bin"
        case .sequence(let id): session.project.timeline(id)?.name ?? "this sequence"
        }
    }

    /// Deletes after asking when clips in sequences would go too.
    func confirmDelete(_ items: [ProjectItem]) {
        let commands = SessionCommands(session)
        let assets = Set(items.compactMap { if case .asset(let id) = $0 { id } else { nil } })
        let bins = Set(items.compactMap { if case .bin(let id) = $0 { id } else { nil } })
        let sequences = Set(items.compactMap { if case .sequence(let id) = $0 { id } else { nil } })
        let allBins = commands.binsWithDescendants(bins)
        let doomed = assets.union(session.project.assets.filter { $0.binID.map(allBins.contains) ?? false }.map(\.id))
        let used = commands.clipCount(using: doomed)
        let binContents = doomed.count - assets.count
        guard used > 0 || binContents > 0 || !sequences.isEmpty else {
            commands.deleteItems(assets: assets, bins: bins, sequences: sequences)
            return
        }
        let alert = NSAlert()
        alert.messageText = items.count == 1 ? "Delete “\(name(of: items[0]))”?"
            : "Delete \(items.count) items?"
        var details: [String] = []
        if binContents > 0 { details.append("\(binContents) \(binContents == 1 ? "clip" : "clips") inside the bins will be removed from the project.") }
        if used > 0 { details.append("\(used) \(used == 1 ? "clip uses" : "clips use") this media in sequences and will be removed from them.") }
        if !sequences.isEmpty { details.append("Deleting a sequence also removes it where it's nested.") }
        alert.informativeText = details.joined(separator: " ") + " You can undo this."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { commands.deleteItems(assets: assets, bins: bins, sequences: sequences) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }
}

/// Media files from dropped files and folders.
nonisolated enum MediaFiles {
    struct Group {
        var folder: String?
        var files: [URL]
    }

    static func isMedia(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return MediaLibrary.importableTypes.contains { type.conforms(to: $0) }
    }

    /// Loose files in one group; each folder (searched to any depth) in a group named after it.
    static func collect(_ urls: [URL]) -> [Group] {
        var loose: [URL] = []
        var groups: [Group] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let files = (FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
                    .compactMap { $0 as? URL } ?? []).filter(isMedia).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                if !files.isEmpty { groups.append(Group(folder: url.lastPathComponent, files: files)) }
            } else if isMedia(url) {
                loose.append(url)
            }
        }
        return (loose.isEmpty ? [] : [Group(folder: nil, files: loose)]) + groups
    }
}

/// The panel body below the shared tab header.
struct ProjectPanelView: View {
    let session: EditorSession
    @Bindable var state: WorkspaceState
    let facts: ProjectFacts
    let thumbnails: ProjectThumbnails
    let actions: ProjectPanelActions

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.space1) {
                SearchField(text: $state.projectSearch, prompt: "Search project", focusRequest: state.searchFocusRequest)
                    .frame(height: 22)
                IconButton(symbol: "list.bullet", help: "List view", isSelected: !state.projectViewIsGrid, size: 24) { state.projectViewIsGrid = false }
                IconButton(symbol: "square.grid.2x2", help: "Icon view", isSelected: state.projectViewIsGrid, size: 24) { state.projectViewIsGrid = true }
            }
            .padding(.horizontal, Theme.space2)
            .padding(.vertical, Theme.space1 + 2)
            HLine()
            if facts.assets.isEmpty && facts.sequences.isEmpty && facts.bins.isEmpty {
                EmptyState(symbol: "square.and.arrow.down", title: "Import media to begin",
                           detail: "Press ⌘I, or drag files and folders here from the Finder.")
                    .onDrop(of: [.fileURL], isTargeted: nil) { providers in drop(providers) }
            } else if state.projectViewIsGrid {
                ProjectGridView(session: session, state: state, facts: facts, thumbnails: thumbnails, actions: actions)
            } else {
                ProjectListRepresentable(session: session, state: state, facts: facts, thumbnails: thumbnails, actions: actions)
            }
        }
        .background(Theme.surface)
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        FileDrops.loadURLs(providers) { actions.importFiles($0, into: nil) }
        return true
    }
}

/// File URLs out of SwiftUI drop providers, delivered on the main actor once all have loaded.
enum FileDrops {
    private nonisolated final class Box: @unchecked Sendable {
        let lock = NSLock()
        var urls: [Int: URL] = [:]
    }

    static func loadURLs(_ providers: [NSItemProvider], then: @escaping @MainActor ([URL]) -> Void) {
        let box = Box()
        let group = DispatchGroup()
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { box.lock.withLock { box.urls[index] = url } }
                group.leave()
            }
        }
        group.notify(queue: .main) { MainActor.assumeIsolated { then(box.lock.withLock { box.urls.sorted { $0.key < $1.key }.map(\.value) }) } }
    }
}

/// Hosts the AppKit list, reloading it when the panel's facts or search change.
struct ProjectListRepresentable: NSViewRepresentable {
    let session: EditorSession
    let state: WorkspaceState
    let facts: ProjectFacts
    let thumbnails: ProjectThumbnails
    let actions: ProjectPanelActions

    func makeNSView(context: Context) -> ProjectListView {
        let view = ProjectListView(session: session, state: state, facts: facts, thumbnails: thumbnails)
        view.actions = actions
        return view
    }

    func updateNSView(_ view: ProjectListView, context: Context) {
        // Reading these registers the dependency; they change only on real project changes.
        _ = facts.assets
        _ = facts.bins
        _ = facts.sequences
        _ = facts.offlineAssetIDs
        _ = state.projectSearch
        view.reload()
    }
}
