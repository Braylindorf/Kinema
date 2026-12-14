// OWNER: W1 (Core)
import Foundation

/// Where a transition sits relative to its cut (Premiere's "Alignment").
public enum TransitionAlignment: String, Codable, CaseIterable, Sendable {
    /// Half before the cut, half after.
    case center
    /// Begins at the cut and runs into the incoming clip (the outgoing clip's tail handle plays under it).
    case startAtCut
    /// Ends at the cut, running over the end of the outgoing clip (the incoming clip's head handle plays under it).
    case endAtCut
}

/// One edge of a transition, for changing its duration by dragging.
public enum TransitionEdge: Sendable {
    case start, end
}

// Rules every transition keeps after every operation (`Timeline.validate` checks them):
//
// - It belongs to a cut: the outgoing clip ends there and/or the incoming clip starts there. When the
//   operation separates the two clips, or removes the only clip it belonged to, the transition goes.
// - `range.start <= cut <= range.end`, and it is never empty.
// - The part before the cut lies over the outgoing clip (or is empty at a free head); the part after it
//   lies over the incoming clip (or is empty at a free tail).
// - The part before the cut needs the incoming clip's head handle and the part after it the outgoing
//   clip's tail handle. A transition that fitted its handles keeps fitting them: when a trim or slip
//   shrinks a handle, the transition shrinks with it. (A transition created where the clips have no
//   handles at all repeats the edge frames, as Premiere does; see `addTransition`.)
// - Transitions on one track never overlap each other.
struct TransitionAnchor {
    var transition: ClipTransition
    var address: TrackAddress
    var outgoing: UUID?
    var incoming: UUID?
    /// Where the clips were, as a first place to look afterwards.
    var outgoingIndex: Int?
    var incomingIndex: Int?
    var lead: MediaTime
    var trail: MediaTime
    var leadFits: Bool
    var trailFits: Bool
}

extension Clip {
    /// Timeline time available before the clip's first frame (unlimited without a source limit).
    var headHandle: MediaTime { max(start - earliestStart, .zero) }
    /// Timeline time available after the clip's last frame.
    var tailHandle: MediaTime { max(latestEnd - end, .zero) }
}

extension Timeline {
    // MARK: Public API

    /// Adds a transition at the edit point `cut` with the given alignment, replacing any already there.
    ///
    /// Between two clips the transition is placed by `alignment` and shortened to the handles available
    /// (Premiere's "insufficient media" rule: when a centred transition lacks media on one side it moves
    /// toward the side that has it). When neither clip has any handle the transition is kept at the
    /// requested length and its sides repeat their edge frames. At a clip's free edge the transition lies
    /// inside that clip whatever the alignment. Returns its id, or nil when no clip edge is at `cut` or
    /// the track is locked.
    @discardableResult
    public mutating func addTransition(typeID: String, at cut: MediaTime, on address: TrackAddress, duration: MediaTime,
                                       alignment: TransitionAlignment, params: [String: ParamValue] = [:]) -> UUID? {
        guard let track = self[address], !track.isLocked, duration.ticks > 0 else { return nil }
        let outgoing = track.clipIndex(endingAt: cut).map { track.clips[$0] }
        let incoming = track.clipIndex(startingAt: cut).map { track.clips[$0] }
        guard let (lead, trail) = Self.transitionSides(duration: duration, alignment: alignment,
                                                       outgoing: outgoing, incoming: incoming) else { return nil }
        let transition = ClipTransition(typeID: typeID, cut: cut, range: TimeRange(start: cut - lead, end: cut + trail), params: params)
        mutateTrack(address) { track in
            track.transitions.removeAll { $0.cut == cut }
            let index = track.transitions.firstIndex { $0.cut > cut } ?? track.transitions.count
            track.transitions.insert(transition, at: index)
        }
        resolveTransitionOverlaps(on: address, keeping: transition.id)
        return self[address]?.transitions.contains { $0.id == transition.id } == true ? transition.id : nil
    }

    /// The transition with this id and the track it is on.
    public func transition(_ id: UUID) -> (address: TrackAddress, transition: ClipTransition)? {
        for address in trackAddresses {
            if let transition = self[address]?.transitions.first(where: { $0.id == id }) { return (address, transition) }
        }
        return nil
    }

    /// How a transition sits on its cut: centred when it extends both ways, otherwise the side it is on.
    public func alignment(ofTransition id: UUID) -> TransitionAlignment? {
        guard let transition = transition(id)?.transition else { return nil }
        if transition.range.start == transition.cut { return .startAtCut }
        if transition.range.end == transition.cut { return .endAtCut }
        return .center
    }

    /// Changes a transition's duration, keeping its alignment, within the handles available.
    /// Returns the duration it reached (nil when there is no such transition or its track is locked).
    @discardableResult
    public mutating func setTransitionDuration(_ id: UUID, to duration: MediaTime, alignment: TransitionAlignment? = nil) -> MediaTime? {
        guard let (address, transition) = self.transition(id), isEditable(address), duration.ticks > 0,
              let track = self[address] else { return nil }
        let outgoing = track.clipIndex(endingAt: transition.cut).map { track.clips[$0] }
        let incoming = track.clipIndex(startingAt: transition.cut).map { track.clips[$0] }
        let lead = transition.cut - transition.range.start
        let trail = transition.range.end - transition.cut
        let chosen: TransitionAlignment
        if let alignment { chosen = alignment }
        else if lead.ticks == 0 { chosen = .startAtCut }
        else if trail.ticks == 0 { chosen = .endAtCut }
        else { chosen = .center }
        // Keep the current balance for a centred transition that isn't exactly centred.
        var sides = Self.transitionSides(duration: duration, alignment: chosen, outgoing: outgoing, incoming: incoming)
        if alignment == nil, chosen == .center, lead + trail > .zero, let found = sides {
            let ratio = Double(lead.ticks) / Double((lead + trail).ticks)
            let wantLead = duration.scaled(by: ratio)
            let maxLead = Self.maxLead(outgoing: outgoing, incoming: incoming)
            let maxTrail = Self.maxTrail(outgoing: outgoing, incoming: incoming)
            let newLead = min(wantLead, maxLead)
            let newTrail = min(duration - newLead, maxTrail)
            sides = newLead + newTrail > .zero ? (newLead, newTrail) : found
        }
        guard let (newLead, newTrail) = sides else { return nil }
        replaceTransitionRange(id, on: address, with: TimeRange(start: transition.cut - newLead, end: transition.cut + newTrail))
        return self.transition(id).map { $0.transition.range.duration }
    }

    /// Drags one edge of a transition to `time` (the other edge stays), within the clips it joins.
    /// A side may run past its clip's handle: the clip's edge frame then repeats ("insufficient media").
    /// Returns where the edge ended up.
    @discardableResult
    public mutating func moveTransitionEdge(_ id: UUID, edge: TransitionEdge, to time: MediaTime) -> MediaTime? {
        guard let (address, transition) = self.transition(id), isEditable(address), let track = self[address] else { return nil }
        let outgoing = track.clipIndex(endingAt: transition.cut).map { track.clips[$0] }
        let incoming = track.clipIndex(startingAt: transition.cut).map { track.clips[$0] }
        let minimum = MediaTime(ticks: 1)
        var range = transition.range
        switch edge {
        case .start:
            let maxLead = Self.maxLead(outgoing: outgoing, incoming: incoming, allowHold: true)
            let low = transition.cut - maxLead
            let high = min(transition.cut, range.end - minimum)
            range = TimeRange(start: min(max(time, low), high), end: range.end)
        case .end:
            let maxTrail = Self.maxTrail(outgoing: outgoing, incoming: incoming, allowHold: true)
            let high = transition.cut + maxTrail
            let low = max(transition.cut, range.start + minimum)
            range = TimeRange(start: range.start, end: max(min(time, high), low))
        }
        replaceTransitionRange(id, on: address, with: range)
        return edge == .start ? range.start : range.end
    }

    // MARK: Sides and limits

    /// The longest the part before the cut may be: it lies over the outgoing clip and needs the incoming
    /// clip's head handle. `allowHold` drops the handle limit (a side may repeat its edge frame).
    static func maxLead(outgoing: Clip?, incoming: Clip?, allowHold: Bool = false) -> MediaTime {
        guard let outgoing else { return .zero }
        guard let incoming, !allowHold else { return outgoing.duration }
        return min(outgoing.duration, incoming.headHandle)
    }

    static func maxTrail(outgoing: Clip?, incoming: Clip?, allowHold: Bool = false) -> MediaTime {
        guard let incoming else { return .zero }
        guard let outgoing, !allowHold else { return incoming.duration }
        return min(incoming.duration, outgoing.tailHandle)
    }

    /// The parts before and after the cut for a new transition of `duration`, or nil when there is no clip.
    static func transitionSides(duration: MediaTime, alignment: TransitionAlignment, outgoing: Clip?,
                                incoming: Clip?) -> (lead: MediaTime, trail: MediaTime)? {
        switch (outgoing, incoming) {
        case (nil, nil):
            return nil
        case (let a?, nil):
            return (min(duration, a.duration), .zero)
        case (nil, let b?):
            return (.zero, min(duration, b.duration))
        case (let a?, let b?):
            let maxLead = min(a.duration, b.headHandle)
            let maxTrail = min(b.duration, a.tailHandle)
            var lead: MediaTime
            var trail: MediaTime
            switch alignment {
            case .center:
                lead = MediaTime(ticks: duration.ticks / 2)
                trail = duration - lead
            case .startAtCut:
                lead = .zero
                trail = duration
            case .endAtCut:
                lead = duration
                trail = .zero
            }
            if maxLead + maxTrail == .zero {
                // No media beyond either edge: repeat the edge frames, bounded by the clips themselves.
                return (min(lead, a.duration), min(trail, b.duration))
            }
            if alignment == .center {
                // Move what one side lacks to the other side, so the duration holds where media allows.
                if lead > maxLead { trail += lead - maxLead; lead = maxLead }
                if trail > maxTrail { lead = min(lead + trail - maxTrail, maxLead); trail = maxTrail }
            }
            lead = min(lead, maxLead)
            trail = min(trail, maxTrail)
            guard lead + trail > .zero else {
                // The chosen side has no media; fall back to the side that has.
                return maxTrail > .zero ? (.zero, min(duration, maxTrail)) : (min(duration, maxLead), .zero)
            }
            return (lead, trail)
        }
    }

    mutating func replaceTransitionRange(_ id: UUID, on address: TrackAddress, with range: TimeRange) {
        mutateTrack(address) { track in
            guard let index = track.transitions.firstIndex(where: { $0.id == id }) else { return }
            track.transitions[index].range = range
        }
        resolveTransitionOverlaps(on: address, keeping: id)
    }

    /// Shortens neighbours that overlap `id` (or, without `id`, each later one) so no two transitions overlap.
    mutating func resolveTransitionOverlaps(on address: TrackAddress, keeping id: UUID? = nil) {
        mutateTrack(address) { track in
            guard track.transitions.count > 1 else { return }
            var list = track.transitions
            var index = 0
            while index + 1 < list.count {
                var a = list[index]
                var b = list[index + 1]
                let excess = a.range.end - b.range.start
                if excess > .zero {
                    if b.id != id {
                        // Take the overlap from the later transition's part before its cut first.
                        let fromB = min(excess, b.cut - b.range.start)
                        b.range = TimeRange(start: b.range.start + fromB, end: b.range.end)
                    }
                    // Whatever is left comes off the earlier one's part after its cut.
                    let newEnd = max(min(a.range.end, b.range.start), a.cut)
                    a.range = TimeRange(start: a.range.start, end: newEnd)
                    if b.range.start < a.range.end { b.range = TimeRange(start: a.range.end, end: max(b.range.end, a.range.end)) }
                    list[index] = a
                    list[index + 1] = b
                }
                index += 1
            }
            list.removeAll { $0.range.isEmpty }
            track.transitions = list
        }
    }

    // MARK: Following cuts through an edit

    func transitionAnchors() -> [TransitionAnchor] {
        var anchors: [TransitionAnchor] = []
        for address in trackAddresses {
            guard let track = self[address], !track.transitions.isEmpty, !track.isLocked else { continue }
            track.clips.withUnsafeBufferPointer { clips in
                for transition in track.transitions {
                    let outgoingIndex = track.clipIndex(endingAt: transition.cut)
                    let incomingIndex = track.clipIndex(startingAt: transition.cut)
                    let lead = transition.cut - transition.range.start
                    let trail = transition.range.end - transition.cut
                    anchors.append(TransitionAnchor(
                        transition: transition, address: address, outgoing: outgoingIndex.map { clips[$0].id },
                        incoming: incomingIndex.map { clips[$0].id }, outgoingIndex: outgoingIndex, incomingIndex: incomingIndex,
                        lead: lead, trail: trail,
                        leadFits: incomingIndex.map { lead <= clips[$0].headHandle } ?? false,
                        trailFits: outgoingIndex.map { trail <= clips[$0].tailHandle } ?? false))
                }
            }
        }
        return anchors
    }

    /// Reads a track's clips in place (no copy of the track or its clips).
    @inline(__always)
    func withClips<R>(_ address: TrackAddress, _ body: (UnsafeBufferPointer<Clip>) -> R) -> R {
        address.kind == .video ? videoTracks[address.index].clips.withUnsafeBufferPointer(body)
                               : audioTracks[address.index].clips.withUnsafeBufferPointer(body)
    }

    /// Puts every anchored transition back on its clips after an operation, drops the ones whose cut is
    /// gone, and fits the rest to the clips' new lengths and handles. Tracks whose transitions all come
    /// out unchanged are left untouched.
    mutating func reattachTransitions(_ anchors: [TransitionAnchor], journal: EditJournal) {
        // Most clips are where they were or a place or two along (a split or removal before them on the
        // same track); look there first and build the full index only when something moved further.
        var index: [UUID: (address: TrackAddress, index: Int)]?
        func find(_ id: UUID?, near address: TrackAddress, _ hint: Int?) -> (address: TrackAddress, index: Int)? {
            guard let id else { return nil }
            if let hint, tracks(address.kind).indices.contains(address.index) {
                let found: Int? = withClips(address) { clips in
                    for offset in 0..<5 {
                        let candidate = hint + (offset % 2 == 0 ? offset / 2 : -(offset + 1) / 2)
                        if candidate >= 0 && candidate < clips.count && clips[candidate].id == id { return candidate }
                    }
                    return nil
                }
                if let found { return (address, found) }
            }
            if index == nil { index = clipIndex() }
            return index![id]
        }
        func follow(_ id: UUID?) -> UUID? {
            guard var id else { return nil }
            var guardCount = 0
            while let next = journal.tailSuccessor[id], guardCount < 64 { id = next; guardCount += 1 }
            return id
        }
        struct Side { var duration: MediaTime; var headHandle: MediaTime; var tailHandle: MediaTime }
        var placed: [TrackAddress: [ClipTransition]] = [:]
        var changedTracks = Set<TrackAddress>()
        for anchor in anchors {
            let outFound = find(follow(anchor.outgoing), near: anchor.address, anchor.outgoingIndex)
            let inFound = find(anchor.incoming, near: anchor.address, anchor.incomingIndex)
            // The track, the cut, and what the fit needs from each side, read in place.
            let resolved: (address: TrackAddress, cut: MediaTime, outgoing: Side?, incoming: Side?)? = {
                func side(_ clips: UnsafeBufferPointer<Clip>, _ i: Int) -> Side {
                    Side(duration: clips[i].duration, headHandle: clips[i].headHandle, tailHandle: clips[i].tailHandle)
                }
                switch (outFound, inFound) {
                case (let a?, let b?):
                    guard a.address == b.address, b.index == a.index + 1 else { return nil }
                    return withClips(a.address) { clips in
                        guard clips[a.index].end == clips[b.index].start else { return nil }
                        return (a.address, clips[b.index].start, side(clips, a.index), side(clips, b.index))
                    }
                case (let a?, nil):
                    guard anchor.incoming == nil else { return nil }
                    return withClips(a.address) { clips in
                        let cut = clips[a.index].end
                        let next = a.index + 1 < clips.count && clips[a.index + 1].start == cut ? side(clips, a.index + 1) : nil
                        return (a.address, cut, side(clips, a.index), next)
                    }
                case (nil, let b?):
                    guard anchor.outgoing == nil else { return nil }
                    return withClips(b.address) { clips in
                        let cut = clips[b.index].start
                        let previous = b.index > 0 && clips[b.index - 1].end == cut ? side(clips, b.index - 1) : nil
                        return (b.address, cut, previous, side(clips, b.index))
                    }
                case (nil, nil):
                    return nil
                }
            }()
            guard let resolved, isEditable(resolved.address) || resolved.address == anchor.address else {
                changedTracks.insert(anchor.address)
                continue
            }
            var lead = min(anchor.lead, resolved.outgoing?.duration ?? .zero)
            var trail = min(anchor.trail, resolved.incoming?.duration ?? .zero)
            if anchor.leadFits, let incoming = resolved.incoming { lead = min(lead, incoming.headHandle) }
            if anchor.trailFits, let outgoing = resolved.outgoing { trail = min(trail, outgoing.tailHandle) }
            guard lead + trail > .zero else {
                changedTracks.insert(anchor.address)
                continue
            }
            var transition = anchor.transition
            transition.cut = resolved.cut
            transition.range = TimeRange(start: resolved.cut - lead, end: resolved.cut + trail)
            if resolved.address != anchor.address || transition != anchor.transition {
                changedTracks.insert(anchor.address)
                changedTracks.insert(resolved.address)
            }
            placed[resolved.address, default: []].append(transition)
        }
        guard !changedTracks.isEmpty else { return }
        // Changed tracks lose their anchored transitions and take the ones placed on them now.
        let anchoredIDs = Set(anchors.filter { changedTracks.contains($0.address) }.map(\.transition.id))
        for address in changedTracks {
            mutateTrack(address) { track in
                var list = track.transitions.filter { !anchoredIDs.contains($0.id) }
                list += placed[address] ?? []
                list.sort { $0.cut < $1.cut }
                // At most one per cut: the first wins.
                var unique: [ClipTransition] = []
                unique.reserveCapacity(list.count)
                for transition in list where unique.last?.cut != transition.cut { unique.append(transition) }
                track.transitions = unique
            }
            resolveTransitionOverlaps(on: address)
        }
    }
}
