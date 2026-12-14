// OWNER: Timeline workstream. The few things the timeline panel needs that Core's editing operations
// don't offer as one call. Each is built on Core's operations (`setSpeed`, `move`, `moveTransitionEdge`),
// so the editing rules stay in one place; these only add the panel's gesture limits or a query.
// Everything else the panel does goes straight to Core's `Timeline` operations.
import Foundation
import KinemaCore

extension Timeline {
    // MARK: Rate stretch

    /// Rate Stretch tool: moves one edge of a clip to `time`, changing its speed (Core's `setSpeed`) so the
    /// same source fills the new length. The opposite edge stays put. The edge stops at the neighbouring
    /// clip (of the clip and, with `linked`, of each linked partner), at one frame, and where speed would
    /// leave 1%…10,000%. A held clip doesn't stretch. Returns the time the edge reached.
    ///
    /// Core's `setDuration` keeps the clip's start; a head stretch also needs the start to move, so this
    /// composes `setSpeed` with `move` in the order that never overlaps a neighbour.
    @discardableResult
    mutating func rateStretch(_ clipID: UUID, edge: TrimEdge, to time: MediaTime, linked: Bool) -> MediaTime {
        guard let found = locate(clipID), let track = self[found.address], !track.isLocked else { return time }
        let clip = track.clips[found.index]
        let origin = edge == .head ? clip.start : clip.end
        let span = clip.sourceRange.duration
        guard clip.frameHold == nil, span.ticks > 0 else { return origin }
        let rate = settings.frameRate
        let frame = rate.frameDuration
        let fastest = span.scaled(by: 1.0 / 100)
        let shortest = max(frame, rate.floor(fastest) == fastest ? fastest : rate.time(ofFrame: rate.frameIndex(at: fastest) + 1))
        let longest = max(rate.floor(span.scaled(by: 100)), shortest)
        let ids = linked ? linkedClipIDs(clipID) : [clipID]

        // The room the neighbours leave, for the clip and for every partner moving the same edge.
        var room = MediaTime(ticks: .max / 4)
        for id in ids {
            guard let place = locate(id), let lane = self[place.address] else { continue }
            let other = lane.clips[place.index]
            switch edge {
            case .head:
                let previousEnd = place.index > 0 ? lane.clips[place.index - 1].end : .zero
                room = min(room, other.start - previousEnd)
            case .tail:
                if place.index + 1 < lane.clips.count { room = min(room, lane.clips[place.index + 1].start - other.end) }
            }
        }
        let target: MediaTime
        switch edge {
        case .head: target = max(min(time, clip.end - shortest), clip.end - longest, clip.start - room)
        case .tail: target = min(max(time, clip.start + shortest), clip.start + longest, clip.end + room)
        }
        let duration = edge == .head ? clip.end - target : target - clip.start
        guard target != origin, duration.ticks > 0 else { return origin }
        let speed = Self.speed(fitting: span, into: duration)

        switch edge {
        case .tail:
            setSpeed([clipID], to: speed, ripple: false, linked: linked)
        case .head where target < clip.start:
            // Lengthening to the left: step into the free room first, then let the tail grow back to the end.
            move(ids, by: target - clip.start)
            setSpeed([clipID], to: speed, ripple: false, linked: linked)
        case .head:
            // Shortening: the tail comes in first, then the clip steps right so its end stays put.
            setSpeed([clipID], to: speed, ripple: false, linked: linked)
            move(ids, by: target - clip.start)
        }
        return target
    }

    /// The speed at which `span` of source lasts exactly `duration` on the timeline under Core's rounding
    /// (`setSpeed` floors the new length to whole frames, so a speed a hair too fast would lose a frame).
    static func speed(fitting span: MediaTime, into duration: MediaTime) -> Double {
        var speed = Double(span.ticks) / Double(duration.ticks)
        while Int64((Double(span.ticks) / speed).rounded(.down)) < duration.ticks { speed = speed.nextDown }
        return speed
    }

    // MARK: Transitions

    /// Drags a whole transition along its cut by `delta`, keeping its length: both edges move through
    /// Core's `moveTransitionEdge` (so its limits apply), the leading edge first, and when the trailing
    /// edge stops (the cut must stay inside the transition) the leading edge comes back to keep the length.
    /// Returns the range reached, or nil when there is no such transition or its track is locked.
    @discardableResult
    mutating func moveTransition(_ id: UUID, by delta: MediaTime) -> TimeRange? {
        guard let range = transition(id)?.transition.range else { return nil }
        let length = range.duration
        guard delta.ticks != 0 else { return range }
        if delta < .zero {
            guard let start = moveTransitionEdge(id, edge: .start, to: range.start + delta),
                  let end = moveTransitionEdge(id, edge: .end, to: range.end + (start - range.start)) else { return nil }
            if end - start != length { moveTransitionEdge(id, edge: .start, to: end - length) }
        } else {
            guard let end = moveTransitionEdge(id, edge: .end, to: range.end + delta),
                  let start = moveTransitionEdge(id, edge: .start, to: range.start + (end - range.end)) else { return nil }
            if end - start != length { moveTransitionEdge(id, edge: .end, to: start + length) }
        }
        return transition(id)?.transition.range
    }

    // MARK: Queries

    /// Every edit point (clip start or end) on the given tracks, sorted, without duplicates: what ↑/↓,
    /// Q/W and ⌘D step between. (Core's `snapPoints` also holds markers and In/Out, which these skip.)
    func editPoints(on addresses: [TrackAddress]) -> [MediaTime] {
        var points: Set<MediaTime> = []
        for address in addresses {
            guard let track = self[address] else { continue }
            track.clips.withUnsafeBufferPointer { clips in
                for clip in clips {
                    points.insert(clip.start)
                    points.insert(clip.end)
                }
            }
        }
        return points.sorted()
    }

    /// The clip under `time` on each of `addresses`, in that order.
    func clipsUnder(_ time: MediaTime, on addresses: [TrackAddress]) -> [Clip] {
        addresses.compactMap { self[$0]?.clip(at: time) }
    }
}
