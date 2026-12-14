// OWNER: Timeline workstream. What is under a point in the clip area: which clip and which part of it,
// which transition, which cut, which gap. Pure: a function of the layout, the timeline and the point.
import CoreGraphics
import Foundation
import KinemaCore

public enum ClipZone: Hashable, Sendable {
    case body
    /// Near the clip's start or end edge.
    case head, tail
    /// The square fade handle at the top of an audio clip's start or end.
    case fadeIn, fadeOut
    /// On the clip's volume (audio) or opacity (video) rubber band; `keyframe` is the index of the
    /// keyframe under the point, if any.
    case rubberBand(keyframe: Int?)
}

public enum TransitionZone: Hashable, Sendable {
    case body, head, tail
}

public enum TimelineHit: Hashable, Sendable {
    case clip(id: UUID, address: TrackAddress, zone: ClipZone)
    case transition(id: UUID, address: TrackAddress, zone: TransitionZone)
    /// Empty track time between two clips (or before the first). `range` is the gap.
    case gap(address: TrackAddress, range: TimeRange)
    /// Past the last clip of a track.
    case emptyTrack(address: TrackAddress)
    case divider
    case none

    public var clipID: UUID? { if case .clip(let id, _, _) = self { id } else { nil } }
    public var address: TrackAddress? {
        switch self {
        case .clip(_, let address, _), .transition(_, let address, _), .gap(let address, _), .emptyTrack(let address): address
        case .divider, .none: nil
        }
    }
}

/// An edit point: where one clip ends and/or the next begins on a track.
public struct TimelineEditPoint: Hashable, Sendable {
    public var address: TrackAddress
    public var time: MediaTime
    public var outgoing: UUID?
    public var incoming: UUID?
}

public struct TimelineHitTester {
    public var layout: TimelineLayout
    public var timeline: Timeline
    /// Show and hit rubber bands (audio volume always; video opacity when the Pen tool is active or the
    /// opacity is animated).
    public var showsVideoRubberBands: Bool

    public init(layout: TimelineLayout, timeline: Timeline, showsVideoRubberBands: Bool = false) {
        self.layout = layout
        self.timeline = timeline
        self.showsVideoRubberBands = showsVideoRubberBands
    }

    public func hit(_ point: CGPoint) -> TimelineHit {
        if layout.dividerRect.contains(point) { return .divider }
        guard let address = layout.address(atY: point.y), let track = timeline[address] else { return .none }
        let time = layout.time(atX: point.x)
        let row = layout.rowRect(for: address)

        // Transitions sit over the cut, in the lower part of the row: they win over clip edges there.
        if point.y >= row.midY - row.height * 0.1 {
            for transition in track.transitions {
                let x0 = layout.x(for: transition.range.start)
                let x1 = layout.x(for: transition.range.end)
                guard point.x >= x0 - 2, point.x <= x1 + 2 else { continue }
                let tolerance = TimelineLayout.edgeTolerance(forWidth: x1 - x0) * 0.75
                let zone: TransitionZone = point.x <= x0 + tolerance ? .head : point.x >= x1 - tolerance ? .tail : .body
                return .transition(id: transition.id, address: address, zone: zone)
            }
        }

        // Clip edges: look at the clip under the point and its neighbours, so an edge just outside a clip
        // still grabs it.
        let clips = track.clips
        let probe = TimelineLayout.visibleClipIndices(track, in: TimeRange(start: layout.time(atX: point.x - Theme.Timeline.edgeTolerance),
                                                                           end: layout.time(atX: point.x + Theme.Timeline.edgeTolerance) + MediaTime(ticks: 1)))
        var best: (id: UUID, zone: ClipZone, distance: CGFloat)?
        for index in probe {
            let clip = clips[index]
            let rect = layout.clipRect(start: clip.start, end: clip.end, on: address)
            let tolerance = TimelineLayout.edgeTolerance(forWidth: rect.width)
            let headDistance = abs(point.x - rect.minX)
            let tailDistance = abs(point.x - rect.maxX)
            // On a cut, the side the pointer is on decides: right of the cut → the incoming head.
            if headDistance <= tolerance, point.x >= rect.minX - (index > 0 && clips[index - 1].end == clip.start ? 0 : tolerance) {
                if best == nil || headDistance < best!.distance { best = (clip.id, .head, headDistance) }
            }
            if tailDistance <= tolerance, point.x <= rect.maxX + (index + 1 < clips.count && clips[index + 1].start == clip.end ? 0 : tolerance) {
                if best == nil || tailDistance < best!.distance { best = (clip.id, .tail, tailDistance) }
            }
        }

        if let index = track.clipIndex(at: time) {
            let clip = clips[index]
            let rect = layout.clipRect(start: clip.start, end: clip.end, on: address)
            if let zone = handleZone(clip, rect: rect, address: address, point: point) {
                return .clip(id: clip.id, address: address, zone: zone)
            }
            if let best { return .clip(id: best.id, address: address, zone: best.zone) }
            if let band = rubberBandZone(clip, rect: rect, address: address, point: point) {
                return .clip(id: clip.id, address: address, zone: band)
            }
            return .clip(id: clip.id, address: address, zone: .body)
        }
        if let best { return .clip(id: best.id, address: address, zone: best.zone) }

        // A gap: from the previous clip's end to the next clip's start.
        let next = clips.firstIndex { $0.start > time }
        guard let next else { return .emptyTrack(address: address) }
        let gapStart = next > 0 ? clips[next - 1].end : .zero
        return .gap(address: address, range: TimeRange(start: gapStart, end: clips[next].start))
    }

    private func handleZone(_ clip: Clip, rect: CGRect, address: TrackAddress, point: CGPoint) -> ClipZone? {
        guard address.kind == .audio, rect.width >= Theme.Timeline.handleSize * 4 else { return nil }
        let size = Theme.Timeline.handleSize + 4
        guard point.y <= rect.minY + size else { return nil }
        let inX = rect.minX + layout.width(of: clip.fadeIn)
        let outX = rect.maxX - layout.width(of: clip.fadeOut)
        if abs(point.x - inX) <= size / 2 + 1, point.x >= rect.minX + 2 || clip.fadeIn.ticks > 0 { return .fadeIn }
        if abs(point.x - outX) <= size / 2 + 1, point.x <= rect.maxX - 2 || clip.fadeOut.ticks > 0 { return .fadeOut }
        return nil
    }

    private func rubberBandZone(_ clip: Clip, rect: CGRect, address: TrackAddress, point: CGPoint) -> ClipZone? {
        guard let band = RubberBand(clip: clip, kind: address.kind, rect: rect, layout: layout),
              address.kind == .audio || showsVideoRubberBands || band.value.isAnimated else { return nil }
        for (index, keyframe) in band.value.keyframes.enumerated() {
            let p = band.point(for: keyframe)
            if abs(p.x - point.x) <= 5, abs(p.y - point.y) <= 5 { return .rubberBand(keyframe: index) }
        }
        let y = band.y(at: layout.time(atX: point.x))
        return abs(y - point.y) <= 4 ? .rubberBand(keyframe: nil) : nil
    }

    // MARK: Edit points

    /// The edit point nearest `point` on its track within the edge tolerance, if any.
    public func editPoint(near point: CGPoint) -> TimelineEditPoint? {
        guard let address = layout.address(atY: point.y), let track = timeline[address] else { return nil }
        let time = layout.time(atX: point.x)
        var best: (TimelineEditPoint, CGFloat)?
        let probe = TimelineLayout.visibleClipIndices(track, in: TimeRange(start: time - layout.duration(ofWidth: 40), end: time + layout.duration(ofWidth: 40)))
        for index in probe {
            let clip = track.clips[index]
            for (edgeTime, isHead) in [(clip.start, true), (clip.end, false)] {
                let distance = abs(layout.x(for: edgeTime) - point.x)
                let tolerance = TimelineLayout.edgeTolerance(forWidth: layout.width(of: clip.duration)) * 1.5
                guard distance <= tolerance, best.map({ distance < $0.1 }) ?? true else { continue }
                let previous = index > 0 ? track.clips[index - 1] : nil
                let next = index + 1 < track.clips.count ? track.clips[index + 1] : nil
                let edit = isHead
                    ? TimelineEditPoint(address: address, time: edgeTime, outgoing: previous?.end == edgeTime ? previous?.id : nil, incoming: clip.id)
                    : TimelineEditPoint(address: address, time: edgeTime, outgoing: clip.id, incoming: next?.start == edgeTime ? next?.id : nil)
                best = (edit, distance)
            }
        }
        return best?.0
    }

    /// The clips whose bodies intersect `rect` (the marquee), on visible rows.
    public func clips(in rect: CGRect) -> Set<UUID> {
        var result: Set<UUID> = []
        let range = TimeRange(start: layout.time(atX: rect.minX), end: layout.time(atX: rect.maxX) + MediaTime(ticks: 1))
        for address in timeline.trackAddresses {
            let row = layout.rowRect(for: address).intersection(layout.region(for: address.kind))
            guard !row.isNull, row.maxY > rect.minY, row.minY < rect.maxY, let track = timeline[address] else { continue }
            for index in TimelineLayout.visibleClipIndices(track, in: range) { result.insert(track.clips[index].id) }
        }
        return result
    }
}

/// A clip's volume (audio, dB) or opacity (video, 0…1) drawn as a line across its body.
public struct RubberBand {
    public var clip: Clip
    public var kind: TrackKind
    public var rect: CGRect
    public var layout: TimelineLayout

    public static let maxVolume = 6.0

    public init?(clip: Clip, kind: TrackKind, rect: CGRect, layout: TimelineLayout) {
        // The band lives below the name strip; rows too short for it have none.
        guard rect.height >= 24 else { return nil }
        self.clip = clip
        self.kind = kind
        self.rect = rect
        self.layout = layout
    }

    public var value: AnimatedValue { kind == .audio ? clip.volume : clip.transform.opacity }

    /// The band's vertical extent.
    public var bandRect: CGRect {
        CGRect(x: rect.minX, y: rect.minY + Theme.Timeline.clipNameHeight + 2, width: rect.width,
               height: max(rect.height - Theme.Timeline.clipNameHeight - 5, 1))
    }

    /// 0…1 position of a value (1 = top).
    public func position(of value: Double) -> Double {
        if kind == .audio {
            // Amplitude on a square-root scale: 0 dB sits about 70% up, −∞ at the bottom, +6 dB at the top.
            let amplitude = Decibels.toLinear(value) / Decibels.toLinear(Self.maxVolume)
            return min(max(amplitude, 0), 1).squareRoot()
        }
        return min(max(value, 0), 1)
    }

    public func value(atPosition position: Double) -> Double {
        let p = min(max(position, 0), 1)
        if kind == .audio {
            let amplitude = p * p * Decibels.toLinear(Self.maxVolume)
            return max(Decibels.fromLinear(amplitude), -120)
        }
        return p
    }

    public func y(forValue value: Double) -> CGFloat {
        let band = bandRect
        return band.maxY - CGFloat(position(of: value)) * band.height
    }

    public func value(atY y: CGFloat) -> Double {
        let band = bandRect
        return value(atPosition: Double((band.maxY - y) / band.height))
    }

    /// The band's y at timeline time `time`.
    public func y(at time: MediaTime) -> CGFloat {
        y(forValue: value.value(at: clip.sourceTime(at: time)).number ?? (kind == .audio ? 0 : 1))
    }

    /// Where a keyframe (stored in clip source time) is drawn.
    public func point(for keyframe: Keyframe) -> CGPoint {
        let timelineTime = clip.timelineTime(ofSourceTime: keyframe.time)
        return CGPoint(x: layout.x(for: timelineTime), y: y(forValue: keyframe.value.number ?? 0))
    }
}
