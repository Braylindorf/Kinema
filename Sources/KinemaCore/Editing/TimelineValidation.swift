// OWNER: W1 (Core)
import Foundation

/// One broken rule in a timeline. Every editing operation keeps a valid timeline valid; tests call
/// `Timeline.validate()` after each one.
public enum TimelineIssue: Hashable, Sendable, CustomStringConvertible {
    /// Two clips on a track cover the same time.
    case overlap(TrackAddress, UUID, UUID)
    /// A track's clips are not in order of start.
    case unsorted(TrackAddress, UUID)
    case nonPositiveDuration(TrackAddress, UUID)
    case negativeStart(TrackAddress, UUID)
    /// Speed is not a positive, finite number.
    case invalidSpeed(TrackAddress, UUID)
    /// The same clip id appears more than once.
    case duplicateClipID(UUID)
    /// No clip ends or starts at the transition's cut.
    case transitionWithoutCut(TrackAddress, UUID)
    /// The range is empty, doesn't contain its cut, or reaches past the clips it lies over.
    case transitionOutOfRange(TrackAddress, UUID)
    /// Two transitions on a track overlap or share a cut, or are out of order.
    case transitionsOverlap(TrackAddress, UUID, UUID)
    /// A link id that only one clip carries.
    case danglingLink(UUID)
    /// A group id that only one clip carries.
    case danglingGroup(UUID)
    /// A marker before zero or with a negative duration.
    case invalidMarker(UUID)
    /// The Out mark is before the In mark.
    case invertedInOut

    public var description: String {
        switch self {
        case .overlap(let a, let x, let y): "clips \(x) and \(y) overlap on \(a.kind) \(a.index + 1)"
        case .unsorted(let a, let x): "clip \(x) is out of order on \(a.kind) \(a.index + 1)"
        case .nonPositiveDuration(let a, let x): "clip \(x) on \(a.kind) \(a.index + 1) has no duration"
        case .negativeStart(let a, let x): "clip \(x) on \(a.kind) \(a.index + 1) starts before zero"
        case .invalidSpeed(let a, let x): "clip \(x) on \(a.kind) \(a.index + 1) has an invalid speed"
        case .duplicateClipID(let x): "clip id \(x) is used twice"
        case .transitionWithoutCut(let a, let x): "transition \(x) on \(a.kind) \(a.index + 1) has no cut"
        case .transitionOutOfRange(let a, let x): "transition \(x) on \(a.kind) \(a.index + 1) is out of range"
        case .transitionsOverlap(let a, let x, let y): "transitions \(x) and \(y) overlap on \(a.kind) \(a.index + 1)"
        case .danglingLink(let x): "link \(x) has one clip"
        case .danglingGroup(let x): "group \(x) has one clip"
        case .invalidMarker(let x): "marker \(x) is out of range"
        case .invertedInOut: "the Out mark is before the In mark"
        }
    }
}

extension Timeline {
    /// Every broken invariant, or an empty list when the timeline is valid.
    public func validate() -> [TimelineIssue] {
        var issues: [TimelineIssue] = []
        var seen = Set<UUID>()
        var links: [UUID: Int] = [:]
        var groups: [UUID: Int] = [:]
        for address in trackAddresses {
            guard let track = self[address] else { continue }
            track.clips.withUnsafeBufferPointer { clips in
                for index in clips.indices {
                    let id = clips[index].id
                    let start = clips[index].start
                    if !seen.insert(id).inserted { issues.append(.duplicateClipID(id)) }
                    if clips[index].duration.ticks <= 0 { issues.append(.nonPositiveDuration(address, id)) }
                    if start < .zero { issues.append(.negativeStart(address, id)) }
                    if !(clips[index].speed.isFinite && clips[index].speed > 0) { issues.append(.invalidSpeed(address, id)) }
                    if index > 0 {
                        let previousStart = clips[index - 1].start
                        if start < previousStart { issues.append(.unsorted(address, id)) }
                        else if start < previousStart + clips[index - 1].duration { issues.append(.overlap(address, clips[index - 1].id, id)) }
                    }
                    if let link = clips[index].linkID { links[link, default: 0] += 1 }
                    if let group = clips[index].groupID { groups[group, default: 0] += 1 }
                }
            }
            var previousTransition: ClipTransition?
            for transition in track.transitions {
                let outgoing = track.clipIndex(endingAt: transition.cut).map { track.clips[$0] }
                let incoming = track.clipIndex(startingAt: transition.cut).map { track.clips[$0] }
                if outgoing == nil && incoming == nil {
                    issues.append(.transitionWithoutCut(address, transition.id))
                } else {
                    let range = transition.range
                    let lead = transition.cut - range.start
                    let trail = range.end - transition.cut
                    if range.isEmpty || lead < .zero || trail < .zero
                        || lead > (outgoing?.duration ?? .zero) || trail > (incoming?.duration ?? .zero) {
                        issues.append(.transitionOutOfRange(address, transition.id))
                    }
                }
                if let previousTransition, previousTransition.cut >= transition.cut || previousTransition.range.end > transition.range.start {
                    issues.append(.transitionsOverlap(address, previousTransition.id, transition.id))
                }
                previousTransition = transition
            }
        }
        for (link, count) in links where count < 2 { issues.append(.danglingLink(link)) }
        for (group, count) in groups where count < 2 { issues.append(.danglingGroup(group)) }
        for marker in markers where marker.time < .zero || marker.duration < .zero { issues.append(.invalidMarker(marker.id)) }
        if let inPoint, let outPoint, outPoint < inPoint { issues.append(.invertedInOut) }
        return issues
    }

    /// True when `validate()` finds nothing.
    public var isValid: Bool { validate().isEmpty }
}
