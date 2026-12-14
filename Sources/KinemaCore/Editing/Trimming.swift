// OWNER: W1 (Core)
import Foundation

/// One edge of one clip: what a trim selects. A multi-edit trim takes several.
public struct EditPoint: Hashable, Sendable {
    public var clipID: UUID
    public var edge: TrimEdge

    public init(_ clipID: UUID, _ edge: TrimEdge) {
        self.clipID = clipID
        self.edge = edge
    }
}

extension Timeline {
    // MARK: Public API

    /// Trims one edge to `time`, and with `linked` the same edge of every clip linked to it by the same
    /// amount, keeping picture and sound in sync. Returns the time the edge reached (see `trim(_:edge:to:mode:)`).
    @discardableResult
    public mutating func trim(_ clipID: UUID, edge: TrimEdge, to time: MediaTime, mode: TrimMode, linked: Bool) -> MediaTime {
        guard let found = locate(clipID), isEditable(found.address), let clip = self[found.address]?.clips[found.index] else { return time }
        let origin = edge == .head ? clip.start : clip.end
        let applied = trim([EditPoint(clipID, edge)], by: time - origin, mode: mode, linked: linked)
        return origin + applied
    }

    /// A multi-edit trim: moves every edit point by the same `delta` in the given mode and returns the
    /// delta actually applied, which is the most that *every* point can take (the first one to reach
    /// a neighbour, the end of its source, its one-frame minimum or a sync-locked track's clip stops them
    /// all). With `linked`, each point's linked partners are trimmed at the same edge too.
    ///
    /// - `.normal`: each edge moves alone, stopping at its neighbour (unless that neighbour's facing
    ///   edge is selected too).
    /// - `.ripple`: each edge moves and everything after it on its track shifts to keep the gap
    ///   unchanged; a head ripple keeps the clip's start where it is and moves its end. Sync-locked
    ///   tracks without a selected point shift after the earliest point (see Ripple.swift).
    /// - `.roll`: the cut between the clip and its adjacent neighbour moves; one grows as the other
    ///   shrinks. A point with no adjacent neighbour trims normally.
    ///
    /// Source limits are rounded inward to whole frames so edges stay on the frame grid.
    @discardableResult
    public mutating func trim(_ points: [EditPoint], by delta: MediaTime, mode: TrimMode, linked: Bool = false) -> MediaTime {
        performEdit { timeline, journal in timeline.applyTrim(points, by: delta, mode: mode, linked: linked, journal: &journal) }
    }

    // MARK: Engine

    struct TrimTarget {
        var address: TrackAddress
        var index: Int
        var clip: Clip
        var edge: TrimEdge
    }

    func frameCeil(_ time: MediaTime) -> MediaTime {
        guard abs(time.ticks) < Int64.max / 8 else { return time }
        let rate = settings.frameRate
        let floor = rate.floor(time)
        return floor == time ? time : rate.time(ofFrame: rate.frameIndex(at: time) + 1)
    }

    func frameFloor(_ time: MediaTime) -> MediaTime {
        guard abs(time.ticks) < Int64.max / 8 else { return time }
        return settings.frameRate.floor(time)
    }

    func minimumDuration(of clip: Clip) -> MediaTime { min(settings.frameRate.frameDuration, clip.duration) }

    /// The points with their linked partners, located, on editable tracks, without repeats.
    func trimTargets(_ points: [EditPoint], linked: Bool) -> [TrimTarget] {
        var wanted: [EditPoint] = points
        if linked {
            let links = Set(points.compactMap { clip($0.clipID)?.linkID })
            if !links.isEmpty {
                var edgesByLink: [UUID: Set<TrimEdge>] = [:]
                for point in points { if let link = clip(point.clipID)?.linkID { edgesByLink[link, default: []].insert(point.edge) } }
                forEachClipIdentity { _, _, id, link, _ in
                    guard let link, let edges = edgesByLink[link] else { return }
                    for edge in edges { wanted.append(EditPoint(id, edge)) }
                }
            }
        }
        var seen = Set<EditPoint>()
        var result: [TrimTarget] = []
        let index = wanted.count > 8 ? clipIndex() : nil
        for point in wanted where seen.insert(point).inserted {
            let located: (address: TrackAddress, index: Int)? = index != nil ? index![point.clipID] : locate(point.clipID)
            guard let found = located, isEditable(found.address),
                  let clip = self[found.address]?.clips[found.index] else { continue }
            result.append(TrimTarget(address: found.address, index: found.index, clip: clip, edge: point.edge))
        }
        return result
    }

    mutating func applyTrim(_ points: [EditPoint], by delta: MediaTime, mode: TrimMode, linked: Bool,
                            journal: inout EditJournal) -> MediaTime {
        let targets = trimTargets(points, linked: linked)
        guard !targets.isEmpty else { return .zero }
        switch mode {
        case .normal: return applyNormalTrim(targets, by: delta)
        case .ripple: return applyRippleTrim(targets, by: delta, journal: &journal)
        case .roll: return applyRollTrim(targets, by: delta)
        }
    }

    /// Clamps `delta` into every `[low, high]`, or returns zero when the bounds don't meet.
    static func clampDelta(_ delta: MediaTime, low: MediaTime, high: MediaTime) -> MediaTime {
        guard low <= high else { return .zero }
        return min(max(delta, low), high)
    }

    private mutating func applyNormalTrim(_ targets: [TrimTarget], by delta: MediaTime) -> MediaTime {
        let selected = Set(targets.map { EditPoint($0.clip.id, $0.edge) })
        var low = MediaTime(ticks: Int64.min / 4)
        var high = MediaTime(ticks: Int64.max / 4)
        for target in targets {
            guard let track = self[target.address] else { continue }
            let clip = target.clip
            let minimum = minimumDuration(of: clip)
            switch target.edge {
            case .head:
                var bound = max(frameCeil(clip.earliestStart), .zero)
                if target.index > 0 {
                    let previous = track.clips[target.index - 1]
                    if !selected.contains(EditPoint(previous.id, .tail)) { bound = max(bound, previous.end) }
                }
                low = max(low, min(bound - clip.start, .zero))
                high = min(high, max(clip.end - minimum - clip.start, .zero))
            case .tail:
                var bound = frameFloor(clip.latestEnd)
                if target.index + 1 < track.clips.count {
                    let next = track.clips[target.index + 1]
                    if !selected.contains(EditPoint(next.id, .head)) { bound = min(bound, next.start) }
                }
                high = min(high, max(bound - clip.end, .zero))
                low = max(low, min(clip.start + minimum - clip.end, .zero))
            }
        }
        let applied = Self.clampDelta(delta, low: low, high: high)
        guard applied.ticks != 0 else { return .zero }
        for target in targets {
            mutateTrack(target.address) { track in
                let clip = track.clips[target.index]
                track.clips[target.index] = target.edge == .head ? clip.withHead(at: clip.start + applied)
                                                                 : clip.withTail(at: clip.end + applied)
            }
        }
        return applied
    }

    private mutating func applyRippleTrim(_ targets: [TrimTarget], by delta: MediaTime, journal: inout EditJournal) -> MediaTime {
        var low = MediaTime(ticks: Int64.min / 4)
        var high = MediaTime(ticks: Int64.max / 4)
        for target in targets {
            let clip = target.clip
            let minimum = minimumDuration(of: clip)
            switch target.edge {
            case .tail:
                low = max(low, min(clip.start + minimum - clip.end, .zero))
                high = min(high, max(frameFloor(clip.latestEnd) - clip.end, .zero))
            case .head:
                // d > 0 trims the head in (the clip gets shorter); d < 0 reveals earlier source.
                low = max(low, min(frameCeil(clip.earliestStart) - clip.start, .zero))
                high = min(high, max(clip.duration - minimum, .zero))
            }
        }
        // The earliest ripple point drives the tracks that have no point of their own.
        let reference = targets.min { $0.clip.end < $1.clip.end }!
        let point = reference.clip.end
        let sign: Int64 = reference.edge == .tail ? 1 : -1
        let pointTracks = Set(targets.map(\.address))
        let others = rippleTracks(from: pointTracks).filter { !pointTracks.contains($0) }
        for address in others {
            guard let track = self[address] else { continue }
            let index = track.firstIndex(startingAtOrAfter: point)
            let lastEnd = index > 0 ? track.clips[index - 1].end : .zero
            let room = max(point - lastEnd, .zero)
            // The shift on this track is sign·d; closing (negative shift) can't exceed the empty room.
            if sign > 0 { low = max(low, -room) } else { high = min(high, room) }
        }
        let applied = Self.clampDelta(delta, low: low, high: high)
        guard applied.ticks != 0 else { return .zero }

        // Tracks with points: each point shifts what follows it on its own track.
        var byTrack: [TrackAddress: [TrimTarget]] = [:]
        for target in targets { byTrack[target.address, default: []].append(target) }
        for (address, list) in byTrack {
            var edges: [Int: Set<TrimEdge>] = [:]
            for target in list { edges[target.index, default: []].insert(target.edge) }
            mutateTrack(address) { track in
                var shift = MediaTime.zero
                for index in track.clips.indices {
                    var clip = track.clips[index]
                    clip.start += shift
                    if let set = edges[index] {
                        if set.contains(.head) {
                            let originalStart = clip.start
                            clip = clip.withHead(at: clip.start + applied)
                            clip.start = originalStart
                            shift -= applied
                        }
                        if set.contains(.tail) {
                            clip = clip.withTail(at: clip.end + applied)
                            shift += applied
                        }
                    }
                    track.clips[index] = clip
                }
            }
        }
        let otherShift = MediaTime(ticks: sign * applied.ticks)
        for address in others {
            if otherShift > .zero, let index = self[address]?.clipIndex(at: point), self[address]!.clips[index].start < point {
                cutClip(on: address, at: index, time: point, journal: &journal)
            }
            mutateTrack(address) { $0.shiftClips(from: point, by: otherShift) }
        }
        shiftMarkers(from: point, by: otherShift)
        return applied
    }

    private mutating func applyRollTrim(_ targets: [TrimTarget], by delta: MediaTime) -> MediaTime {
        // Each roll point becomes a cut between two adjacent clips (left index on its track).
        struct Cut: Hashable { var address: TrackAddress; var left: Int }
        var cuts = Set<Cut>()
        var loose: [TrimTarget] = []
        for target in targets {
            guard let track = self[target.address] else { continue }
            switch target.edge {
            case .head:
                if target.index > 0, track.clips[target.index - 1].end == target.clip.start {
                    cuts.insert(Cut(address: target.address, left: target.index - 1))
                } else { loose.append(target) }
            case .tail:
                if target.index + 1 < track.clips.count, track.clips[target.index + 1].start == target.clip.end {
                    cuts.insert(Cut(address: target.address, left: target.index))
                } else { loose.append(target) }
            }
        }
        guard loose.isEmpty || cuts.isEmpty else {
            // A mix: the loose edges trim normally by what the rolls allow.
            let rolled = applyRollTrim(targets.filter { t in !loose.contains { $0.clip.id == t.clip.id && $0.edge == t.edge } }, by: delta)
            return applyNormalTrim(loose.map { var t = $0; t.clip = self[t.address]!.clips[t.index]; return t }, by: rolled)
        }
        if cuts.isEmpty { return applyNormalTrim(loose, by: delta) }
        var low = MediaTime(ticks: Int64.min / 4)
        var high = MediaTime(ticks: Int64.max / 4)
        for cut in cuts {
            guard let track = self[cut.address] else { continue }
            let a = track.clips[cut.left]
            let b = track.clips[cut.left + 1]
            let position = a.end
            low = max(low, min(max(frameCeil(b.earliestStart), a.start + minimumDuration(of: a)) - position, .zero))
            high = min(high, max(min(frameFloor(a.latestEnd), b.end - minimumDuration(of: b)) - position, .zero))
        }
        let applied = Self.clampDelta(delta, low: low, high: high)
        guard applied.ticks != 0 else { return .zero }
        for cut in cuts {
            mutateTrack(cut.address) { track in
                let a = track.clips[cut.left]
                let b = track.clips[cut.left + 1]
                track.clips[cut.left] = a.withTail(at: a.end + applied)
                track.clips[cut.left + 1] = b.withHead(at: b.start + applied)
            }
        }
        return applied
    }

    // MARK: Slip and slide

    /// Slips several clips by the same `delta` (the most all can take), with `linked` adding their
    /// linked partners. Returns the delta applied. See `slip(_:by:)`.
    @discardableResult
    public mutating func slip(_ clipIDs: Set<UUID>, by delta: MediaTime, linked: Bool = false) -> MediaTime {
        let ids = linked ? linkedClipIDs(clipIDs) : clipIDs
        let clips = ids.compactMap { id in locate(id).flatMap { isEditable($0.address) ? clip(id) : nil } }
        guard !clips.isEmpty else { return .zero }
        var low = MediaTime(ticks: Int64.min / 4)
        var high = MediaTime(ticks: Int64.max / 4)
        for clip in clips {
            guard let limit = clip.sourceLimit else { continue }
            if let hold = clip.frameHold {
                // A held frame slides through its source; in timeline time at the clip's speed.
                let back = (hold - limit.start).scaled(by: 1 / clip.speed)
                let forward = (limit.end - MediaTime(ticks: 1) - hold).scaled(by: 1 / clip.speed)
                low = max(low, min(-back, .zero))
                high = min(high, max(forward, .zero))
                continue
            }
            low = max(low, min(-(clip.start - clip.earliestStart), .zero))
            high = min(high, max(clip.latestEnd - clip.end, .zero))
        }
        let applied = Self.clampDelta(delta, low: low, high: high)
        guard applied.ticks != 0 else { return .zero }
        return performEdit { timeline, _ in
            for clip in clips {
                let sourceDelta = applied.scaled(by: clip.speed)
                timeline.updateClip(clip.id) { clip in
                    if let hold = clip.frameHold { clip.frameHold = clip.isReversed ? hold - sourceDelta : hold + sourceDelta }
                    else { clip.sourceStart = clip.isReversed ? clip.sourceStart - sourceDelta : clip.sourceStart + sourceDelta }
                }
            }
            return applied
        }
    }

    /// Slides several clips by the same `delta` (the most all can take), with `linked` adding their
    /// linked partners. Returns the delta applied. See `slide(_:by:)`.
    @discardableResult
    public mutating func slide(_ clipIDs: Set<UUID>, by delta: MediaTime, linked: Bool = false) -> MediaTime {
        let ids = linked ? linkedClipIDs(clipIDs) : clipIDs
        var targets: [(address: TrackAddress, index: Int)] = []
        for id in ids { if let found = locate(id), isEditable(found.address) { targets.append(found) } }
        guard !targets.isEmpty else { return .zero }
        let frame = settings.frameRate.frameDuration
        var low = MediaTime(ticks: Int64.min / 4)
        var high = MediaTime(ticks: Int64.max / 4)
        for target in targets {
            guard let track = self[target.address] else { continue }
            let clip = track.clips[target.index]
            let previous = target.index > 0 ? track.clips[target.index - 1] : nil
            let next = target.index + 1 < track.clips.count ? track.clips[target.index + 1] : nil
            var l = -clip.start
            var h = MediaTime(ticks: Int64.max / 4)
            if let previous {
                if previous.end == clip.start {
                    l = max(l, previous.start + min(frame, previous.duration) - clip.start)
                    h = min(h, frameFloor(previous.latestEnd) - previous.end)
                } else { l = max(l, previous.end - clip.start) }
            }
            if let next {
                if next.start == clip.end {
                    h = min(h, next.end - min(frame, next.duration) - clip.end)
                    l = max(l, frameCeil(next.earliestStart) - next.start)
                } else { h = min(h, next.start - clip.end) }
            }
            low = max(low, min(l, .zero))
            high = min(high, max(h, .zero))
        }
        let applied = Self.clampDelta(delta, low: low, high: high)
        guard applied.ticks != 0 else { return .zero }
        return performEdit { timeline, _ in
            for target in targets {
                timeline.mutateTrack(target.address) { track in
                    let clip = track.clips[target.index]
                    if target.index > 0, track.clips[target.index - 1].end == clip.start {
                        let previous = track.clips[target.index - 1]
                        track.clips[target.index - 1] = previous.withTail(at: previous.end + applied)
                    }
                    if target.index + 1 < track.clips.count, track.clips[target.index + 1].start == clip.end {
                        let next = track.clips[target.index + 1]
                        track.clips[target.index + 1] = next.withHead(at: next.start + applied)
                    }
                    track.clips[target.index].start = clip.start + applied
                }
            }
            return applied
        }
    }

    /// Every clip in `clipIDs` and every clip linked to one of them.
    public func linkedClipIDs(_ clipIDs: Set<UUID>) -> Set<UUID> {
        var links = Set<UUID>()
        for id in clipIDs { if let link = clip(id)?.linkID { links.insert(link) } }
        guard !links.isEmpty else { return clipIDs }
        return clipIDs.union(self.clipIDs(linkedBy: links))
    }
}
