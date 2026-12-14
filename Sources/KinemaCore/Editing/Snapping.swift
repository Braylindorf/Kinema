// OWNER: W1 (Core)
import Foundation

/// What dragged edges and the playhead may snap to.
public struct SnapTargets: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let clipEdges = SnapTargets(rawValue: 1 << 0)
    /// Marker times, and the ends of duration markers.
    public static let markers = SnapTargets(rawValue: 1 << 1)
    public static let playhead = SnapTargets(rawValue: 1 << 2)
    public static let inOut = SnapTargets(rawValue: 1 << 3)
    /// Keyframes of the clips passed as `keyframeClips`.
    public static let keyframes = SnapTargets(rawValue: 1 << 4)
    /// The start of the timeline.
    public static let zero = SnapTargets(rawValue: 1 << 5)

    public static let all: SnapTargets = [.clipEdges, .markers, .playhead, .inOut, .keyframes, .zero]
}

/// A snap: the corrected drag delta and where to draw the snap line.
public struct SnapResult: Hashable, Sendable {
    /// The delta to apply instead of the raw one.
    public var delta: MediaTime
    /// The time the snapped edge lands on (the snap line).
    public var line: MediaTime
    /// Which of the dragged edges (its time before the drag) snapped.
    public var edge: MediaTime
}

extension Timeline {
    /// Snaps a drag: `edges` are the dragged edges' times before the drag, `delta` the raw drag. Finds the
    /// snap target nearest to any dragged edge within `tolerance` (convert the panel's pixel tolerance to
    /// time at the current zoom) and returns the delta that lands that edge on it, or nil when nothing is
    /// close. Clips in `excluding` (the ones being dragged) contribute no edges. Looks only at clips near
    /// the edges (binary search per track), so it is cheap on every mouse move.
    public func snap(edges: [MediaTime], delta: MediaTime, tolerance: MediaTime, excluding: Set<UUID> = [],
                     playhead: MediaTime? = nil, keyframeClips: Set<UUID> = [], targets: SnapTargets = .all) -> SnapResult? {
        guard !edges.isEmpty, tolerance >= .zero else { return nil }
        var best: SnapResult?
        var bestDistance = Int64.max
        func consider(_ point: MediaTime) {
            for edge in edges {
                let moved = edge + delta
                let distance = abs((point - moved).ticks)
                // Ties go to the earliest edge given, so a drag snaps the same way on every mouse move.
                if distance <= tolerance.ticks, distance < bestDistance {
                    bestDistance = distance
                    best = SnapResult(delta: delta + (point - moved), line: point, edge: edge)
                }
            }
        }
        if targets.contains(.zero) { consider(.zero) }
        if targets.contains(.playhead), let playhead { consider(playhead) }
        if targets.contains(.inOut) {
            if let inPoint { consider(inPoint) }
            if let outPoint { consider(outPoint) }
        }
        if targets.contains(.markers) {
            for marker in markers {
                consider(marker.time)
                if marker.duration > .zero { consider(marker.time + marker.duration) }
            }
        }
        if targets.contains(.clipEdges) {
            let low = (edges.min() ?? .zero) + delta - tolerance
            let high = (edges.max() ?? .zero) + delta + tolerance
            for track in videoTracks + audioTracks where !track.clips.isEmpty {
                var index = track.firstIndex(endingAfter: low - MediaTime(ticks: 1))
                while index < track.clips.count, track.clips[index].start <= high {
                    let clip = track.clips[index]
                    if !excluding.contains(clip.id) {
                        consider(clip.start)
                        consider(clip.end)
                    }
                    index += 1
                }
            }
        }
        if targets.contains(.keyframes), !keyframeClips.isEmpty {
            for id in keyframeClips {
                guard let clip = clip(id) else { continue }
                for time in clip.keyframeTimelineTimes() { consider(time) }
            }
        }
        return best
    }
}

extension Clip {
    /// The timeline times of every keyframe on this clip's transform, sound and effects that falls
    /// inside the clip, sorted, without duplicates.
    public func keyframeTimelineTimes() -> [MediaTime] {
        var values: [AnimatedValue] = [transform.position, transform.scale, transform.rotation, transform.anchor, transform.opacity,
                                       transform.cropLeft, transform.cropTop, transform.cropRight, transform.cropBottom, volume, pan]
        for effect in effects { values.append(contentsOf: effect.params.values) }
        var times = Set<MediaTime>()
        for value in values where value.isAnimated {
            for keyframe in value.keyframes {
                let time = timelineTime(ofSourceTime: keyframe.time)
                if time >= start && time <= end { times.insert(time) }
            }
        }
        return times.sorted()
    }
}
