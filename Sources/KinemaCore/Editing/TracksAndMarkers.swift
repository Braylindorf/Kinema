// OWNER: W1 (Core)
import Foundation

// MARK: - Tracks

extension Timeline {
    /// Inserts an empty track of `kind` at `index` (0 = V1 / A1, the count = above the others) and
    /// returns its address. Tracks still named by their position ("V2") are renamed to their new position.
    @discardableResult
    public mutating func insertTrack(_ kind: TrackKind, at index: Int, name: String? = nil) -> TrackAddress {
        let position = min(max(index, 0), tracks(kind).count)
        let track = Track(kind: kind, name: name ?? "")
        if kind == .video { videoTracks.insert(track, at: position) } else { audioTracks.insert(track, at: position) }
        renumberDefaultTrackNames(kind, unnamed: name == nil ? position : nil)
        return TrackAddress(kind, position)
    }

    /// Moves a track to another position among its kind (reordering layers). Returns false when either
    /// index is out of range.
    @discardableResult
    public mutating func moveTrack(_ address: TrackAddress, to index: Int) -> Bool {
        let list = tracks(address.kind)
        guard list.indices.contains(address.index), list.indices.contains(index) else { return false }
        guard address.index != index else { return true }
        if address.kind == .video {
            let track = videoTracks.remove(at: address.index)
            videoTracks.insert(track, at: index)
        } else {
            let track = audioTracks.remove(at: address.index)
            audioTracks.insert(track, at: index)
        }
        renumberDefaultTrackNames(address.kind, unnamed: nil)
        return true
    }

    /// Renames a track. An empty name gives it its default position name back ("V3").
    public mutating func renameTrack(_ address: TrackAddress, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        mutateTrack(address) { $0.name = trimmed.isEmpty ? Self.defaultTrackName(address) : trimmed }
    }

    static func defaultTrackName(_ address: TrackAddress) -> String {
        (address.kind == .video ? "V" : "A") + String(address.index + 1)
    }

    /// True for "V1"…"V99" / "A1"…: names the timeline gave, which follow the track's position.
    static func isDefaultTrackName(_ name: String, kind: TrackKind) -> Bool {
        guard let first = name.first, first == (kind == .video ? "V" : "A") else { return name.isEmpty }
        return !name.dropFirst().isEmpty && name.dropFirst().allSatisfy(\.isNumber)
    }

    private mutating func renumberDefaultTrackNames(_ kind: TrackKind, unnamed: Int?) {
        for index in tracks(kind).indices {
            let address = TrackAddress(kind, index)
            guard let track = self[address] else { continue }
            if index == unnamed || Self.isDefaultTrackName(track.name, kind: kind) {
                mutateTrack(address) { $0.name = Self.defaultTrackName(address) }
            }
        }
    }

    /// Every clip in `clipIDs` plus the clips linked or grouped with them.
    public func selectionExpanded(_ clipIDs: Set<UUID>, linked: Bool = true, grouped: Bool = true) -> Set<UUID> {
        var links = Set<UUID>()
        var groups = Set<UUID>()
        forEachClipIdentity { _, _, id, link, group in
            guard clipIDs.contains(id) else { return }
            if linked, let link { links.insert(link) }
            if grouped, let group { groups.insert(group) }
        }
        guard !links.isEmpty || !groups.isEmpty else { return clipIDs }
        var result = clipIDs
        // Groups and links chain: a grouped clip's linked sound comes along too.
        var changed = true
        while changed {
            changed = false
            forEachClipIdentity { _, _, id, link, group in
                guard !result.contains(id) else { return }
                if (link.map(links.contains) ?? false) || (group.map(groups.contains) ?? false) {
                    result.insert(id)
                    if linked, let link, links.insert(link).inserted { changed = true }
                    if grouped, let group, groups.insert(group).inserted { changed = true }
                }
            }
        }
        return result
    }

    /// Clips at or after `time` (including one under it), on the given tracks or all of them: the
    /// Track Select Forward tool.
    public func clipIDs(from time: MediaTime, on addresses: [TrackAddress]? = nil) -> Set<UUID> {
        var result = Set<UUID>()
        for address in addresses ?? trackAddresses {
            guard let track = self[address] else { continue }
            for index in track.firstIndex(endingAfter: time)..<track.clips.count { result.insert(track.clips[index].id) }
        }
        return result
    }

    /// Clips that end at or before `time` (including one under it): Track Select Backward.
    public func clipIDs(through time: MediaTime, on addresses: [TrackAddress]? = nil) -> Set<UUID> {
        var result = Set<UUID>()
        for address in addresses ?? trackAddresses {
            guard let track = self[address] else { continue }
            for clip in track.clips where clip.start < time || (clip.start == .zero && time == .zero) { result.insert(clip.id) }
        }
        return result
    }
}

// MARK: - Markers

extension Timeline {
    /// Adds a sequence marker, keeping markers in time order. Returns its id.
    @discardableResult
    public mutating func addMarker(_ marker: Marker) -> UUID {
        var marker = marker
        marker.time = max(marker.time, .zero)
        marker.duration = max(marker.duration, .zero)
        let index = markers.firstIndex { $0.time > marker.time } ?? markers.count
        markers.insert(marker, at: index)
        return marker.id
    }

    /// Moves a marker to `time` (not before zero).
    public mutating func moveMarker(_ id: UUID, to time: MediaTime) {
        guard let index = markers.firstIndex(where: { $0.id == id }) else { return }
        var marker = markers.remove(at: index)
        marker.time = max(time, .zero)
        addMarker(marker)
    }

    /// Changes a marker's name, comment, color or duration (its time goes through `moveMarker`).
    public mutating func updateMarker(_ id: UUID, _ body: (inout Marker) -> Void) {
        guard let index = markers.firstIndex(where: { $0.id == id }) else { return }
        let time = markers[index].time
        body(&markers[index])
        markers[index].duration = max(markers[index].duration, .zero)
        if markers[index].time != time { moveMarker(id, to: markers[index].time) }
    }

    public mutating func removeMarker(_ id: UUID) { markers.removeAll { $0.id == id } }

    /// Removes every marker (Clear All Markers).
    public mutating func removeAllMarkers() { markers.removeAll() }

    /// The first marker strictly after `time` (Go to Next Marker).
    public func nextMarker(after time: MediaTime) -> Marker? {
        markers.filter { $0.time > time }.min { $0.time < $1.time }
    }

    /// The last marker strictly before `time`.
    public func previousMarker(before time: MediaTime) -> Marker? {
        markers.filter { $0.time < time }.max { $0.time < $1.time }
    }

    /// Markers whose time (or span, for duration markers) touches `range`.
    public func markers(in range: TimeRange) -> [Marker] {
        markers.filter { marker in
            marker.duration > .zero ? TimeRange(start: marker.time, duration: marker.duration).overlaps(range) || range.contains(marker.time)
                                    : range.contains(marker.time)
        }
    }
}
