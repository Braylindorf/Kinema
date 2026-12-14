// OWNER: App workstream (W7). The project panel's rows as a pure model: the bin tree, sorting by any column,
// search, and the text each column shows. The list and grid views draw from this; tests check it.
import Foundation
import KinemaCore

/// One row of the project panel.
nonisolated public enum ProjectItem: Hashable, Sendable {
    case bin(UUID)
    case asset(UUID)
    case sequence(UUID)
}

/// The project panel's columns.
nonisolated public enum ProjectColumn: String, CaseIterable, Sendable {
    case name, duration, frameRate, size, codec, audio, label

    public var title: String {
        switch self {
        case .name: "Name"
        case .duration: "Duration"
        case .frameRate: "Frame Rate"
        case .size: "Size"
        case .codec: "Codec"
        case .audio: "Audio"
        case .label: "Label"
        }
    }
}

nonisolated public struct ProjectTree: Sendable {
    public var assets: [UUID: MediaAsset]
    public var bins: [UUID: Bin]
    public var sequences: [UUID: SequenceSummary]
    public var offline: Set<UUID>
    public var sortColumn: ProjectColumn
    public var ascending: Bool
    public var search: String

    public init(assets: [MediaAsset], bins: [Bin], sequences: [SequenceSummary], offline: Set<UUID> = [],
                sortColumn: ProjectColumn = .name, ascending: Bool = true, search: String = "") {
        self.assets = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.bins = Dictionary(bins.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.sequences = Dictionary(sequences.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.offline = offline
        self.sortColumn = sortColumn
        self.ascending = ascending
        self.search = search.trimmingCharacters(in: .whitespaces)
    }

    public var isSearching: Bool { !search.isEmpty }

    /// The rows inside `bin` (nil = the top level): bins first, then everything else, each sorted. While
    /// searching, the top level lists every match from every bin and bins have no children.
    public func children(of bin: UUID?) -> [ProjectItem] {
        if isSearching {
            guard bin == nil else { return [] }
            var results = assets.values.filter { matches($0.name) }.map { ProjectItem.asset($0.id) }
            results += sequences.values.filter { matches($0.name) }.map { ProjectItem.sequence($0.id) }
            results += bins.values.filter { matches($0.name) }.map { ProjectItem.bin($0.id) }
            return sorted(results)
        }
        let childBins = self.bins.values.filter { $0.parentID == bin }.map { ProjectItem.bin($0.id) }
        var items = assets.values.filter { $0.binID == bin }.map { ProjectItem.asset($0.id) }
        if bin == nil { items += sequences.keys.map { ProjectItem.sequence($0) } }
        return sorted(childBins) + sorted(items)
    }

    public func matches(_ name: String) -> Bool {
        name.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    public func name(of item: ProjectItem) -> String {
        switch item {
        case .bin(let id): bins[id]?.name ?? ""
        case .asset(let id): assets[id]?.name ?? ""
        case .sequence(let id): sequences[id]?.name ?? ""
        }
    }

    // MARK: Sorting

    func sorted(_ items: [ProjectItem]) -> [ProjectItem] {
        items.sorted { a, b in
            let order = compare(a, b)
            if order == .orderedSame { return name(of: a).localizedStandardCompare(name(of: b)) == .orderedAscending }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    private func compare(_ a: ProjectItem, _ b: ProjectItem) -> ComparisonResult {
        switch sortColumn {
        case .name: return name(of: a).localizedStandardCompare(name(of: b))
        case .duration: return number(durationTicks(a), durationTicks(b))
        case .frameRate: return number(frameRate(a) ?? 0, frameRate(b) ?? 0)
        case .size: return number(pixels(a), pixels(b))
        default: return text(for: a, column: sortColumn).localizedStandardCompare(text(for: b, column: sortColumn))
        }
    }

    private func number<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult { a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame }

    private func durationTicks(_ item: ProjectItem) -> Int64 {
        switch item {
        case .asset(let id): assets[id]?.info.duration.ticks ?? 0
        case .sequence(let id): sequences[id]?.duration.ticks ?? 0
        case .bin: -1
        }
    }

    private func frameRate(_ item: ProjectItem) -> Double? {
        switch item {
        case .asset(let id): assets[id]?.info.video?.frameRate.fps
        case .sequence(let id): sequences[id]?.settings.frameRate.fps
        case .bin: nil
        }
    }

    private func pixels(_ item: ProjectItem) -> Int {
        switch item {
        case .asset(let id): assets[id]?.info.video.map { $0.displaySize.width * $0.displaySize.height } ?? 0
        case .sequence(let id): sequences[id].map { $0.settings.size.width * $0.settings.size.height } ?? 0
        case .bin: -1
        }
    }

    // MARK: Column text

    /// What `column` shows for `item`.
    public func text(for item: ProjectItem, column: ProjectColumn) -> String {
        switch item {
        case .bin(let id):
            guard column == .name else { return "" }
            return bins[id]?.name ?? ""
        case .sequence(let id):
            guard let s = sequences[id] else { return "" }
            switch column {
            case .name: return s.name
            case .duration: return Timecode.string(for: s.duration, rate: s.settings.frameRate)
            case .frameRate: return s.settings.frameRate.uiLabel
            case .size: return s.settings.size.uiLabel
            case .codec: return "Sequence"
            case .audio: return Self.audioText(rate: s.settings.audioSampleRate, channels: s.settings.audioChannelCount)
            case .label: return ""
            }
        case .asset(let id):
            guard let asset = assets[id] else { return "" }
            switch column {
            case .name: return asset.name
            case .duration:
                guard asset.kind != .image else { return "Still" }
                let rate = asset.info.video?.frameRate ?? .fps30
                return Timecode.string(for: asset.info.duration, rate: rate)
            case .frameRate: return asset.kind == .video ? asset.info.video?.frameRate.uiLabel ?? "" : ""
            case .size: return asset.info.video?.displaySize.uiLabel ?? ""
            case .codec:
                if offline.contains(id) { return "Offline" }
                if asset.kind == .image { return "Still image" }
                return Self.codecName(asset.info.video?.codec ?? asset.info.audio?.codec ?? "")
            case .audio: return asset.info.audio.map { Self.audioText(rate: $0.sampleRate, channels: $0.channelCount) } ?? ""
            case .label: return asset.label?.rawValue.capitalized ?? ""
            }
        }
    }

    static func audioText(rate: Double, channels: Int) -> String {
        let khz = rate / 1000
        let rateText = khz.rounded() == khz ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz)
        let layout = channels == 1 ? "Mono" : channels == 2 ? "Stereo" : "\(channels) ch"
        return "\(rateText) \(layout)"
    }

    /// Readable names for the four-character codes people meet.
    public static func codecName(_ code: String) -> String {
        switch code.trimmingCharacters(in: .whitespaces) {
        case "avc1", "avc3": "H.264"
        case "hvc1", "hev1": "HEVC"
        case "apcn": "ProRes 422"
        case "apch": "ProRes 422 HQ"
        case "apcs": "ProRes 422 LT"
        case "apco": "ProRes 422 Proxy"
        case "ap4h": "ProRes 4444"
        case "ap4x": "ProRes 4444 XQ"
        case "aac", "mp4a": "AAC"
        case "lpcm": "PCM"
        case "jpeg": "Photo JPEG"
        default: code
        }
    }
}
