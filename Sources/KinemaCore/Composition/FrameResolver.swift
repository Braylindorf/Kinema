// OWNER: W1 (Core)
import Foundation

/// Resolves frames of one project, with its asset and timeline lookups built once. The engine keeps one
/// per project value and calls `composition(timeline:time:)` for every frame it plays or exports; the
/// result is identical to `FrameComposition(timeline:project:time:)`.
///
/// Cost per frame: a binary search per track for the clip and the transition under the playhead, then
/// the layer's keyframes and effects at its source time. It never walks a track's clips.
public struct FrameResolver: Sendable {
    let lookup: Lookup

    public init(project: Project) {
        lookup = Lookup(project: project, indexed: true)
    }

    public var project: Project { lookup.project }

    /// What `timeline` shows at `time` (see `FrameComposition.init(timeline:project:time:maxNesting:)`).
    public func composition(timeline: Timeline, time: MediaTime, maxNesting: Int = 8) -> FrameComposition {
        lookup.composition(timeline: timeline, time: time, maxNesting: maxNesting)
    }

    /// The same for a timeline of the project, by id.
    public func composition(timelineID: UUID, time: MediaTime, maxNesting: Int = 8) -> FrameComposition? {
        lookup.timeline(timelineID).map { lookup.composition(timeline: $0, time: time, maxNesting: maxNesting) }
    }

    struct Lookup: Sendable {
        let project: Project
        let assets: [UUID: MediaAsset]?
        let timelines: [UUID: Timeline]?

        init(project: Project, indexed: Bool) {
            self.project = project
            if indexed {
                var assets: [UUID: MediaAsset] = [:]
                assets.reserveCapacity(project.assets.count)
                for asset in project.assets where assets[asset.id] == nil { assets[asset.id] = asset }
                var timelines: [UUID: Timeline] = [:]
                for timeline in project.timelines where timelines[timeline.id] == nil { timelines[timeline.id] = timeline }
                self.assets = assets
                self.timelines = timelines
            } else {
                assets = nil
                timelines = nil
            }
        }

        /// Lookups that search the project's arrays: no set-up cost, for one-off frames.
        static func linear(_ project: Project) -> Lookup { Lookup(project: project, indexed: false) }

        func asset(_ id: UUID) -> MediaAsset? {
            if let assets { return assets[id] }
            return project.asset(id)
        }

        func timeline(_ id: UUID) -> Timeline? {
            if let timelines { return timelines[id] }
            return project.timeline(id)
        }

        func composition(timeline: Timeline, time: MediaTime, maxNesting: Int) -> FrameComposition {
            var visiting: [UUID] = [timeline.id]
            return composition(timeline: timeline, time: time, depth: maxNesting, visiting: &visiting)
        }

        private func composition(timeline: Timeline, time: MediaTime, depth: Int, visiting: inout [UUID]) -> FrameComposition {
            var result = FrameComposition(time: time, size: timeline.settings.size)
            result.items.reserveCapacity(timeline.videoTracks.count)
            for track in timeline.videoTracks where track.isEnabled && !track.clips.isEmpty {
                if let transition = track.transition(at: time) {
                    let from = track.clipIndex(endingAt: transition.cut).map { track.clips[$0] }
                    let to = track.clipIndex(startingAt: transition.cut).map { track.clips[$0] }
                    let fromLayer = from.flatMap { $0.isEnabled ? layer(for: $0, at: time, in: timeline, depth: depth, visiting: &visiting) : nil }
                    let toLayer = to.flatMap { $0.isEnabled ? layer(for: $0, at: time, in: timeline, depth: depth, visiting: &visiting) : nil }
                    if fromLayer != nil || toLayer != nil {
                        let span = Double(transition.range.duration.ticks)
                        let progress = span > 0 ? Double((time - transition.range.start).ticks) / span : 1
                        result.items.append(.transition(CompositionTransition(
                            transitionID: transition.id, typeID: transition.typeID, progress: min(max(progress, 0), 1),
                            params: transition.params, from: fromLayer, to: toLayer)))
                    }
                    continue
                }
                guard let clip = track.clip(at: time), clip.isEnabled,
                      let layer = layer(for: clip, at: time, in: timeline, depth: depth, visiting: &visiting) else { continue }
                result.items.append(.layer(layer))
            }
            return result
        }

        /// The layer `clip` contributes at timeline time `time` (which may lie in the clip's handles).
        func layer(for clip: Clip, at time: MediaTime, in timeline: Timeline, depth: Int, visiting: inout [UUID]) -> CompositionLayer? {
            let sourceTime = clip.pictureSourceTime(at: time)
            let source: LayerSource
            let sourceSize: PixelSize
            switch clip.content {
            case .media(let assetID):
                guard let asset = asset(assetID), let video = asset.info.video else { return nil }
                var request = sourceTime
                if asset.kind == .image { request = .zero }
                else if FrameRate.common.contains(video.frameRate) {
                    // The start of the source frame that holds this time: the frame the decoder returns, and
                    // one cache key for every timeline frame that shows it (slow motion, holds).
                    request = video.frameRate.floor(request)
                }
                source = .media(MediaFrameRequest(assetID: assetID, time: request))
                sourceSize = video.displaySize
            case .title(let document):
                source = .title(document)
                sourceSize = timeline.settings.size
            case .solid(let color):
                source = .solid(color)
                sourceSize = timeline.settings.size
            case .adjustment:
                source = .adjustment
                sourceSize = timeline.settings.size
            case .nested(let timelineID):
                guard depth > 0, !visiting.contains(timelineID), let inner = self.timeline(timelineID) else { return nil }
                visiting.append(timelineID)
                let innerTime = inner.settings.frameRate.floor(max(sourceTime, .zero))
                let frame = composition(timeline: inner, time: innerTime, depth: depth - 1, visiting: &visiting)
                visiting.removeLast()
                source = .nested(frame)
                sourceSize = inner.settings.size
            }
            // Keyframes live in source time: evaluate at the same instant the picture comes from.
            let keyTime = clip.sourceTime(at: time)
            let t = clip.transform
            var geometry = LayerGeometry()
            if let p = t.position.value(at: keyTime).point { (geometry.positionX, geometry.positionY) = (p.x, p.y) }
            if let s = t.scale.value(at: keyTime).point { (geometry.scaleX, geometry.scaleY) = (s.x, s.y) }
            if let a = t.anchor.value(at: keyTime).point { (geometry.anchorX, geometry.anchorY) = (a.x, a.y) }
            geometry.rotation = t.rotation.value(at: keyTime).number ?? 0
            geometry.cropLeft = t.cropLeft.value(at: keyTime).number ?? 0
            geometry.cropTop = t.cropTop.value(at: keyTime).number ?? 0
            geometry.cropRight = t.cropRight.value(at: keyTime).number ?? 0
            geometry.cropBottom = t.cropBottom.value(at: keyTime).number ?? 0
            let opacity = min(max(t.opacity.value(at: keyTime).number ?? 1, 0), 1)
            var effects: [ResolvedEffect] = []
            if !clip.effects.isEmpty {
                effects.reserveCapacity(clip.effects.count)
                for effect in clip.effects where effect.isEnabled {
                    effects.append(ResolvedEffect(instanceID: effect.id, typeID: effect.typeID, params: effect.resolved(at: keyTime)))
                }
            }
            return CompositionLayer(clipID: clip.id, source: source, sourceSize: sourceSize, geometry: geometry,
                                    opacity: opacity, blendMode: clip.blendMode, effects: effects)
        }
    }
}

extension Clip {
    /// The source time of the picture shown at timeline time `time`, held inside the source's limits.
    ///
    /// A reversed clip shows the frame *before* `sourceTime(at:)`: at its first frame `sourceTime` is the
    /// latest source time, the end of the last frame it shows, so the picture comes from one tick earlier.
    /// Times in the handles beyond `sourceLimit` hold the first or last frame.
    public func pictureSourceTime(at time: MediaTime) -> MediaTime {
        var result = sourceTime(at: time)
        if frameHold == nil, isReversed { result -= MediaTime(ticks: 1) }
        if let limit = sourceLimit, !limit.isEmpty {
            result = min(max(result, limit.start), limit.end - MediaTime(ticks: 1))
        }
        return result
    }
}

extension Track {
    /// The transition whose range contains `time` (binary search; transitions never overlap).
    public func transition(at time: MediaTime) -> ClipTransition? {
        guard !transitions.isEmpty else { return nil }
        var low = 0
        var high = transitions.count
        while low < high {
            let mid = (low + high) / 2
            if transitions[mid].range.start <= time { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let candidate = transitions[low - 1]
        return candidate.range.contains(time) ? candidate : nil
    }
}

// MARK: - Offline media

/// A clip whose picture or sound can't be found.
public struct OfflineClip: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        /// The project has no asset with this id.
        case assetMissing(UUID)
        /// The asset is in the project but its file isn't where the project says (see `offlineClips(isAvailable:)`).
        case fileMissing(UUID)
        /// The nested timeline it plays isn't in the project.
        case nestedTimelineMissing(UUID)
        /// The nested timeline contains, directly or deeper, the timeline the clip is on.
        case nestingCycle(UUID)
    }

    public var timelineID: UUID
    public var address: TrackAddress
    public var clipID: UUID
    public var reason: Reason

    public init(timelineID: UUID, address: TrackAddress, clipID: UUID, reason: Reason) {
        self.timelineID = timelineID
        self.address = address
        self.clipID = clipID
        self.reason = reason
    }
}

extension Project {
    /// Every clip, on every timeline, that the resolver leaves out because what it plays is missing:
    /// for the UI's offline-media list and the Link Media dialog. `isAvailable` says whether an asset's
    /// file can be read (pass a file-existence check; the default trusts every asset).
    public func offlineClips(isAvailable: (MediaAsset) -> Bool = { _ in true }) -> [OfflineClip] {
        let lookup = FrameResolver.Lookup(project: self, indexed: true)
        var availability: [UUID: Bool] = [:]
        var result: [OfflineClip] = []
        for timeline in timelines {
            for address in timeline.trackAddresses {
                guard let track = timeline[address] else { continue }
                for clip in track.clips {
                    switch clip.content {
                    case .media(let assetID):
                        guard let asset = lookup.asset(assetID) else {
                            result.append(OfflineClip(timelineID: timeline.id, address: address, clipID: clip.id, reason: .assetMissing(assetID)))
                            continue
                        }
                        let available = availability[assetID] ?? isAvailable(asset)
                        availability[assetID] = available
                        if !available {
                            result.append(OfflineClip(timelineID: timeline.id, address: address, clipID: clip.id, reason: .fileMissing(assetID)))
                        }
                    case .nested(let inner):
                        if lookup.timeline(inner) == nil {
                            result.append(OfflineClip(timelineID: timeline.id, address: address, clipID: clip.id, reason: .nestedTimelineMissing(inner)))
                        } else if nestingReaches(timeline.id, from: inner, lookup: lookup) {
                            result.append(OfflineClip(timelineID: timeline.id, address: address, clipID: clip.id, reason: .nestingCycle(inner)))
                        }
                    case .title, .solid, .adjustment:
                        break
                    }
                }
            }
        }
        return result
    }

    /// The assets whose files `fileExists` can't find (by default, on this Mac's file system).
    public func missingAssets(fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [MediaAsset] {
        assets.filter { $0.url.isFileURL && !fileExists($0.url) }
    }

    /// True when timeline `target` is `start` or is nested, at any depth, inside it.
    func nestingReaches(_ target: UUID, from start: UUID, lookup: FrameResolver.Lookup) -> Bool {
        var stack = [start]
        var seen = Set<UUID>()
        while let id = stack.popLast() {
            if id == target { return true }
            guard seen.insert(id).inserted, let timeline = lookup.timeline(id) else { continue }
            for clip in timeline.allClips { if case .nested(let inner) = clip.content { stack.append(inner) } }
        }
        return false
    }
}
