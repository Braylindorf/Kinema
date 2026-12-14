// OWNER: W1 (Core)
import Foundation

// Ripple and sync locks.
//
// A ripple (insert, ripple delete, ripple trim, extract) shifts everything after its point on the tracks
// it edits and on every other unlocked track whose sync lock is on, so picture and sound downstream stay
// in sync. Locked tracks never change, sync lock or not.
//
// What happens to a clip on another sync-locked track that straddles the ripple point:
// - **Opening time** (insert, ripple trim that lengthens, frame-hold segment): the straddling clip is
//   split at the point and its right piece shifts, as Premiere does for insert edits. Nothing is lost and
//   everything after the point stays in sync.
// - **Closing time** (ripple delete, ripple trim that shortens, close gap): only time that is empty on
//   every shifting track is closed; where a sync-locked track has a clip across the span, that part stays
//   open. Premiere refuses the ripple in that case; we keep the rest of the edit and only close what can
//   close without one track sliding against another. A ripple trim stops where the first sync-locked
//   track runs out of room, the way it stops at the end of the source.
// - **Extract** (`removeRange(ripple: true)`) is the exception: it removes the range from the tracks
//   given *and* from every sync-locked track, then closes it everywhere, so the whole span leaves the
//   program in sync (Premiere's behaviour; turn a track's sync lock off to keep it out of an extract).
//
// Sequence markers ripple with their timeline: markers after the point shift, markers inside a closed span
// move to its start.

extension Timeline {
    /// The editable tracks a ripple from `origins` shifts: the origins themselves and every sync-locked track.
    func rippleTracks<S: Sequence>(from origins: S) -> [TrackAddress] where S.Element == TrackAddress {
        var result = syncLockedAddresses
        for address in origins where isEditable(address) && !result.contains(address) { result.append(address) }
        return result
    }

    /// Cuts the clip at `index` on `address` in two at `time` (strictly inside it) and returns the right
    /// piece's id. The left piece keeps the id; the right piece takes the tail (and the tail's fade).
    @discardableResult
    mutating func cutClip(on address: TrackAddress, at index: Int, time: MediaTime, journal: inout EditJournal) -> UUID? {
        guard let track = self[address], track.clips.indices.contains(index) else { return nil }
        let clip = track.clips[index]
        guard clip.start < time, time < clip.end else { return nil }
        var right = clip.withHead(at: time)
        right.id = UUID()
        right.fadeIn = .zero
        right.linkID = journal.linkForRightPiece(of: clip.linkID)
        var left = clip.withTail(at: time)
        left.fadeOut = .zero
        journal.tailSuccessor[clip.id] = right.id
        mutateTrack(address) { track in
            track.clips[index] = left
            track.clips.insert(right, at: index + 1)
        }
        return right.id
    }

    /// Opens `duration` of empty time at `time` on `tracks`: a clip across `time` is split there and
    /// everything from `time` on shifts later. Markers at or after `time` shift too.
    mutating func openGap(at time: MediaTime, duration: MediaTime, on tracks: [TrackAddress], journal: inout EditJournal) {
        guard duration.ticks > 0 else { return }
        for address in tracks where isEditable(address) {
            if let index = self[address]?.clipIndex(at: time), self[address]!.clips[index].start < time {
                cutClip(on: address, at: index, time: time, journal: &journal)
            }
            mutateTrack(address) { $0.shiftClips(from: time, by: duration) }
        }
        shiftMarkers(from: time, by: duration)
    }

    /// The spans inside `range` where none of `tracks` has a clip, earliest first.
    func commonFreeSpans(in range: TimeRange, on tracks: [TrackAddress]) -> [TimeRange] {
        guard !range.isEmpty else { return [] }
        var occupied: [TimeRange] = []
        for address in tracks {
            guard let track = self[address] else { continue }
            for index in track.indices(overlapping: range) {
                if let part = track.clips[index].range.intersection(range) { occupied.append(part) }
            }
        }
        occupied.sort { $0.start < $1.start }
        var free: [TimeRange] = []
        var cursor = range.start
        for span in occupied {
            if span.start > cursor { free.append(TimeRange(start: cursor, end: span.start)) }
            cursor = max(cursor, span.end)
        }
        if cursor < range.end { free.append(TimeRange(start: cursor, end: range.end)) }
        return free
    }

    /// Closes every part of `range` that is empty on all of `tracks`, shifting what follows earlier on
    /// each of them. Returns how much time was closed in total.
    @discardableResult
    mutating func closeCommonGaps(in range: TimeRange, on tracks: [TrackAddress]) -> MediaTime {
        let editable = tracks.filter { isEditable($0) }
        var closed = MediaTime.zero
        for span in commonFreeSpans(in: range, on: editable).reversed() {
            for address in editable { mutateTrack(address) { $0.shiftClips(from: span.end, by: -span.duration) } }
            shiftMarkers(from: span.end, by: -span.duration)
            closed += span.duration
        }
        return closed
    }

    /// Shifts markers at or after `time` by `delta`. When closing (negative delta), markers inside the
    /// closed span move to its start.
    mutating func shiftMarkers(from time: MediaTime, by delta: MediaTime) {
        guard delta.ticks != 0, !markers.isEmpty else { return }
        let closedStart = time + delta
        for index in markers.indices {
            let t = markers[index].time
            if t >= time { markers[index].time = max(t + delta, .zero) }
            else if delta < .zero, t > closedStart { markers[index].time = closedStart }
        }
    }

    /// Removes `range` from one track: clips inside go, clips across an edge are trimmed, a clip across
    /// the whole range is split around it (the piece after it is a new clip that takes the tail).
    mutating func clear(_ range: TimeRange, on address: TrackAddress, journal: inout EditJournal) {
        guard !range.isEmpty, let track = self[address] else { return }
        let affected = track.indices(overlapping: range)
        guard !affected.isEmpty else { return }
        var replacement: [Clip] = []
        for index in affected {
            let clip = track.clips[index]
            if clip.start >= range.start && clip.end <= range.end { journal.noteRemoved(clip) }
            if clip.start < range.start { replacement.append(clip.withTail(at: range.start)) }
            if clip.end > range.end {
                var right = clip.withHead(at: range.end)
                if clip.start < range.start {
                    right.id = UUID()
                    right.fadeIn = .zero
                    right.linkID = journal.linkForRightPiece(of: clip.linkID)
                    journal.tailSuccessor[clip.id] = right.id
                    replacement[replacement.count - 1].fadeOut = .zero
                }
                replacement.append(right)
            }
        }
        mutateTrack(address) { $0.clips.replaceSubrange(affected, with: replacement) }
    }

    /// Inserts a clip into its place on a track whose span it covers is already empty.
    mutating func insertSorted(_ clip: Clip, on address: TrackAddress) {
        mutateTrack(address) { track in
            let index = track.firstIndex(startingAtOrAfter: clip.start)
            track.clips.insert(clip, at: index)
        }
    }
}
