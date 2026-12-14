// OWNER: W1 (Core)
import Foundation

/// A timeline read from an interchange file (FCP 7 XML or an EDL).
public struct InterchangeImport: Sendable {
    public var timeline: Timeline
    /// Assets the file refers to that weren't among the assets given: offline stand-ins (with the file's
    /// path and name) for the caller to add to the project and relink.
    public var newAssets: [MediaAsset]
    /// Things the file held that Kinema read approximately or skipped, as plain sentences.
    public var warnings: [String]
}

/// Matches media named in an interchange file to project assets: by file URL, then by file name, then by
/// clip or reel name; anything unmatched becomes an offline stand-in asset.
struct InterchangeAssetResolver {
    private var byURL: [String: MediaAsset] = [:]
    private var byFileName: [String: MediaAsset] = [:]
    private var byName: [String: MediaAsset] = [:]
    private(set) var created: [MediaAsset] = []

    init(assets: [MediaAsset]) {
        for asset in assets {
            byURL[Self.key(asset.url)] = byURL[Self.key(asset.url)] ?? asset
            byFileName[asset.url.lastPathComponent.lowercased()] = byFileName[asset.url.lastPathComponent.lowercased()] ?? asset
            byName[asset.name.lowercased()] = byName[asset.name.lowercased()] ?? asset
            let stem = (asset.name as NSString).deletingPathExtension.lowercased()
            byName[stem] = byName[stem] ?? asset
        }
    }

    static func key(_ url: URL) -> String { url.standardizedFileURL.absoluteString.lowercased() }

    /// The asset for this reference, creating an offline stand-in when nothing matches.
    mutating func resolve(name: String, url: URL?, reel: String? = nil, kind: MediaKind, info: MediaInfo) -> MediaAsset {
        if let url {
            if let asset = byURL[Self.key(url)] { return asset }
            if let asset = byFileName[url.lastPathComponent.lowercased()] { return asset }
        }
        for candidate in [name, reel].compactMap({ $0?.lowercased() }) where !candidate.isEmpty {
            if let asset = byName[candidate] ?? byName[(candidate as NSString).deletingPathExtension] { return asset }
        }
        let fileURL = url ?? URL(fileURLWithPath: "/" + (name.isEmpty ? (reel ?? "Offline") : name))
        let asset = MediaAsset(name: name.isEmpty ? (reel ?? fileURL.lastPathComponent) : name, url: fileURL, kind: kind, info: info)
        if let url { byURL[Self.key(url)] = asset }
        byName[asset.name.lowercased()] = asset
        if let reel { byName[reel.lowercased()] = asset }
        created.append(asset)
        return asset
    }
}

extension FrameRate {
    /// Whole frames from a time on this rate's grid (rounded to the nearest frame).
    func frames(_ time: MediaTime) -> Int { frameIndex(at: round(time)) }
}

extension String {
    /// The text with XML's five special characters escaped.
    var xmlEscaped: String {
        var result = ""
        result.reserveCapacity(count)
        for character in self {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            default: result.append(character)
            }
        }
        return result
    }
}
