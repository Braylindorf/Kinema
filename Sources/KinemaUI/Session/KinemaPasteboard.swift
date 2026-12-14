// OWNER: App workstream (A1). The app's one pasteboard vocabulary: what the project panel, the source
// monitor, the inspector and the effects browser put on a drag pasteboard, what the timeline, the monitors
// and the inspector accept, and copied timeline clips on the clipboard. Each dragged thing is one
// pasteboard item carrying one of these types; a drag of several assets has several items. Read them back
// with the helpers below (`contents(of:)` for a drop) rather than parsing the data yourself.
import AppKit
import Foundation
import KinemaCore

nonisolated public enum KinemaPasteboard {
    /// An asset from the project panel or the source monitor. Data: `AssetDrag` as JSON.
    public static let asset = NSPasteboard.PasteboardType("com.bsuite.kinema.asset")
    /// A sequence from the project panel. Data: the timeline id as a UUID string.
    public static let sequence = NSPasteboard.PasteboardType("com.bsuite.kinema.sequence")
    /// A video or audio effect from the effects browser. Data: the `EffectDescriptor.id` as UTF-8.
    public static let effect = NSPasteboard.PasteboardType("com.bsuite.kinema.effect")
    /// A video or audio transition from the effects browser. Data: the `TransitionDescriptor.id` as UTF-8.
    public static let transition = NSPasteboard.PasteboardType("com.bsuite.kinema.transition")
    /// A saved effect preset from the effects browser. Data: the preset id as a UUID string.
    public static let effectPreset = NSPasteboard.PasteboardType("com.bsuite.kinema.effect-preset")

    /// Copied timeline clips: Core's `TimelineClipboard` as JSON (the clipboard, not drags).
    public static let clips = NSPasteboard.PasteboardType("com.bsuite.kinema.timeline-clips")

    /// Every type the app's panels drag, for `registerForDraggedTypes`.
    public static let allTypes: [NSPasteboard.PasteboardType] = [asset, sequence, effect, transition, effectPreset]

    /// Everything a drag carries, read once per drop.
    public struct Contents: Hashable, Sendable {
        public var assets: [AssetDrag] = []
        public var sequences: [UUID] = []
        public var effects: [String] = []
        public var transitions: [String] = []
        public var effectPresets: [UUID] = []
        /// Files from the Finder.
        public var files: [URL] = []

        public init(assets: [AssetDrag] = [], sequences: [UUID] = [], effects: [String] = [], transitions: [String] = [],
                    effectPresets: [UUID] = [], files: [URL] = []) {
            self.assets = assets
            self.sequences = sequences
            self.effects = effects
            self.transitions = transitions
            self.effectPresets = effectPresets
            self.files = files
        }

        public var isEmpty: Bool { assets.isEmpty && sequences.isEmpty && effects.isEmpty && transitions.isEmpty && effectPresets.isEmpty && files.isEmpty }
        /// Things that become clips (assets and sequences).
        public var placesClips: Bool { !assets.isEmpty || !sequences.isEmpty }
        /// Things that apply to a clip (effects and presets).
        public var appliesToClip: Bool { !effects.isEmpty || !effectPresets.isEmpty }
    }

    /// What `pasteboard` carries.
    public static func contents(of pasteboard: NSPasteboard) -> Contents {
        Contents(assets: assets(on: pasteboard), sequences: sequences(on: pasteboard), effects: effects(on: pasteboard),
                 transitions: transitions(on: pasteboard), effectPresets: effectPresets(on: pasteboard),
                 files: pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
    }

    /// Puts `contents` on `pasteboard` as separate items (tests and the self-test build drops this way).
    public static func write(_ contents: Contents, to pasteboard: NSPasteboard) {
        var items: [NSPasteboardItem] = contents.assets.map { item(for: $0) }
        items += contents.sequences.map { item(sequence: $0) }
        items += contents.effects.map { item(effect: $0) }
        items += contents.transitions.map { item(transition: $0) }
        items += contents.effectPresets.map { item(effectPreset: $0) }
        pasteboard.clearContents()
        pasteboard.writeObjects(items + contents.files.map { $0 as NSURL })
    }

    // MARK: Copied clips

    /// Puts copied clips on `pasteboard`, replacing what was there.
    @MainActor public static func write(_ clips: TimelineClipboard, to pasteboard: NSPasteboard) {
        guard let data = try? JSONEncoder().encode(clips) else { return }
        pasteboard.declareTypes([Self.clips], owner: nil)
        pasteboard.setData(data, forType: Self.clips)
    }

    /// The copied clips on `pasteboard`, if that's what it holds.
    @MainActor public static func clips(on pasteboard: NSPasteboard) -> TimelineClipboard? {
        guard let data = pasteboard.data(forType: Self.clips) else { return nil }
        return try? JSONDecoder().decode(TimelineClipboard.self, from: data)
    }

    /// One dragged asset. The source monitor's "drag video only" and "drag audio only" handles clear one
    /// of the flags; a drag from the project panel carries both.
    public struct AssetDrag: Codable, Hashable, Sendable {
        public var assetID: UUID
        public var includesVideo: Bool
        public var includesAudio: Bool

        public init(assetID: UUID, includesVideo: Bool = true, includesAudio: Bool = true) {
            self.assetID = assetID
            self.includesVideo = includesVideo
            self.includesAudio = includesAudio
        }
    }

    // MARK: Writing

    public static func item(for drag: AssetDrag) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(drag) { item.setData(data, forType: asset) }
        return item
    }

    public static func item(sequence id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: sequence)
        return item
    }

    public static func item(effect id: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id, forType: effect)
        return item
    }

    public static func item(transition id: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id, forType: transition)
        return item
    }

    public static func item(effectPreset id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: effectPreset)
        return item
    }

    /// An item provider for SwiftUI's `onDrag`, carrying `type` with `data`.
    public static func itemProvider(_ type: NSPasteboard.PasteboardType, data: Data) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.rawValue, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    // MARK: Reading

    /// The assets on `pasteboard`, in drag order.
    public static func assets(on pasteboard: NSPasteboard) -> [AssetDrag] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.data(forType: asset).flatMap { try? JSONDecoder().decode(AssetDrag.self, from: $0) }
        }
    }

    public static func sequences(on pasteboard: NSPasteboard) -> [UUID] {
        (pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: sequence).flatMap(UUID.init(uuidString:)) }
    }

    public static func effects(on pasteboard: NSPasteboard) -> [String] {
        (pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: effect) }
    }

    public static func transitions(on pasteboard: NSPasteboard) -> [String] {
        (pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: transition) }
    }

    public static func effectPresets(on pasteboard: NSPasteboard) -> [UUID] {
        (pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: effectPreset).flatMap(UUID.init(uuidString:)) }
    }
}
