// OWNER: lead (contract). The public signatures and their documented meaning are the contract the timeline
// UI drives. The bodies belong to the Core workstream (W1): linked clips, sync locks (see Ripple.swift)
// and transitions that follow their cuts (see TransitionEditing.swift) live behind the same signatures.
import Foundation

/// How placing or moving clips treats what is already there.
public enum PlaceMode: Sendable {
    /// Whatever the new clips cover is trimmed, split or removed.
    case overwrite
    /// Everything at and after the insertion point shifts later to make room.
    case insert
}

public enum TrimEdge: Sendable {
    case head, tail
}

public enum TrimMode: Sendable {
    /// Moves one edge. Stops at the neighbouring clip and at the end of the source.
    case normal
    /// Moves one edge and shifts everything after it, so no gap opens or closes.
    case ripple
    /// Moves the cut between two adjacent clips: one grows as the other shrinks.
    case roll
}

/// A clip together with the track it goes on.
public struct PlacedClip: Sendable {
    public var clip: Clip
    public var address: TrackAddress

    public init(_ clip: Clip, on address: TrackAddress) {
        self.clip = clip
        self.address = address
    }
}

// Interactive edits (drags) call these on a copy of the timeline as it was at mouse-down, with the
// total change so far, on every mouse move, and commit the last result. So each operation must be a
// pure function of (timeline, arguments) and must leave the timeline valid: clips sorted, no overlaps,
// positive durations, nothing before time zero. Every operation runs through `performEdit`, which
// moves, shortens or drops transitions with their cuts and clears links left with one clip.
extension Timeline {
    // MARK: Placing and removing

    /// Puts clips on their tracks at their own `start`. Clips on locked or missing tracks are skipped.
    /// `.insert` opens a gap of the longest clip's duration at the earliest clip's start on every
    /// sync-locked, unlocked track (splitting clips that straddle that point), then places the clips.
    /// (With clips of different starts the gap runs from the earliest start to the latest end. The
    /// destination tracks always open the gap, sync-locked or not.)
    public mutating func place(_ items: [PlacedClip], mode: PlaceMode) {
        performEdit { timeline, journal in timeline.placeClips(items, mode: mode, journal: &journal) }
    }

    mutating func placeClips(_ items: [PlacedClip], mode: PlaceMode, journal: inout EditJournal) {
        let valid = items.filter { isEditable($0.address) && $0.clip.duration.ticks > 0 && $0.clip.start >= .zero }
        // A linked partner left behind (a locked or missing track) must not keep a one-sided link.
        if valid.count != items.count {
            for item in items where !(isEditable(item.address) && item.clip.duration.ticks > 0 && item.clip.start >= .zero) {
                journal.noteRemoved(item.clip)
            }
        }
        guard let start = valid.map(\.clip.start).min(), let end = valid.map(\.clip.end).max() else { return }
        if mode == .insert {
            openGap(at: start, duration: end - start, on: rippleTracks(from: valid.map(\.address)), journal: &journal)
        }
        for item in valid {
            clear(item.clip.range, on: item.address, journal: &journal)
            insertSorted(item.clip, on: item.address)
        }
    }

    /// Removes clips. With `ripple`, later clips close each gap left behind (on every sync-locked,
    /// unlocked track, when the same span is empty on all of them; otherwise on the clip's own track).
    ///
    /// Core's rule (see Ripple.swift): the gaps close by the time that is empty on *every* shifting track
    /// (the clips' own tracks and every sync-locked track), so a ripple delete never pushes one track out
    /// of sync with another; a part of a gap that a sync-locked track still uses stays open.
    public mutating func remove(_ clipIDs: Set<UUID>, ripple: Bool) {
        performEdit { timeline, journal in timeline.removeClips(clipIDs, ripple: ripple, journal: &journal) }
    }

    /// `remove(_:ripple:)`, with `linked` adding every clip linked to the ones named.
    public mutating func remove(_ clipIDs: Set<UUID>, ripple: Bool, linked: Bool) {
        remove(linked ? linkedClipIDs(clipIDs) : clipIDs, ripple: ripple)
    }

    mutating func removeClips(_ clipIDs: Set<UUID>, ripple: Bool, journal: inout EditJournal) {
        guard !clipIDs.isEmpty else { return }
        var ranges: [TimeRange] = []
        var origins: [TrackAddress] = []
        for address in trackAddresses where isEditable(address) {
            guard let track = self[address], track.clips.contains(where: { clipIDs.contains($0.id) }) else { continue }
            for index in track.clips.indices where clipIDs.contains(track.clips[index].id) {
                ranges.append(track.clips[index].range)
                journal.noteRemoved(track.clips[index])
            }
            origins.append(address)
            mutateTrack(address) { $0.clips.removeAll { clipIDs.contains($0.id) } }
        }
        guard !origins.isEmpty, ripple else { return }
        let tracks = rippleTracks(from: origins)
        for span in Self.union(of: ranges).reversed() { closeCommonGaps(in: span, on: tracks) }
    }

    /// Removes everything in `range` on the given tracks (Lift), closing the gap with `ripple` (Extract).
    ///
    /// Extract also removes the range from every sync-locked track, then closes it on all of them, so the
    /// whole span leaves the program and nothing downstream goes out of sync (see Ripple.swift).
    public mutating func removeRange(_ range: TimeRange, on addresses: [TrackAddress], ripple: Bool) {
        guard !range.isEmpty, range.start >= .zero else { return }
        performEdit { timeline, journal in
            let unlocked = addresses.filter { timeline.isEditable($0) }
            let cleared = ripple ? timeline.rippleTracks(from: unlocked) : unlocked
            for address in cleared { timeline.clear(range, on: address, journal: &journal) }
            if ripple { timeline.closeCommonGaps(in: range, on: cleared) }
        }
    }

    /// Merged, sorted spans covering every range given.
    static func union(of ranges: [TimeRange]) -> [TimeRange] {
        let sorted = ranges.filter { !$0.isEmpty }.sorted { $0.start < $1.start }
        var result: [TimeRange] = []
        for range in sorted {
            if let last = result.last, range.start <= last.end {
                result[result.count - 1] = TimeRange(start: last.start, end: max(last.end, range.end))
            } else { result.append(range) }
        }
        return result
    }

    // MARK: Cutting

    /// Cuts clips in two at `time` (the razor). `clipIDs` nil = every clip under `time` on unlocked tracks.
    /// The left piece keeps the clip's id; returns the ids of the new right pieces. Linked clips that are
    /// cut together stay linked to each other on each side.
    @discardableResult
    public mutating func split(at time: MediaTime, clipIDs: Set<UUID>? = nil) -> [UUID] {
        performEdit { timeline, journal in
            var created: [UUID] = []
            for address in timeline.trackAddresses where timeline.isEditable(address) {
                guard let track = timeline[address], let index = track.clipIndex(at: time) else { continue }
                let clip = track.clips[index]
                guard clip.start < time, clipIDs?.contains(clip.id) ?? true else { continue }
                if let id = timeline.cutClip(on: address, at: index, time: time, journal: &journal) { created.append(id) }
            }
            return created
        }
    }

    /// `split(at:clipIDs:)`, with `linked` also cutting every clip linked to the ones named.
    @discardableResult
    public mutating func split(at time: MediaTime, clipIDs: Set<UUID>, linked: Bool) -> [UUID] {
        split(at: time, clipIDs: linked ? linkedClipIDs(clipIDs) : clipIDs)
    }

    // MARK: Trimming

    /// Moves one edge of a clip to `time`, as far as the mode allows, and returns the time it actually
    /// reached. Limits: the clip keeps at least one frame; the source can't run out (`Clip.sourceLimit`);
    /// `.normal` stops at the neighbouring clip; `.roll` needs an adjacent neighbour and stops at its limits.
    /// `.ripple` on the head keeps the clip's start in place and shifts everything after it.
    /// (Built on the multi-edit `trim(_:by:mode:linked:)`; see there for sync locks.)
    @discardableResult
    public mutating func trim(_ clipID: UUID, edge: TrimEdge, to time: MediaTime, mode: TrimMode) -> MediaTime {
        trim(clipID, edge: edge, to: time, mode: mode, linked: false)
    }

    /// Slip: changes which part of the source a clip shows without moving it. `delta` is in timeline
    /// time (positive shows later source). Returns the delta actually applied.
    @discardableResult
    public mutating func slip(_ clipID: UUID, by delta: MediaTime) -> MediaTime {
        slip([clipID], by: delta, linked: false)
    }

    /// Slide: moves a clip between its neighbours, which give and take the difference (the previous
    /// clip's tail and the next clip's head). Returns the delta actually applied.
    @discardableResult
    public mutating func slide(_ clipID: UUID, by delta: MediaTime) -> MediaTime {
        slide([clipID], by: delta, linked: false)
    }

    // MARK: Moving

    /// Moves clips by `delta` in time, video clips by `videoTrackDelta` tracks and audio clips by
    /// `audioTrackDelta` tracks, then places them with `mode`. The move is clamped so nothing starts
    /// before zero. Returns false, changing nothing, when a destination track is missing or locked.
    /// Fades at a moved clip's free edges travel with it; a transition between a moved clip and one
    /// that stays is dropped.
    @discardableResult
    public mutating func move(_ clipIDs: Set<UUID>, by delta: MediaTime, videoTrackDelta: Int = 0, audioTrackDelta: Int = 0,
                              mode: PlaceMode = .overwrite) -> Bool {
        var moving: [PlacedClip] = []
        for address in trackAddresses {
            guard let track = self[address] else { continue }
            let picked = track.clips.filter { clipIDs.contains($0.id) }
            guard !picked.isEmpty else { continue }
            let destination = TrackAddress(address.kind, address.index + (address.kind == .video ? videoTrackDelta : audioTrackDelta))
            guard !track.isLocked, isEditable(destination) else { return false }
            moving += picked.map { PlacedClip($0, on: destination) }
        }
        guard let earliest = moving.map(\.clip.start).min() else { return false }
        let applied = max(delta, -earliest)
        let origins = trackAddresses.filter { self[$0]?.clips.contains { clipIDs.contains($0.id) } ?? false }
        performEdit { timeline, journal in
            for address in origins { timeline.mutateTrack(address) { $0.clips.removeAll { clipIDs.contains($0.id) } } }
            for index in moving.indices { moving[index].clip.start += applied }
            timeline.placeClips(moving, mode: mode, journal: &journal)
        }
        return true
    }

    /// `move(_:by:videoTrackDelta:audioTrackDelta:mode:)`, with `linked` adding every clip linked or
    /// grouped with the ones named, so picture and sound move together.
    @discardableResult
    public mutating func move(_ clipIDs: Set<UUID>, by delta: MediaTime, videoTrackDelta: Int = 0, audioTrackDelta: Int = 0,
                              mode: PlaceMode = .overwrite, linked: Bool) -> Bool {
        move(linked ? selectionExpanded(clipIDs) : clipIDs, by: delta, videoTrackDelta: videoTrackDelta,
             audioTrackDelta: audioTrackDelta, mode: mode)
    }

    // MARK: Links and snapping

    /// `clipID` and every clip linked to it.
    public func linkedClipIDs(_ clipID: UUID) -> Set<UUID> {
        guard let link = clip(clipID)?.linkID else { return [clipID] }
        return clipIDs(linkedBy: [link]).union([clipID])
    }

    /// Times the playhead and dragged edges snap to: clip edges, markers, In and Out, and zero.
    /// Sorted, without duplicates. Clips in `excluding` (the ones being dragged) contribute nothing.
    public func snapPoints(excluding: Set<UUID> = []) -> [MediaTime] {
        var points: Set<MediaTime> = [.zero]
        for track in videoTracks + audioTracks {
            track.clips.withUnsafeBufferPointer { clips in
                for index in clips.indices where !excluding.contains(clips[index].id) {
                    points.insert(clips[index].start)
                    points.insert(clips[index].start + clips[index].duration)
                }
            }
        }
        for marker in markers {
            points.insert(marker.time)
            if marker.duration > .zero { points.insert(marker.time + marker.duration) }
        }
        if let inPoint { points.insert(inPoint) }
        if let outPoint { points.insert(outPoint) }
        return points.sorted()
    }

    // MARK: Transitions

    /// Adds a transition at the edit point `cut` on a track, replacing any already there. Between two
    /// clips it is centred on the cut and shortened to the handles the clips have; at a clip's free edge
    /// it lies inside that clip. Returns its id, or nil when no clip edge is at `cut`.
    /// (See `addTransition(typeID:at:on:duration:alignment:params:)` for the full rules.)
    @discardableResult
    public mutating func addTransition(typeID: String, at cut: MediaTime, on address: TrackAddress, duration: MediaTime,
                                       params: [String: ParamValue] = [:]) -> UUID? {
        addTransition(typeID: typeID, at: cut, on: address, duration: duration, alignment: .center, params: params)
    }

    public mutating func removeTransition(_ id: UUID) {
        for address in trackAddresses where isEditable(address) && self[address]!.transitions.contains(where: { $0.id == id }) {
            mutateTrack(address) { $0.transitions.removeAll { $0.id == id } }
        }
    }

    // MARK: Tracks

    /// Adds an empty track above the existing ones of its kind and returns its address.
    @discardableResult
    public mutating func addTrack(_ kind: TrackKind) -> TrackAddress {
        insertTrack(kind, at: tracks(kind).count)
    }

    /// Removes a track and its clips. The last track of a kind can't be removed, nor can a locked track.
    public mutating func removeTrack(_ address: TrackAddress) {
        guard tracks(address.kind).indices.contains(address.index), tracks(address.kind).count > 1, isEditable(address) else { return }
        performEdit { timeline, journal in
            if address.kind == .video { timeline.videoTracks.remove(at: address.index) } else { timeline.audioTracks.remove(at: address.index) }
            journal.checkAllLinks = true
        }
    }
}

// MARK: - Clip helpers

extension Clip {
    /// The source time at `time` ignoring any frame hold: where the clip's own playback would be.
    func playbackSourceTime(at time: MediaTime) -> MediaTime {
        let offset = (time - start).scaled(by: speed)
        return isReversed ? sourceStart - offset : sourceStart + offset
    }

    /// The same clip starting later (or earlier) at `time`, keeping its end and the picture under every
    /// moment in place.
    public func withHead(at time: MediaTime) -> Clip {
        var clip = self
        clip.sourceStart = playbackSourceTime(at: time)
        clip.duration = end - time
        clip.start = time
        return clip
    }

    /// The same clip ending at `time`.
    public func withTail(at time: MediaTime) -> Clip {
        var clip = self
        clip.duration = time - start
        return clip
    }

    /// The earliest timeline time this clip's head could be trimmed out to before its source runs out.
    public var earliestStart: MediaTime {
        guard let limit = sourceLimit, speed > 0, frameHold == nil else { return MediaTime(ticks: .min / 4) }
        let room = isReversed ? limit.end - sourceStart : sourceStart - limit.start
        // Rounded toward the clip, so a trim to this time never reads past the source.
        return start - Clip.timelineLength(ofSource: max(room, .zero), speed: speed)
    }

    /// The latest timeline time this clip's tail could be trimmed out to before its source runs out.
    public var latestEnd: MediaTime {
        guard let limit = sourceLimit, speed > 0, frameHold == nil else { return MediaTime(ticks: .max / 4) }
        let room = isReversed ? sourceStart - limit.start : limit.end - sourceStart
        return start + Clip.timelineLength(ofSource: max(room, .zero), speed: speed)
    }
}

extension Clip {
    /// How long `source` of media lasts on the timeline at `speed`, rounded down so it never needs more
    /// source than exists. Exact integer math at speed 1.
    static func timelineLength(ofSource source: MediaTime, speed: Double) -> MediaTime {
        if speed == 1 { return source }
        return MediaTime(ticks: Int64((Double(source.ticks) / speed).rounded(.down)))
    }
}
