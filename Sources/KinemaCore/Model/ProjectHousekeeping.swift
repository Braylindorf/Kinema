// OWNER: W1 (Core)
import Foundation

/// One broken rule in a project. `Project.validate()` returns them all.
public enum ProjectIssue: Hashable, Sendable, CustomStringConvertible {
    case duplicateAssetID(UUID)
    case duplicateBinID(UUID)
    case duplicateTimelineID(UUID)
    /// A bin whose parent isn't in the project.
    case binParentMissing(UUID)
    /// A bin that is (through its parents) inside itself.
    case binCycle(UUID)
    /// An asset filed in a bin that isn't in the project.
    case assetBinMissing(UUID)
    /// A clip that plays something the project doesn't have (see `Project.offlineClips`).
    case offline(OfflineClip)
    /// A broken rule inside a timeline.
    case timeline(UUID, TimelineIssue)
    /// The file was saved by a newer version of Kinema.
    case newerFormat(Int)

    public var description: String {
        switch self {
        case .duplicateAssetID(let id): "asset id \(id) is used twice"
        case .duplicateBinID(let id): "bin id \(id) is used twice"
        case .duplicateTimelineID(let id): "sequence id \(id) is used twice"
        case .binParentMissing(let id): "bin \(id) is in a bin that doesn't exist"
        case .binCycle(let id): "bin \(id) is inside itself"
        case .assetBinMissing(let id): "asset \(id) is in a bin that doesn't exist"
        case .offline(let clip): "clip \(clip.clipID) is offline (\(clip.reason))"
        case .timeline(let id, let issue): "sequence \(id): \(issue)"
        case .newerFormat(let version): "saved by a newer version (format \(version))"
        }
    }
}

extension Project {
    // MARK: Validation

    /// Every broken rule in the project and its timelines, or an empty list when it is valid.
    public func validate() -> [ProjectIssue] {
        var issues: [ProjectIssue] = []
        if formatVersion > Self.currentFormatVersion { issues.append(.newerFormat(formatVersion)) }
        var assetIDs = Set<UUID>()
        for asset in assets where !assetIDs.insert(asset.id).inserted { issues.append(.duplicateAssetID(asset.id)) }
        var binIDs = Set<UUID>()
        for bin in bins where !binIDs.insert(bin.id).inserted { issues.append(.duplicateBinID(bin.id)) }
        var timelineIDs = Set<UUID>()
        for timeline in timelines where !timelineIDs.insert(timeline.id).inserted { issues.append(.duplicateTimelineID(timeline.id)) }
        let parents = Dictionary(bins.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
        for bin in bins {
            if let parent = bin.parentID, !binIDs.contains(parent) { issues.append(.binParentMissing(bin.id)) }
            var seen: Set<UUID> = [bin.id]
            var cursor = bin.parentID
            while let current = cursor {
                if !seen.insert(current).inserted { issues.append(.binCycle(bin.id)); break }
                cursor = parents[current] ?? nil
            }
        }
        for asset in assets { if let bin = asset.binID, !binIDs.contains(bin) { issues.append(.assetBinMissing(asset.id)) } }
        for clip in offlineClips() { issues.append(.offline(clip)) }
        for timeline in timelines { for issue in timeline.validate() { issues.append(.timeline(timeline.id, issue)) } }
        return issues
    }

    // MARK: Bins

    /// Adds a bin inside `parentID` (nil = the top level) and returns its id.
    @discardableResult
    public mutating func addBin(named name: String, in parentID: UUID? = nil) -> UUID {
        let bin = Bin(name: name, parentID: parentID.flatMap { id in bins.contains { $0.id == id } ? id : nil })
        bins.append(bin)
        return bin.id
    }

    public mutating func renameBin(_ id: UUID, to name: String) {
        guard let index = bins.firstIndex(where: { $0.id == id }) else { return }
        bins[index].name = name
    }

    /// Files assets in a bin (nil = the top level).
    public mutating func moveAssets(_ assetIDs: Set<UUID>, toBin binID: UUID?) {
        guard binID.map({ id in bins.contains { $0.id == id } }) ?? true else { return }
        for index in assets.indices where assetIDs.contains(assets[index].id) { assets[index].binID = binID }
    }

    /// Moves a bin into another (nil = the top level). Refuses (returns false) to put a bin inside itself
    /// or one of its own descendants.
    @discardableResult
    public mutating func moveBin(_ id: UUID, into parentID: UUID?) -> Bool {
        guard let index = bins.firstIndex(where: { $0.id == id }) else { return false }
        if let parentID {
            guard bins.contains(where: { $0.id == parentID }), parentID != id, !descendantBinIDs(of: id).contains(parentID) else { return false }
        }
        bins[index].parentID = parentID
        return true
    }

    /// Every bin inside `id`, at any depth (not including `id`).
    public func descendantBinIDs(of id: UUID) -> Set<UUID> {
        var children: [UUID: [UUID]] = [:]
        for bin in bins { if let parent = bin.parentID { children[parent, default: []].append(bin.id) } }
        var result = Set<UUID>()
        var stack = children[id] ?? []
        while let next = stack.popLast() {
            guard result.insert(next).inserted else { continue }
            stack += children[next] ?? []
        }
        return result
    }

    /// The assets filed in `id` or any bin inside it.
    public func assetIDs(inBin id: UUID) -> Set<UUID> {
        let binIDs = descendantBinIDs(of: id).union([id])
        return Set(assets.filter { $0.binID.map(binIDs.contains) ?? false }.map(\.id))
    }

    /// Deletes a bin with everything in it: the bins inside it and their assets, and every clip of those
    /// assets on every timeline (lifted, not rippled). Returns the ids of the assets removed.
    @discardableResult
    public mutating func deleteBin(_ id: UUID) -> Set<UUID> {
        guard bins.contains(where: { $0.id == id }) else { return [] }
        let removedBins = descendantBinIDs(of: id).union([id])
        let removedAssets = assetIDs(inBin: id)
        removeAssets(removedAssets)
        bins.removeAll { removedBins.contains($0.id) }
        return removedAssets
    }

    // MARK: Assets

    /// Assets that no clip on any timeline uses (Remove Unused).
    public func unusedAssetIDs() -> Set<UUID> {
        var used = Set<UUID>()
        for timeline in timelines { for clip in timeline.allClips { if let id = clip.assetID { used.insert(id) } } }
        return Set(assets.map(\.id)).subtracting(used)
    }

    /// Removes assets from the project, and their clips from every timeline (lifted, not rippled).
    public mutating func removeAssets(_ assetIDs: Set<UUID>) {
        guard !assetIDs.isEmpty else { return }
        assets.removeAll { assetIDs.contains($0.id) }
        for index in timelines.indices {
            let doomed = Set(timelines[index].allClips.filter { $0.assetID.map(assetIDs.contains) ?? false }.map(\.id))
            if !doomed.isEmpty { timelines[index].remove(doomed, ripple: false) }
        }
    }

    /// Relink: points an asset at a new file, keeping its id so every clip keeps working. Pass the new
    /// file's `info` when it was read; clips' source limits follow its length (a clip reaching past a
    /// shorter file stays as it is and holds its last frame).
    @discardableResult
    public mutating func relink(_ assetID: UUID, to url: URL, info: MediaInfo? = nil, bookmark: Data? = nil) -> Bool {
        guard let index = assets.firstIndex(where: { $0.id == assetID }) else { return false }
        assets[index].url = url
        assets[index].bookmark = bookmark
        if let info { assets[index].info = info }
        let limit = assets[index].sourceLimit
        for timelineIndex in timelines.indices {
            for address in timelines[timelineIndex].trackAddresses {
                timelines[timelineIndex].mutateTrack(address) { track in
                    for clipIndex in track.clips.indices where track.clips[clipIndex].assetID == assetID {
                        track.clips[clipIndex].sourceLimit = limit
                    }
                }
            }
        }
        return true
    }

    /// Merges assets that refer to the same file (imported twice) into the first of them, pointing their
    /// clips at it. Returns removed id → kept id.
    @discardableResult
    public mutating func consolidateDuplicates() -> [UUID: UUID] {
        var keeper: [String: UUID] = [:]
        var replaced: [UUID: UUID] = [:]
        for asset in assets {
            let key = asset.url.standardizedFileURL.resolvingSymlinksInPath().absoluteString
            if let kept = keeper[key] { replaced[asset.id] = kept } else { keeper[key] = asset.id }
        }
        guard !replaced.isEmpty else { return [:] }
        for index in timelines.indices {
            for address in timelines[index].trackAddresses {
                timelines[index].mutateTrack(address) { track in
                    for clipIndex in track.clips.indices {
                        if let id = track.clips[clipIndex].assetID, let kept = replaced[id] { track.clips[clipIndex].content = .media(assetID: kept) }
                    }
                }
            }
        }
        assets.removeAll { replaced[$0.id] != nil }
        return replaced
    }
}
