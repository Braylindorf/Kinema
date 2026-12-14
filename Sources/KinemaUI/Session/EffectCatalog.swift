// OWNER: App workstream (W7). Every effect and transition the app offers, as the effects browser and the
// inspector see them, plus the person's favourites and saved presets. Descriptors come from the modules
// that implement them (`VideoEffects`, `AudioEffects`, `VideoTransitions`), looked up by stable id.
import Foundation
import KinemaAudio
import KinemaCore
import KinemaRender

public enum EffectCatalog {
    /// Extra descriptors for checks of the generated inspector (snapshots and tests register a layout
    /// probe here). Empty in normal use.
    nonisolated(unsafe) public static var extraEffects: [EffectDescriptor] = []

    public static var videoEffects: [EffectDescriptor] { VideoEffects.descriptors + extraEffects.filter { $0.kind == .video } }
    public static var audioEffects: [EffectDescriptor] { AudioEffects.descriptors + extraEffects.filter { $0.kind == .audio } }
    public static var videoTransitions: [TransitionDescriptor] { VideoTransitions.descriptors }
    public static var audioTransitions: [TransitionDescriptor] { AudioEffects.transitionDescriptors }

    public static func descriptor(for typeID: String) -> EffectDescriptor? {
        VideoEffects.descriptor(for: typeID) ?? AudioEffects.descriptor(for: typeID) ?? extraEffects.first { $0.id == typeID }
    }

    public static func transition(for typeID: String) -> TransitionDescriptor? {
        VideoTransitions.descriptor(for: typeID) ?? AudioEffects.transitionDescriptors.first { $0.id == typeID }
    }

    /// Descriptors grouped by category, categories and names sorted, filtered by `search` (matched
    /// against name and category, case- and diacritic-insensitive).
    public static func grouped<T>(_ items: [T], search: String, name: (T) -> String, category: (T) -> String) -> [(String, [T])] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let matches = query.isEmpty ? items : items.filter {
            name($0).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || category($0).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        let groups = Dictionary(grouping: matches, by: category)
        return groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { key in
            (key, groups[key]!.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending })
        }
    }
}

/// A saved set of values for one effect.
nonisolated public struct EffectPreset: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var effect: EffectInstance

    public init(id: UUID = UUID(), name: String, effect: EffectInstance) {
        self.id = id
        self.name = name
        self.effect = effect
    }
}

/// Favourites and presets, kept in the person's defaults (not in projects).
@MainActor @Observable
public final class EffectLibrary {
    public static let shared = EffectLibrary()

    public private(set) var favorites: Set<String>
    public private(set) var presets: [EffectPreset]
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        favorites = Set(defaults.stringArray(forKey: "effects.favorites") ?? [])
        presets = (defaults.data(forKey: "effects.presets")).flatMap { try? JSONDecoder().decode([EffectPreset].self, from: $0) } ?? []
    }

    public func isFavorite(_ id: String) -> Bool { favorites.contains(id) }

    public func toggleFavorite(_ id: String) {
        if favorites.contains(id) { favorites.remove(id) } else { favorites.insert(id) }
        defaults.set(Array(favorites).sorted(), forKey: "effects.favorites")
    }

    @discardableResult
    public func savePreset(named name: String, from effect: EffectInstance) -> EffectPreset {
        var stored = effect
        stored.id = UUID()
        let preset = EffectPreset(name: name.isEmpty ? "Preset" : name, effect: stored)
        presets.append(preset)
        persist()
        return preset
    }

    public func deletePreset(_ id: UUID) {
        presets.removeAll { $0.id == id }
        persist()
    }

    public func preset(_ id: UUID) -> EffectPreset? { presets.first { $0.id == id } }

    private func persist() {
        if let data = try? JSONEncoder().encode(presets) { defaults.set(data, forKey: "effects.presets") }
    }
}

extension SessionCommands {
    /// Adds `descriptor`'s effect to each selected clip of its kind (a video effect to video clips, an
    /// audio effect to audio clips). Returns how many clips got it.
    @discardableResult
    public func applyEffect(_ descriptor: EffectDescriptor, to clipIDs: Set<UUID>? = nil) -> Int {
        applyEffectInstance(descriptor.makeInstance(), kind: descriptor.kind, name: descriptor.name, to: clipIDs)
    }

    /// Adds a preset's effect (with its values) to the selected clips of its kind.
    @discardableResult
    public func applyPreset(_ preset: EffectPreset, to clipIDs: Set<UUID>? = nil) -> Int {
        let kind = EffectCatalog.descriptor(for: preset.effect.typeID)?.kind ?? .video
        return applyEffectInstance(preset.effect, kind: kind, name: preset.name, to: clipIDs)
    }

    private func applyEffectInstance(_ instance: EffectInstance, kind: EffectKind, name: String, to clipIDs: Set<UUID>?) -> Int {
        guard let timeline else { return 0 }
        let candidates = clipIDs ?? session.selectedClipIDs
        let trackKind: TrackKind = kind == .video ? .video : .audio
        let targets = candidates.filter { timeline.locate($0)?.address.kind == trackKind }
        guard !targets.isEmpty else {
            session.statusMessage = "Select a \(kind == .video ? "video" : "audio") clip to apply \(name) to."
            return 0
        }
        session.editTimeline("Apply \(name)") { timeline in
            for id in targets {
                var copy = instance
                copy.id = UUID()
                timeline.updateClip(id) { $0.effects.append(copy) }
            }
        }
        return targets.count
    }

    public func removeEffect(_ instance: UUID, from clipID: UUID) {
        session.editTimeline("Remove Effect") { $0.updateClip(clipID) { $0.effects.removeAll { $0.id == instance } } }
    }

    public func setEffectEnabled(_ instance: UUID, on clipID: UUID, _ enabled: Bool) {
        session.editTimeline(enabled ? "Enable Effect" : "Disable Effect") { timeline in
            timeline.updateClip(clipID) { clip in
                if let index = clip.effects.firstIndex(where: { $0.id == instance }) { clip.effects[index].isEnabled = enabled }
            }
        }
    }

    /// Moves an effect to `index` in the clip's list (drag to reorder).
    public func moveEffect(_ instance: UUID, on clipID: UUID, to index: Int) {
        session.editTimeline("Reorder Effects") { timeline in
            timeline.updateClip(clipID) { clip in
                guard let from = clip.effects.firstIndex(where: { $0.id == instance }) else { return }
                let effect = clip.effects.remove(at: from)
                clip.effects.insert(effect, at: min(max(index, 0), clip.effects.count))
            }
        }
    }

    /// Puts every parameter of an effect back to its default (and drops its keyframes).
    public func resetEffect(_ instance: UUID, on clipID: UUID) {
        session.editTimeline("Reset Effect") { timeline in
            timeline.updateClip(clipID) { clip in
                guard let index = clip.effects.firstIndex(where: { $0.id == instance }),
                      let descriptor = EffectCatalog.descriptor(for: clip.effects[index].typeID) else { return }
                clip.effects[index].params = descriptor.makeInstance().params
            }
        }
    }

    /// Applies one of the effect's factory presets (`AudioEffects.presets(for:)`): its defaults, then the
    /// preset's values, as one undo step named after the preset.
    public func applyFactoryPreset(_ preset: AudioEffectPreset, to instance: UUID, on clipID: UUID) {
        session.editTimeline("Apply “\(preset.name)”") { timeline in
            timeline.updateClip(clipID) { clip in
                guard let index = clip.effects.firstIndex(where: { $0.id == instance }),
                      let descriptor = EffectCatalog.descriptor(for: clip.effects[index].typeID) else { return }
                var params = descriptor.makeInstance().params
                for (id, value) in preset.parameters where params[id] != nil { params[id] = AnimatedValue(value) }
                clip.effects[index].params = params
            }
        }
    }

    /// Resets the built-in Motion, Opacity or Audio values.
    public func resetBuiltIn(_ targets: [ParamTarget], on clipIDs: Set<UUID>, blendMode: Bool = false) {
        let identity = Clip(name: "", content: .adjustment, start: .zero, duration: MediaTime(ticks: 1))
        session.editTimeline("Reset") { timeline in
            for id in clipIDs {
                timeline.updateClip(id) { clip in
                    for target in targets {
                        if let value = identity.animatedValue(target) { clip.setAnimatedValue(value, for: target) }
                    }
                    if blendMode { clip.blendMode = .normal }
                }
            }
        }
    }

    /// Pastes copied effect instances onto the selected clips of their kind.
    public func pasteEffects(_ effects: [EffectInstance]) {
        guard let timeline, !effects.isEmpty else { return }
        let ids = session.selectedClipIDs
        session.editTimeline("Paste Effects") { timeline in
            for id in ids {
                guard let kind = timeline.locate(id)?.address.kind else { continue }
                for effect in effects {
                    let effectKind = EffectCatalog.descriptor(for: effect.typeID)?.kind ?? .video
                    guard (effectKind == .video) == (kind == .video) else { continue }
                    var copy = effect
                    copy.id = UUID()
                    timeline.updateClip(id) { $0.effects.append(copy) }
                }
            }
        }
        _ = timeline
    }
}
