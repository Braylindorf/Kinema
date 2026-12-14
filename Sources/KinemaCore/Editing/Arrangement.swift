// OWNER: W1 (Core)
import Foundation

/// Clips copied from a timeline, with their places relative to each other: what Copy puts on the
/// clipboard and Paste puts back. Times are relative to the earliest copied clip; tracks are relative to
/// the lowest copied track of each kind.
public struct TimelineClipboard: Hashable, Codable, Sendable {
    public struct Item: Hashable, Codable, Sendable {
        /// The clip with `start` relative to the clipboard's start.
        public var clip: Clip
        public var kind: TrackKind
        /// Tracks above the lowest copied track of this kind.
        public var trackOffset: Int
    }

    public struct Transition: Hashable, Codable, Sendable {
        /// The transition with `cut` and `range` relative to the clipboard's start.
        public var transition: ClipTransition
        public var kind: TrackKind
        public var trackOffset: Int
    }

    public var items: [Item]
    public var transitions: [Transition]
    /// From the earliest copied start to the latest copied end.
    public var duration: MediaTime

    public var isEmpty: Bool { items.isEmpty }
}

extension Timeline {
    // MARK: Lift and extract by In/Out

    /// Lift: removes what lies between the In and Out marks on the targeted tracks (or `addresses`),
    /// leaving a gap. Returns false when the marks aren't both set.
    @discardableResult
    public mutating func liftInOut(on addresses: [TrackAddress]? = nil) -> Bool {
        guard let range = inOutRange else { return false }
        removeRange(range, on: addresses ?? targetedAddresses, ripple: false)
        return true
    }

    /// Extract: removes what lies between the In and Out marks and closes the gap (see `removeRange`).
    /// The marks are cleared afterwards, as in Premiere, since the time they marked is gone.
    @discardableResult
    public mutating func extractInOut(on addresses: [TrackAddress]? = nil) -> Bool {
        guard let range = inOutRange else { return false }
        removeRange(range, on: addresses ?? targetedAddresses, ripple: true)
        inPoint = nil
        outPoint = nil
        return true
    }

    /// The In to Out span, when both marks are set and the Out is after the In.
    public var inOutRange: TimeRange? {
        guard let inPoint, let outPoint, outPoint > inPoint else { return nil }
        return TimeRange(start: inPoint, end: outPoint)
    }

    /// Tracks whose target is on.
    public var targetedAddresses: [TrackAddress] { trackAddresses.filter { self[$0]?.isTargeted ?? false } }

    // MARK: Gaps

    /// The empty span on a track that contains `time`: from the end of the clip before (or zero) to the
    /// start of the clip after. Nil when a clip is there, or after the track's last clip.
    public func gap(at time: MediaTime, on address: TrackAddress) -> TimeRange? {
        guard let track = self[address], time >= .zero, track.clip(at: time) == nil else { return nil }
        let next = track.firstIndex(startingAtOrAfter: time)
        guard next < track.clips.count else { return nil }
        let start = next > 0 ? track.clips[next - 1].end : .zero
        let range = TimeRange(start: start, end: track.clips[next].start)
        return range.isEmpty ? nil : range
    }

    /// Ripple Delete on a gap: closes the gap under `time` on a track, as far as every sync-locked track
    /// is empty there too (see Ripple.swift). Returns how much time closed.
    @discardableResult
    public mutating func closeGap(at time: MediaTime, on address: TrackAddress) -> MediaTime {
        guard isEditable(address), let range = gap(at: time, on: address) else { return .zero }
        return performEdit { timeline, _ in timeline.closeCommonGaps(in: range, on: timeline.rippleTracks(from: [address])) }
    }

    /// Close Gap: closes every gap on these tracks (all tracks by default) that is empty on every
    /// shifting track. Returns how much time closed.
    @discardableResult
    public mutating func closeAllGaps(on addresses: [TrackAddress]? = nil) -> MediaTime {
        let origins = (addresses ?? trackAddresses).filter { isEditable($0) }
        guard !origins.isEmpty else { return .zero }
        // The last clip on the origin tracks bounds the search: there is no gap after it.
        let end = origins.compactMap { self[$0]?.end }.max() ?? .zero
        return performEdit { timeline, _ in
            timeline.closeCommonGaps(in: TimeRange(start: .zero, end: end), on: timeline.rippleTracks(from: origins))
        }
    }

    // MARK: Nudge and duplicate

    /// Nudges clips by whole frames (and tracks), overwriting what they land on. Returns false when a destination track is missing or locked.
    @discardableResult
    public mutating func nudge(_ clipIDs: Set<UUID>, frames: Int, videoTrackDelta: Int = 0, audioTrackDelta: Int = 0,
                               linked: Bool = false) -> Bool {
        let ids = linked ? selectionExpanded(clipIDs) : clipIDs
        let delta = settings.frameRate.time(ofFrame: abs(frames))
        return move(ids, by: frames < 0 ? -delta : delta, videoTrackDelta: videoTrackDelta, audioTrackDelta: audioTrackDelta, mode: .overwrite)
    }

    /// Duplicates clips (the ⌥-drag copy): copies start at `time`, keeping their relative times and
    /// tracks (shifted by the track deltas), with new ids and their own links and groups. Returns the
    /// copies' ids.
    @discardableResult
    public mutating func duplicate(_ clipIDs: Set<UUID>, to time: MediaTime, videoTrackDelta: Int = 0, audioTrackDelta: Int = 0,
                                   mode: PlaceMode = .overwrite) -> [UUID] {
        guard let board = copy(clipIDs) else { return [] }
        let lowestVideo = clipIDs.compactMap { locate($0) }.filter { $0.address.kind == .video }.map(\.address.index).min()
        let lowestAudio = clipIDs.compactMap { locate($0) }.filter { $0.address.kind == .audio }.map(\.address.index).min()
        return paste(board, at: time, mode: mode,
                     videoTrack: lowestVideo.map { $0 + videoTrackDelta }, audioTrack: lowestAudio.map { $0 + audioTrackDelta },
                     addsMissingTracks: false)
    }

    // MARK: Clipboard

    /// Copies clips, with the transitions between them and at their free edges.
    public func copy(_ clipIDs: Set<UUID>) -> TimelineClipboard? {
        var picked: [(address: TrackAddress, clip: Clip)] = []
        for address in trackAddresses {
            guard let track = self[address] else { continue }
            for clip in track.clips where clipIDs.contains(clip.id) { picked.append((address, clip)) }
        }
        guard let start = picked.map(\.clip.start).min(), let end = picked.map(\.clip.end).max() else { return nil }
        let lowest: [TrackKind: Int] = Dictionary(grouping: picked, by: \.address.kind).mapValues { $0.map(\.address.index).min()! }
        let items = picked.map { entry -> TimelineClipboard.Item in
            var clip = entry.clip
            clip.start -= start
            return TimelineClipboard.Item(clip: clip, kind: entry.address.kind, trackOffset: entry.address.index - lowest[entry.address.kind]!)
        }
        var transitions: [TimelineClipboard.Transition] = []
        for address in Set(picked.map(\.address)) {
            guard let track = self[address] else { continue }
            for transition in track.transitions {
                let outgoing = track.clipIndex(endingAt: transition.cut).map { track.clips[$0].id }
                let incoming = track.clipIndex(startingAt: transition.cut).map { track.clips[$0].id }
                let outOK = outgoing.map(clipIDs.contains) ?? true
                let inOK = incoming.map(clipIDs.contains) ?? true
                guard outOK, inOK, outgoing != nil || incoming != nil else { continue }
                // A transition whose other clip isn't copied would lose its cut: keep only the copied side's part.
                var relative = transition
                relative.id = UUID()
                relative.cut -= start
                relative.range.start -= start
                transitions.append(TimelineClipboard.Transition(transition: relative, kind: address.kind,
                                                                trackOffset: address.index - lowest[address.kind]!))
            }
        }
        return TimelineClipboard(items: items, transitions: transitions, duration: end - start)
    }

    /// Pastes clipboard clips at `time` (the playhead) with `mode` (Paste = overwrite, Paste Insert =
    /// insert). The lowest copied video track lands on `videoTrack` and the lowest audio track on
    /// `audioTrack` (by default the lowest targeted track of each kind), keeping relative tracks; missing
    /// tracks are added when `addsMissingTracks`. Pasted clips get new ids, and links and groups among
    /// them are kept but separate from the originals. Returns the new clips' ids.
    @discardableResult
    public mutating func paste(_ clipboard: TimelineClipboard, at time: MediaTime, mode: PlaceMode = .overwrite,
                               videoTrack: Int? = nil, audioTrack: Int? = nil, addsMissingTracks: Bool = true) -> [UUID] {
        guard !clipboard.isEmpty else { return [] }
        let start = max(time, .zero)
        let base: [TrackKind: Int] = [
            .video: videoTrack ?? videoTracks.indices.first { videoTracks[$0].isTargeted } ?? 0,
            .audio: audioTrack ?? audioTracks.indices.first { audioTracks[$0].isTargeted } ?? 0,
        ]
        if addsMissingTracks {
            for item in clipboard.items {
                let index = base[item.kind]! + item.trackOffset
                while tracks(item.kind).count <= index { addTrack(item.kind) }
            }
        }
        var linkMap: [UUID: UUID] = [:]
        var groupMap: [UUID: UUID] = [:]
        var placed: [PlacedClip] = []
        // A link or group with one copied member has nothing to tie together on paste.
        var linkCounts: [UUID: Int] = [:]
        var groupCounts: [UUID: Int] = [:]
        for item in clipboard.items {
            if let link = item.clip.linkID { linkCounts[link, default: 0] += 1 }
            if let group = item.clip.groupID { groupCounts[group, default: 0] += 1 }
        }
        for item in clipboard.items {
            var clip = item.clip
            if let link = clip.linkID, linkCounts[link] == 1 { clip.linkID = nil }
            if let group = clip.groupID, groupCounts[group] == 1 { clip.groupID = nil }
            clip.id = UUID()
            clip.start += start
            if let link = clip.linkID { clip.linkID = linkMap[link] ?? { let n = UUID(); linkMap[link] = n; return n }() }
            if let group = clip.groupID { clip.groupID = groupMap[group] ?? { let n = UUID(); groupMap[group] = n; return n }() }
            placed.append(PlacedClip(clip, on: TrackAddress(item.kind, base[item.kind]! + item.trackOffset)))
        }
        return performEdit { timeline, journal in
            timeline.placeClips(placed, mode: mode, journal: &journal)
            for copied in clipboard.transitions {
                let address = TrackAddress(copied.kind, base[copied.kind]! + copied.trackOffset)
                guard timeline.isEditable(address) else { continue }
                var transition = copied.transition
                transition.id = UUID()
                transition.cut += start
                transition.range.start += start
                timeline.insertTransitionFitting(transition, on: address)
            }
            let ids = Set(placed.map(\.clip.id))
            return placed.map(\.clip.id).filter { id in ids.contains(id) && timeline.locate(id) != nil }
        }
    }

    /// Adds a transition whose cut has a clip edge, fitted to the clips there (used by paste and nest).
    mutating func insertTransitionFitting(_ transition: ClipTransition, on address: TrackAddress) {
        guard let track = self[address] else { return }
        let outgoing = track.clipIndex(endingAt: transition.cut).map { track.clips[$0] }
        let incoming = track.clipIndex(startingAt: transition.cut).map { track.clips[$0] }
        guard outgoing != nil || incoming != nil else { return }
        var fitted = transition
        let lead = min(transition.cut - transition.range.start, Self.maxLead(outgoing: outgoing, incoming: incoming, allowHold: true))
        let trail = min(transition.range.end - transition.cut, Self.maxTrail(outgoing: outgoing, incoming: incoming, allowHold: true))
        guard lead + trail > .zero else { return }
        fitted.range = TimeRange(start: transition.cut - lead, end: transition.cut + trail)
        mutateTrack(address) { track in
            track.transitions.removeAll { $0.cut == fitted.cut }
            let index = track.transitions.firstIndex { $0.cut > fitted.cut } ?? track.transitions.count
            track.transitions.insert(fitted, at: index)
        }
        resolveTransitionOverlaps(on: address, keeping: fitted.id)
    }

    // MARK: Rearrange (swap insert)

    /// Rearrange (⌘⌥-drag, "swap insert"): lifts clips out with a ripple, closing the space they left, and
    /// inserts them so they start at `time` (a time on the timeline as it was before the edit, as the
    /// pointer shows it), rippling the clips there out of the way. Track deltas move them between tracks.
    /// Returns false when a destination track is missing or locked.
    @discardableResult
    public mutating func rearrange(_ clipIDs: Set<UUID>, to time: MediaTime, videoTrackDelta: Int = 0, audioTrackDelta: Int = 0) -> Bool {
        var moving: [PlacedClip] = []
        var ranges: [TimeRange] = []
        var origins: [TrackAddress] = []
        for address in trackAddresses {
            guard let track = self[address] else { continue }
            let picked = track.clips.filter { clipIDs.contains($0.id) }
            guard !picked.isEmpty else { continue }
            let destination = TrackAddress(address.kind, address.index + (address.kind == .video ? videoTrackDelta : audioTrackDelta))
            guard !track.isLocked, isEditable(destination) else { return false }
            moving += picked.map { PlacedClip($0, on: destination) }
            ranges += picked.map(\.range)
            origins.append(address)
        }
        guard let blockStart = moving.map(\.clip.start).min() else { return false }
        let target = max(time, .zero)
        performEdit { timeline, journal in
            for address in origins { timeline.mutateTrack(address) { $0.clips.removeAll { clipIDs.contains($0.id) } } }
            // Close the space the clips left, remembering what closed before the drop point.
            let tracks = timeline.rippleTracks(from: origins)
            var closedBefore = MediaTime.zero
            for span in Self.union(of: ranges).reversed() {
                for free in timeline.commonFreeSpans(in: span, on: tracks).reversed() {
                    for address in tracks { timeline.mutateTrack(address) { $0.shiftClips(from: free.end, by: -free.duration) } }
                    timeline.shiftMarkers(from: free.end, by: -free.duration)
                    if free.end <= target { closedBefore += free.duration }
                    else if free.start < target { closedBefore += target - free.start }
                }
            }
            let insertAt = max(target - closedBefore, .zero)
            for index in moving.indices { moving[index].clip.start = moving[index].clip.start - blockStart + insertAt }
            timeline.placeClips(moving, mode: .insert, journal: &journal)
        }
        return true
    }
}
