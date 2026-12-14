// OWNER: App workstream (W7). The project panel's icon view: thumbnails of one bin's contents (bins open in
// place with a path back up), hover-scrub across a clip, click and ⌘-click selection, double-click to open,
// drag to the timeline or a monitor.
import AppKit
import KinemaCore
import SwiftUI

struct ProjectGridView: View {
    let session: EditorSession
    @Bindable var state: WorkspaceState
    let facts: ProjectFacts
    let thumbnails: ProjectThumbnails
    let actions: ProjectPanelActions

    private var tree: ProjectTree {
        ProjectTree(assets: facts.assets, bins: facts.bins, sequences: facts.sequences, offline: facts.offlineAssetIDs, search: state.projectSearch)
    }

    var body: some View {
        let tree = self.tree
        VStack(spacing: 0) {
            if let bin = state.gridBinID, !tree.isSearching {
                HStack(spacing: Theme.space1) {
                    Button {
                        state.gridBinID = facts.bins.first { $0.id == bin }?.parentID
                    } label: {
                        Label("Back", systemImage: "chevron.left").labelStyle(.iconOnly)
                    }
                    .buttonStyle(KinemaIconButtonStyle(size: 24))
                    .help("Up one bin")
                    Text(path(to: bin)).font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
                    Spacer()
                }
                .padding(.horizontal, Theme.space2)
                .frame(height: Theme.rowHeight)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.tileWidth, maximum: Theme.tileWidth * 1.4), spacing: Theme.space2)],
                          spacing: Theme.space3) {
                    ForEach(tree.children(of: tree.isSearching ? nil : state.gridBinID), id: \.self) { item in
                        ProjectTile(item: item, tree: tree, session: session, thumbnails: thumbnails,
                                    isSelected: isSelected(item), select: { select(item, $0) }, open: { open(item) })
                    }
                }
                .padding(Theme.space2)
            }
        }
        .background(Theme.surface)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            FileDrops.loadURLs(providers) { actions.importFiles($0, into: state.gridBinID) }
            return true
        }
    }

    @State private var selectedOther: Set<ProjectItem> = []

    private func isSelected(_ item: ProjectItem) -> Bool {
        if case .asset(let id) = item { return session.selectedAssetIDs.contains(id) }
        return selectedOther.contains(item)
    }

    private func select(_ item: ProjectItem, _ extend: Bool) {
        state.focusedPanel = .project
        if !extend {
            session.selectedAssetIDs = []
            selectedOther = []
        }
        if case .asset(let id) = item {
            if session.selectedAssetIDs.contains(id) && extend { session.selectedAssetIDs.remove(id) } else { session.selectedAssetIDs.insert(id) }
        } else if selectedOther.contains(item) && extend {
            selectedOther.remove(item)
        } else {
            selectedOther.insert(item)
        }
    }

    private func open(_ item: ProjectItem) {
        switch item {
        case .bin(let id): state.gridBinID = id
        case .asset(let id):
            session.openInSource(id)
            state.activeMonitor = .source
            state.focusedPanel = .source
        case .sequence(let id): session.activateTimeline(id)
        }
    }

    private func path(to bin: UUID) -> String {
        var names: [String] = []
        var current: UUID? = bin
        while let id = current, let found = facts.bins.first(where: { $0.id == id }), names.count < 64 {
            names.insert(found.name, at: 0)
            current = found.parentID
        }
        return (["Project"] + names).joined(separator: " ▸ ")
    }
}

/// One tile: a picture (or icon), the name, and the duration.
private struct ProjectTile: View {
    let item: ProjectItem
    let tree: ProjectTree
    let session: EditorSession
    let thumbnails: ProjectThumbnails
    let isSelected: Bool
    let select: (Bool) -> Void
    let open: () -> Void

    @State private var image: CGImage?
    @State private var step = 0
    @State private var hovering = false

    private var asset: MediaAsset? { if case .asset(let id) = item { tree.assets[id] } else { nil } }
    private var offline: Bool { if case .asset(let id) = item { tree.offline.contains(id) } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space1) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Color(nsColor: Theme.NS.viewerStage))
                if let image, !offline {
                    Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: symbol).font(.system(size: 24, weight: .light))
                        .foregroundStyle(offline ? Theme.danger : Theme.muted)
                }
                if let label = asset?.label {
                    VStack { Spacer(); Rectangle().fill(Color(nsColor: Theme.NS.label(label))).frame(height: 3) }
                }
                if hovering, asset?.kind == .video, !offline {
                    // Where the hover scrub is in the clip.
                    GeometryReader { geometry in
                        Rectangle().fill(Theme.accent).frame(width: 2)
                            .offset(x: geometry.size.width * CGFloat(step) / CGFloat(ProjectThumbnails.steps - 1))
                    }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(isSelected ? Theme.accent : Theme.line, lineWidth: isSelected ? 2 : 1))
            .onContinuousHover { phase in
                guard let asset, asset.kind == .video else { return }
                switch phase {
                case .active(let point):
                    if !hovering, !offline {
                        thumbnails.loadStrip(asset) { landed in if landed == step { load() } }
                    }
                    hovering = true
                    let width = max(Theme.tileWidth, 1)
                    let next = min(max(Int(point.x / width * CGFloat(ProjectThumbnails.steps)), 0), ProjectThumbnails.steps - 1)
                    if next != step { step = next; load() }
                case .ended:
                    hovering = false
                    step = 0
                    load()
                }
            }
            HStack(spacing: Theme.space1) {
                Text(tree.name(of: item)).font(Theme.textLabel).foregroundStyle(offline ? Theme.muted : Theme.fg).lineLimit(1)
                Spacer(minLength: 0)
                Text(tree.text(for: item, column: .duration)).font(Theme.textData).foregroundStyle(Theme.muted).lineLimit(1)
            }
        }
        .padding(Theme.space1)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(isSelected ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear)))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { open() }
        .simultaneousGesture(TapGesture().modifiers(.command).onEnded { select(true) })
        .onTapGesture { select(false) }
        .onDrag { provider() }
        .task(id: asset?.id) { load() }
        .help(offline ? "This file is missing. Choose File ▸ Relink Media… to find it." : tree.name(of: item))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private var symbol: String {
        if offline { return "exclamationmark.triangle" }
        switch item {
        case .bin: return "folder"
        case .sequence: return "film.stack"
        case .asset: return asset?.kind == .audio ? "waveform" : asset?.kind == .image ? "photo" : "film"
        }
    }

    private func load() {
        guard let asset, asset.hasVideo, !offline else { return }
        let wanted = step
        if let cached = thumbnails.cached(.init(asset: asset.id, step: wanted)) { image = cached; return }
        thumbnails.load(asset, step: wanted) { loaded in
            if wanted == step, let loaded { image = loaded }
        }
    }

    private func provider() -> NSItemProvider {
        switch item {
        case .asset(let id):
            let ids = session.selectedAssetIDs.contains(id) ? Array(session.selectedAssetIDs) : [id]
            let provider = NSItemProvider()
            // One provider carries the first asset; the timeline reads every item it is given.
            if let data = try? JSONEncoder().encode(KinemaPasteboard.AssetDrag(assetID: ids.first ?? id)) {
                provider.registerDataRepresentation(forTypeIdentifier: KinemaPasteboard.asset.rawValue, visibility: .ownProcess) { done in
                    done(data, nil)
                    return nil
                }
            }
            return provider
        case .sequence(let id):
            return KinemaPasteboard.itemProvider(KinemaPasteboard.sequence, data: Data(id.uuidString.utf8))
        case .bin:
            return NSItemProvider()
        }
    }
}
