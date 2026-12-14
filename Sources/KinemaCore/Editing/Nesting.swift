// OWNER: W1 (Core)
import Foundation

extension Project {
    /// Nest: moves clips of a timeline into a new timeline and puts that timeline back in their place as
    /// one clip (a picture clip on the lowest video track used, a sound clip on the lowest audio track
    /// used, linked when both). The new timeline has the same settings; the clips keep their relative
    /// times and tracks, with the transitions between them. Returns the new timeline's id, or nil when
    /// there is nothing to nest or a track involved is locked.
    @discardableResult
    public mutating func nest(_ clipIDs: Set<UUID>, in timelineID: UUID, name: String? = nil) -> UUID? {
        guard let timeline = timeline(timelineID) else { return nil }
        var picked: [(address: TrackAddress, clip: Clip)] = []
        for address in timeline.trackAddresses {
            guard let track = timeline[address] else { continue }
            for clip in track.clips where clipIDs.contains(clip.id) {
                guard !track.isLocked else { return nil }
                picked.append((address, clip))
            }
        }
        guard let start = picked.map(\.clip.start).min(), let end = picked.map(\.clip.end).max(),
              let board = timeline.copy(clipIDs) else { return nil }
        let lowestVideo = picked.filter { $0.address.kind == .video }.map(\.address.index).min()
        let lowestAudio = picked.filter { $0.address.kind == .audio }.map(\.address.index).min()
        let videoSpan = (picked.filter { $0.address.kind == .video }.map(\.address.index).max() ?? 0) - (lowestVideo ?? 0) + 1
        let audioSpan = (picked.filter { $0.address.kind == .audio }.map(\.address.index).max() ?? 0) - (lowestAudio ?? 0) + 1

        let count = timelines.count + 1
        var nested = Timeline(name: name ?? "Nested Sequence \(count)", settings: timeline.settings,
                              videoTrackCount: max(videoSpan, 1), audioTrackCount: max(audioSpan, 1))
        // Keep the clips' own ids inside the nest: nothing else refers to them any more.
        nested.performEdit { inner, journal in
            var placed: [PlacedClip] = []
            // `copy` lists clips in the same order as `picked`, so each item is the clip at the same index.
            for (item, original) in zip(board.items, picked) {
                var clip = item.clip
                clip.id = original.clip.id
                placed.append(PlacedClip(clip, on: TrackAddress(item.kind, item.trackOffset)))
            }
            inner.placeClips(placed, mode: .overwrite, journal: &journal)
            for copied in board.transitions {
                inner.insertTransitionFitting(copied.transition, on: TrackAddress(copied.kind, copied.trackOffset))
            }
        }
        timelines.append(nested)

        let duration = end - start
        let link: UUID? = lowestVideo != nil && lowestAudio != nil ? UUID() : nil
        updateTimeline(timelineID) { outer in
            outer.remove(clipIDs, ripple: false)
            var placed: [PlacedClip] = []
            for (kind, index) in [(TrackKind.video, lowestVideo), (.audio, lowestAudio)] {
                guard let index else { continue }
                var clip = Clip(name: nested.name, content: .nested(timelineID: nested.id), start: start, duration: duration,
                                sourceStart: .zero, sourceLimit: TimeRange(start: .zero, duration: duration))
                clip.linkID = link
                placed.append(PlacedClip(clip, on: TrackAddress(kind, index)))
            }
            outer.place(placed, mode: .overwrite)
        }
        return nested.id
    }
}
