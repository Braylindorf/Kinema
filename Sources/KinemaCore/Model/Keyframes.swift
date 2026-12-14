// OWNER: W1 (Core)
import Foundation

// Keyframe editing helpers. Keyframe times are clip source time (see `Keyframe.time`); the inspector and
// the timeline convert with `Clip.timelineTime(ofSourceTime:)` and `Clip.sourceTime(at:)`.
extension AnimatedValue {
    /// The time of the first keyframe strictly after `time` (Go to Next Keyframe).
    public func nextKeyframeTime(after time: MediaTime) -> MediaTime? {
        keyframes.first { $0.time > time }?.time
    }

    /// The time of the last keyframe strictly before `time`.
    public func previousKeyframeTime(before time: MediaTime) -> MediaTime? {
        keyframes.last { $0.time < time }?.time
    }

    /// Turns animation on or off (the stopwatch). On: a first keyframe is set at `time` holding the
    /// current value. Off: every keyframe goes and the parameter stays at the value it had at `time`.
    public mutating func setAnimated(_ animated: Bool, at time: MediaTime) {
        guard animated != isAnimated else { return }
        if animated {
            keyframes = [Keyframe(time: time, value: base)]
        } else {
            base = value(at: time)
            keyframes = []
        }
    }

    /// Moves the keyframe at `from` to `to`, replacing any keyframe already there. Returns false when no
    /// keyframe is at `from`.
    @discardableResult
    public mutating func moveKeyframe(from: MediaTime, to: MediaTime) -> Bool {
        guard let index = keyframes.firstIndex(where: { $0.time == from }) else { return false }
        guard from != to else { return true }
        var keyframe = keyframes.remove(at: index)
        keyframe.time = to
        setKeyframe(keyframe)
        return true
    }

    /// Moves several keyframes by the same amount (a drag of a keyframe selection). A moved keyframe that
    /// lands on one that stays replaces it.
    public mutating func moveKeyframes(at times: Set<MediaTime>, by delta: MediaTime) {
        retimeKeyframes(at: times) { $0 + delta }
    }

    /// Scales the spacing of keyframes about `pivot` (⌥-dragging the outer keyframes of a selection):
    /// each moves to `pivot + (time − pivot) × factor`. `times` nil = every keyframe.
    public mutating func scaleKeyframes(at times: Set<MediaTime>? = nil, about pivot: MediaTime, by factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        retimeKeyframes(at: times) { pivot + ($0 - pivot).scaled(by: factor) }
    }

    /// Moves keyframes through any mapping of time. Keyframes stay sorted; where two land on one time,
    /// a moved one wins over one that stayed.
    public mutating func retimeKeyframes(at times: Set<MediaTime>? = nil, _ transform: (MediaTime) -> MediaTime) {
        var stayed: [Keyframe] = []
        var moved: [Keyframe] = []
        for keyframe in keyframes {
            if times?.contains(keyframe.time) ?? true {
                var copy = keyframe
                copy.time = transform(keyframe.time)
                moved.append(copy)
            } else { stayed.append(keyframe) }
        }
        var byTime: [MediaTime: Keyframe] = [:]
        for keyframe in stayed { byTime[keyframe.time] = keyframe }
        for keyframe in moved { byTime[keyframe.time] = keyframe }
        keyframes = byTime.values.sorted { $0.time < $1.time }
    }

    /// Removes the keyframes inside `range` (a marquee delete). Removing them all keeps the value at the
    /// range's start, as removing the last keyframe does.
    public mutating func removeKeyframes(in range: TimeRange) {
        let remaining = keyframes.filter { !range.contains($0.time) }
        if remaining.isEmpty, !keyframes.isEmpty { base = value(at: range.start) }
        keyframes = remaining
    }

    /// Sets how the segment leaving the keyframe at `time` travels.
    public mutating func setInterpolation(_ interpolation: Interpolation, at time: MediaTime) {
        guard let index = keyframes.firstIndex(where: { $0.time == time }) else { return }
        keyframes[index].interpolation = interpolation
    }

    /// Sets a keyframe's spatial tangents (the motion path handles of a `.point` parameter).
    public mutating func setSpatialTangents(at time: MediaTime, in incoming: CurvePoint?, out outgoing: CurvePoint?) {
        guard let index = keyframes.firstIndex(where: { $0.time == time }) else { return }
        keyframes[index].spatialIn = incoming
        keyframes[index].spatialOut = outgoing
    }

    /// Gives every `.point` keyframe smooth "auto Bézier" path tangents (Catmull–Rom: each tangent is a
    /// sixth of the vector between its neighbours, the cubic Bézier form of a uniform Catmull–Rom spline),
    /// so a motion path through three or more positions curves through them instead of turning corners.
    public mutating func makeSpatialPathSmooth() {
        guard keyframes.count >= 2 else { return }
        let points = keyframes.map { $0.value.point.map { CurvePoint(x: $0.x, y: $0.y) } }
        guard points.allSatisfy({ $0 != nil }) else { return }
        let p = points.map { $0! }
        for index in keyframes.indices {
            let previous = p[max(index - 1, 0)]
            let next = p[min(index + 1, p.count - 1)]
            let tangent = CurvePoint(x: (next.x - previous.x) / 6, y: (next.y - previous.y) / 6)
            keyframes[index].spatialIn = index == 0 ? nil : CurvePoint(x: -tangent.x, y: -tangent.y)
            keyframes[index].spatialOut = index == keyframes.count - 1 ? nil : tangent
        }
    }
}

/// A cubic Bézier motion path between two position keyframes, travelled at a speed set by the temporal
/// interpolation: progress `t` is the fraction of the path's *length* covered, as in Premiere and After
/// Effects, so a linear keyframe pair moves at constant speed along a curve.
struct SpatialPath {
    let p0: CurvePoint, p1: CurvePoint, p2: CurvePoint, p3: CurvePoint

    init(from start: CurvePoint, out: CurvePoint?, into incoming: CurvePoint?, to end: CurvePoint) {
        p0 = start
        p1 = CurvePoint(x: start.x + (out?.x ?? 0), y: start.y + (out?.y ?? 0))
        p2 = CurvePoint(x: end.x + (incoming?.x ?? 0), y: end.y + (incoming?.y ?? 0))
        p3 = end
    }

    func point(at u: Double) -> CurvePoint {
        let v = 1 - u
        let a = v * v * v, b = 3 * v * v * u, c = 3 * v * u * u, d = u * u * u
        return CurvePoint(x: a * p0.x + b * p1.x + c * p2.x + d * p3.x, y: a * p0.y + b * p1.y + c * p2.y + d * p3.y)
    }

    /// The point `fraction` of the way along the path by arc length (a 64-segment length table, then
    /// linear within the segment: well under a thousandth of a pixel off on a UHD frame).
    func point(atDistanceFraction fraction: Double) -> ParamValue {
        let segments = 64
        // On the stack: this runs per frame for animated positions.
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: segments + 1) { lengths in
            lengths[0] = 0
            var previous = p0
            for index in 1...segments {
                let point = self.point(at: Double(index) / Double(segments))
                lengths[index] = lengths[index - 1] + hypot(point.x - previous.x, point.y - previous.y)
                previous = point
            }
            let total = lengths[segments]
            guard total > 0 else {
                let point = self.point(at: fraction)
                return .point(point.x, point.y)
            }
            let target = min(max(fraction, 0), 1) * total
            var low = 0
            var high = segments
            while high - low > 1 {
                let mid = (low + high) / 2
                if lengths[mid] <= target { low = mid } else { high = mid }
            }
            let span = lengths[high] - lengths[low]
            let within = span > 0 ? (target - lengths[low]) / span : 0
            let point = self.point(at: (Double(low) + within) / Double(segments))
            return .point(point.x, point.y)
        }
    }
}
