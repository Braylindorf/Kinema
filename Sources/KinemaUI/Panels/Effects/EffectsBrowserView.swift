// OWNER: App workstream (W7). The effects browser: every video and audio effect and transition the modules
// publish, grouped by category, searchable, with favourites and saved presets. Double-click applies to the
// selection (a transition to the edit point nearest the playhead); drag onto a clip or a cut in the timeline.
import AppKit
import KinemaCore
import SwiftUI

struct EffectsBrowserView: View {
    let session: EditorSession
    @Bindable var state: WorkspaceState
    @Bindable var library: EffectLibrary

    @State private var expanded: Set<String> = ["Favorites", "Presets", "Video Effects", "Audio Effects", "Video Transitions", "Audio Transitions"]
    @State private var selection: String?

    private struct Entry: Identifiable, Hashable {
        enum Kind: Hashable { case effect, transition, preset }
        var id: String
        var name: String
        var category: String
        var kind: Kind
        var isVideo: Bool
    }

    private var videoEffects: [Entry] {
        EffectCatalog.videoEffects.map { Entry(id: $0.id, name: $0.name, category: $0.category, kind: .effect, isVideo: true) }
    }
    private var audioEffects: [Entry] {
        EffectCatalog.audioEffects.map { Entry(id: $0.id, name: $0.name, category: $0.category, kind: .effect, isVideo: false) }
    }
    private var videoTransitions: [Entry] {
        EffectCatalog.videoTransitions.map { Entry(id: $0.id, name: $0.name, category: $0.category, kind: .transition, isVideo: true) }
    }
    private var audioTransitions: [Entry] {
        EffectCatalog.audioTransitions.map { Entry(id: $0.id, name: $0.name, category: $0.category, kind: .transition, isVideo: false) }
    }
    private var presets: [Entry] {
        library.presets.map { preset in
            let descriptor = EffectCatalog.descriptor(for: preset.effect.typeID)
            return Entry(id: preset.id.uuidString, name: preset.name, category: descriptor?.name ?? "Effect", kind: .preset,
                         isVideo: descriptor?.kind != .audio)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchField(text: $state.effectsSearch, prompt: "Search effects")
                .frame(height: 22)
                .padding(.horizontal, Theme.space2)
                .padding(.vertical, Theme.space1 + 2)
            HLine()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let all = videoEffects + audioEffects + videoTransitions + audioTransitions
                    let favorites = all.filter { library.isFavorite($0.id) }
                    if !favorites.isEmpty { folder("Favorites", entries: favorites, grouped: false) }
                    if !presets.isEmpty { folder("Presets", entries: presets, grouped: true) }
                    folder("Video Effects", entries: videoEffects, grouped: true)
                    folder("Audio Effects", entries: audioEffects, grouped: true)
                    folder("Video Transitions", entries: videoTransitions, grouped: true)
                    folder("Audio Transitions", entries: audioTransitions, grouped: true)
                }
                .padding(.vertical, Theme.space1)
            }
        }
        .background(Theme.surface)
    }

    private var searching: Bool { !state.effectsSearch.trimmingCharacters(in: .whitespaces).isEmpty }

    @ViewBuilder
    private func folder(_ title: String, entries: [Entry], grouped: Bool) -> some View {
        let groups = EffectCatalog.grouped(entries, search: state.effectsSearch, name: \.name, category: \.category)
        let count = groups.reduce(0) { $0 + $1.1.count }
        if !(searching && count == 0) {
            SectionHeader(title: title, isExpanded: binding(title)) {
                Text("\(count)").font(Theme.textData).foregroundStyle(Theme.muted)
            }
            if expanded.contains(title) || searching {
                if count == 0 {
                    Text(title.contains("Audio Effects") ? "Audio effects arrive with the audio engine." : "None yet.")
                        .font(Theme.textLabel).foregroundStyle(Theme.muted)
                        .padding(.leading, Theme.space6).frame(height: Theme.rowHeight)
                } else if grouped {
                    ForEach(groups, id: \.0) { category, items in
                        let key = "\(title)/\(category)"
                        HStack(spacing: Theme.space1) {
                            Button {
                                withAnimation(Theme.ease(Theme.dur1)) { toggle(key) }
                            } label: {
                                HStack(spacing: Theme.space1) {
                                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                                        .rotationEffect(.degrees(expanded.contains(key) || searching ? 90 : 0))
                                        .foregroundStyle(Theme.muted).frame(width: Theme.space4)
                                    Image(systemName: "folder").font(.system(size: Theme.iconSmall)).foregroundStyle(Theme.muted)
                                    Text(category).font(Theme.textBody).foregroundStyle(Theme.fg)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.leading, Theme.space4)
                        .padding(.trailing, Theme.space2)
                        .frame(height: Theme.rowHeight - 4)
                        if expanded.contains(key) || searching {
                            ForEach(items) { row($0, indent: Theme.space6 + Theme.space1) }
                        }
                    }
                } else {
                    ForEach(groups.flatMap(\.1)) { row($0, indent: Theme.space5) }
                }
            }
        }
    }

    private func row(_ entry: Entry, indent: CGFloat) -> some View {
        EffectRow(name: entry.name, symbol: symbol(entry), isSelected: selection == entry.id,
                  isFavorite: entry.kind == .preset ? nil : library.isFavorite(entry.id),
                  toggleFavorite: { library.toggleFavorite(entry.id) },
                  select: { selection = entry.id; state.focusedPanel = .effects },
                  apply: { apply(entry) })
            .padding(.leading, indent)
            .onDrag { provider(entry) }
            .contextMenu {
                Button("Apply to Selection") { apply(entry) }
                if entry.kind != .preset {
                    Button(library.isFavorite(entry.id) ? "Remove from Favorites" : "Add to Favorites") { library.toggleFavorite(entry.id) }
                } else if let id = UUID(uuidString: entry.id) {
                    Button("Delete Preset", role: .destructive) { library.deletePreset(id) }
                }
            }
    }

    private func symbol(_ entry: Entry) -> String {
        switch entry.kind {
        case .effect: entry.isVideo ? "wand.and.stars" : "waveform.path"
        case .transition: entry.isVideo ? "square.split.diagonal" : "waveform.path.ecg"
        case .preset: "slider.horizontal.3"
        }
    }

    private func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(key) }, set: { if $0 { expanded.insert(key) } else { expanded.remove(key) } })
    }

    private func toggle(_ key: String) {
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
    }

    /// Double-click: an effect onto the selected clips; a transition at the edit point nearest the
    /// playhead on targeted tracks of its kind.
    private func apply(_ entry: Entry) {
        let commands = SessionCommands(session, transitionDuration: AppSettings.shared.transitionDuration(at: session.timeline?.frameRate ?? .fps30))
        switch entry.kind {
        case .effect:
            if let descriptor = EffectCatalog.descriptor(for: entry.id) { commands.applyEffect(descriptor) }
        case .preset:
            if let id = UUID(uuidString: entry.id), let preset = library.preset(id) { commands.applyPreset(preset) }
        case .transition:
            guard let timeline = commands.timeline else { session.statusMessage = "Open a sequence first."; return }
            let kind: TrackKind = entry.isVideo ? .video : .audio
            let time = commands.playhead
            var best: (TrackAddress, MediaTime)?
            for address in commands.targetedTracks(kind) {
                for clip in timeline[address]?.clips ?? [] {
                    for edge in [clip.start, clip.end] where best == nil || abs((edge - time).ticks) < abs((best!.1 - time).ticks) {
                        best = (address, edge)
                    }
                }
            }
            guard let best else { session.statusMessage = "There's no edit point on a targeted \(entry.isVideo ? "video" : "audio") track."; return }
            commands.addTransition(entry.id, at: best.1, on: best.0)
        }
    }

    private func provider(_ entry: Entry) -> NSItemProvider {
        switch entry.kind {
        case .effect: KinemaPasteboard.itemProvider(KinemaPasteboard.effect, data: Data(entry.id.utf8))
        case .transition: KinemaPasteboard.itemProvider(KinemaPasteboard.transition, data: Data(entry.id.utf8))
        case .preset: KinemaPasteboard.itemProvider(KinemaPasteboard.effectPreset, data: Data(entry.id.utf8))
        }
    }
}

private struct EffectRow: View {
    let name: String
    let symbol: String
    let isSelected: Bool
    /// Nil for presets (they can't be favourites).
    let isFavorite: Bool?
    let toggleFavorite: () -> Void
    let select: () -> Void
    let apply: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Theme.space2) {
            Image(systemName: symbol).font(.system(size: Theme.iconSmall)).foregroundStyle(Theme.muted).frame(width: Theme.space4)
            Text(name).font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1)
            Spacer(minLength: 0)
            if let isFavorite {
                Button(action: toggleFavorite) {
                    Image(systemName: isFavorite ? "star.fill" : "star").font(.system(size: Theme.iconSmall))
                        .foregroundStyle(isFavorite ? Theme.accent : Theme.muted)
                }
                .buttonStyle(KinemaIconButtonStyle(size: 22))
                .opacity(isFavorite || hovering || isSelected ? 1 : 0)
                .help(isFavorite ? "Remove from favorites" : "Add to favorites")
                .accessibilityLabel(isFavorite ? "Remove \(name) from favorites" : "Add \(name) to favorites")
            }
        }
        .padding(.trailing, Theme.space2)
        .frame(height: Theme.rowHeight - 4)
        .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(isSelected ? Theme.selectedTint : hovering ? Theme.hoverTint : .clear)
            .padding(.trailing, Theme.space1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: apply)
        .onTapGesture(perform: select)
        .help("Double-click to apply to the selection, or drag onto a clip")
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Apply", apply)
    }
}
