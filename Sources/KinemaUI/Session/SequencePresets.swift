// OWNER: App workstream (W7). The New Sequence dialog's presets.
import Foundation
import KinemaCore

nonisolated public struct SequencePreset: Identifiable, Hashable, Sendable {
    public var id: String
    public var group: String
    public var name: String
    public var settings: TimelineSettings

    public init(id: String, group: String, name: String, settings: TimelineSettings) {
        self.id = id
        self.group = group
        self.name = name
        self.settings = settings
    }

    public static let all: [SequencePreset] = {
        var presets: [SequencePreset] = []
        let rates: [(FrameRate, String)] = [(.fps23_976, "23.976"), (.fps24, "24"), (.fps25, "25"), (.fps29_97, "29.97"),
                                            (.fps30, "30"), (.fps50, "50"), (.fps59_94, "59.94"), (.fps60, "60")]
        let sizes: [(String, String, PixelSize)] = [
            ("uhd", "UHD 4K", .uhd4K), ("hd1080", "HD 1080p", .hd1080), ("hd720", "HD 720p", PixelSize(width: 1280, height: 720)),
        ]
        for (key, group, size) in sizes {
            for (rate, label) in rates {
                presets.append(SequencePreset(id: "\(key).\(label)", group: group, name: "\(group) \(label)",
                                              settings: TimelineSettings(size: size, frameRate: rate)))
            }
        }
        presets.append(SequencePreset(id: "vertical.1080.30", group: "Social", name: "Vertical 1080 × 1920 30",
                                      settings: TimelineSettings(size: PixelSize(width: 1080, height: 1920), frameRate: .fps30)))
        presets.append(SequencePreset(id: "square.1080.30", group: "Social", name: "Square 1080 × 1080 30",
                                      settings: TimelineSettings(size: PixelSize(width: 1080, height: 1080), frameRate: .fps30)))
        return presets
    }()

    public static let defaultID = "hd1080.29.97"
    public static func preset(_ id: String) -> SequencePreset? { all.first { $0.id == id } }

    /// The preset whose settings equal `settings`, if any.
    public static func matching(_ settings: TimelineSettings) -> SequencePreset? { all.first { $0.settings == settings } }

    public static let audioRates: [Double] = [44_100, 48_000, 96_000]
}
