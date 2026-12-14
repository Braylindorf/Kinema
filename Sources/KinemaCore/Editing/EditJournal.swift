// OWNER: W1 (Core)
import Foundation

/// What an editing operation did that the clean-up pass after it needs to know.
///
/// Every operation runs inside `Timeline.performEdit`, which records where each transition sits
/// (which clip ends at its cut, which begins there) before the operation, and afterwards puts each
/// transition back on the same clips, wherever they went. Operations that cut a clip in two say so here,
/// so a transition at the clip's tail follows the tail onto the new right-hand piece.
struct EditJournal {
    /// A clip's tail now belongs to another clip (the right piece of a split): old id → new id.
    var tailSuccessor: [UUID: UUID] = [:]
    /// The link id given to the right-hand pieces of clips with a given link, so pieces cut together
    /// stay linked to each other on each side of the cut.
    var rightLinks: [UUID: UUID] = [:]
    /// Link and group ids that may have lost their other members (clips removed, cut or left behind).
    var linkCandidates: [UUID] = []
    var groupCandidates: [UUID] = []
    /// Check every link (an operation that can't say which, such as removing a track).
    var checkAllLinks = false

    var mayLeaveDanglingLinks: Bool { checkAllLinks || !linkCandidates.isEmpty || !groupCandidates.isEmpty }

    /// Notes that `clip` left the timeline (or was left out), so its partners may now be alone.
    mutating func noteRemoved(_ clip: Clip) {
        if let link = clip.linkID { linkCandidates.append(link) }
        if let group = clip.groupID { groupCandidates.append(group) }
    }

    mutating func linkForRightPiece(of link: UUID?) -> UUID? {
        guard let link else { return nil }
        if let existing = rightLinks[link] { return existing }
        let fresh = UUID()
        rightLinks[link] = fresh
        // The right piece's partner may not be cut, leaving the new link with one clip.
        linkCandidates.append(fresh)
        return fresh
    }
}

extension Timeline {
    /// Runs one editing operation and then repairs what it may have disturbed: transitions follow
    /// their cuts (or are dropped when their cut is gone) and links left with a single member are cleared.
    mutating func performEdit<Result>(_ body: (inout Timeline, inout EditJournal) -> Result) -> Result {
        let anchors = transitionAnchors()
        var journal = EditJournal()
        let result = body(&self, &journal)
        if !anchors.isEmpty { reattachTransitions(anchors, journal: journal) }
        if journal.checkAllLinks { clearDanglingLinks() }
        else if journal.mayLeaveDanglingLinks { clearDanglingLinks(links: journal.linkCandidates, groups: journal.groupCandidates) }
        return result
    }

    mutating func mutateTrack(_ address: TrackAddress, _ body: (inout Track) -> Void) {
        guard tracks(address.kind).indices.contains(address.index) else { return }
        if address.kind == .video { body(&videoTracks[address.index]) } else { body(&audioTracks[address.index]) }
    }

    /// Unlocked tracks whose sync lock is on.
    var syncLockedAddresses: [TrackAddress] {
        trackAddresses.filter { self[$0].map { !$0.isLocked && $0.isSyncLocked } ?? false }
    }

    func isEditable(_ address: TrackAddress) -> Bool { self[address].map { !$0.isLocked } ?? false }

    /// Where every clip is, by id. Built once per operation that needs many lookups.
    func clipIndex() -> [UUID: (address: TrackAddress, index: Int)] {
        var result: [UUID: (address: TrackAddress, index: Int)] = [:]
        result.reserveCapacity(videoTracks.reduce(0) { $0 + $1.clips.count } + audioTracks.reduce(0) { $0 + $1.clips.count })
        forEachClipIdentity { address, index, id, _, _ in result[id] = (address, index) }
        return result
    }

    /// Visits every clip's position, id, link and group, reading the fields in place. (Iterating
    /// `track.clips` by value would copy every 750-byte clip and retain everything it holds.)
    @inline(__always)
    func forEachClipIdentity(_ body: (TrackAddress, Int, UUID, UUID?, UUID?) -> Void) {
        for (kind, list) in [(TrackKind.video, videoTracks), (.audio, audioTracks)] {
            for trackIndex in list.indices {
                list[trackIndex].clips.withUnsafeBufferPointer { clips in
                    for index in clips.indices {
                        body(TrackAddress(kind, trackIndex), index, clips[index].id, clips[index].linkID, clips[index].groupID)
                    }
                }
            }
        }
    }

    /// The ids of every clip whose link is in `links` or whose group is in `groups`.
    func clipIDs(linkedBy links: Set<UUID>, groupedBy groups: Set<UUID> = []) -> Set<UUID> {
        var result = Set<UUID>()
        guard !links.isEmpty || !groups.isEmpty else { return result }
        forEachClipIdentity { _, _, id, link, group in
            if let link, links.contains(link) { result.insert(id) }
            else if let group, groups.contains(group) { result.insert(id) }
        }
        return result
    }

    /// Clears these link and group ids where only one clip still carries them: one pass over the clips
    /// comparing against a handful of ids, instead of counting every link in the timeline.
    mutating func clearDanglingLinks(links: [UUID], groups: [UUID]) {
        let links = Array(Set(links))
        let groups = Array(Set(groups))
        guard links.count + groups.count <= 32 else { clearDanglingLinks(); return }
        var linkCounts = [Int](repeating: 0, count: links.count)
        var groupCounts = [Int](repeating: 0, count: groups.count)
        var linkPlace = [(TrackAddress, Int)?](repeating: nil, count: links.count)
        var groupPlace = [(TrackAddress, Int)?](repeating: nil, count: groups.count)
        forEachClipIdentity { address, index, _, link, group in
            if let link, let i = links.firstIndex(of: link) { linkCounts[i] += 1; linkPlace[i] = (address, index) }
            if let group, let i = groups.firstIndex(of: group) { groupCounts[i] += 1; groupPlace[i] = (address, index) }
        }
        for i in links.indices where linkCounts[i] == 1 {
            if let (address, index) = linkPlace[i] { mutateTrack(address) { $0.clips[index].linkID = nil } }
        }
        for i in groups.indices where groupCounts[i] == 1 {
            if let (address, index) = groupPlace[i] { mutateTrack(address) { $0.clips[index].groupID = nil } }
        }
    }

    /// Clears link and group ids that only one clip still carries.
    mutating func clearDanglingLinks() {
        var linkCounts: [UUID: Int] = [:]
        var groupCounts: [UUID: Int] = [:]
        forEachClipIdentity { _, _, _, link, group in
            if let link { linkCounts[link, default: 0] += 1 }
            if let group { groupCounts[group, default: 0] += 1 }
        }
        let lonelyLinks = Set(linkCounts.filter { $0.value == 1 }.keys)
        let lonelyGroups = Set(groupCounts.filter { $0.value == 1 }.keys)
        guard !lonelyLinks.isEmpty || !lonelyGroups.isEmpty else { return }
        var targets: [(TrackAddress, Int)] = []
        forEachClipIdentity { address, index, _, link, group in
            if link.map(lonelyLinks.contains) ?? false || group.map(lonelyGroups.contains) ?? false { targets.append((address, index)) }
        }
        for (address, index) in targets {
            mutateTrack(address) { track in
                if let link = track.clips[index].linkID, lonelyLinks.contains(link) { track.clips[index].linkID = nil }
                if let group = track.clips[index].groupID, lonelyGroups.contains(group) { track.clips[index].groupID = nil }
            }
        }
    }
}

extension Track {
    /// The index of the first clip that starts at or after `time` (`clips.count` when none does).
    func firstIndex(startingAtOrAfter time: MediaTime) -> Int {
        var low = 0
        var high = clips.count
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].start < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The index of the first clip that ends after `time` (`clips.count` when none does).
    func firstIndex(endingAfter time: MediaTime) -> Int {
        var low = 0
        var high = clips.count
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].end <= time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The clip that ends exactly at `time`, if any.
    func clipIndex(endingAt time: MediaTime) -> Int? {
        let index = firstIndex(endingAfter: time - MediaTime(ticks: 1))
        return index < clips.count && clips[index].end == time ? index : nil
    }

    /// The clip that starts exactly at `time`, if any.
    func clipIndex(startingAt time: MediaTime) -> Int? {
        let index = firstIndex(startingAtOrAfter: time)
        return index < clips.count && clips[index].start == time ? index : nil
    }

    /// The clips that overlap `range`, as an index range.
    func indices(overlapping range: TimeRange) -> Range<Int> {
        let low = firstIndex(endingAfter: range.start)
        var high = low
        while high < clips.count && clips[high].start < range.end { high += 1 }
        return low..<high
    }

    /// Shifts every clip that starts at or after `time` by `delta`.
    mutating func shiftClips(from time: MediaTime, by delta: MediaTime) {
        guard delta.ticks != 0 else { return }
        for index in firstIndex(startingAtOrAfter: time)..<clips.count { clips[index].start += delta }
    }
}
