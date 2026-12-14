// OWNER: W1 (Core)
import Foundation

/// Which frame a frame hold shows (Premiere's Frame Hold Options).
public enum FrameHoldSource: Hashable, Sendable {
    /// The clip's first frame.
    case inPoint
    /// The clip's last frame.
    case outPoint
    /// The frame under this timeline time (clamped into the clip).
    case time(MediaTime)
}

/// The attributes Paste Attributes and Remove Attributes work on.
public struct ClipAttributes: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Position, scale, rotation, anchor and crop.
    public static let motion = ClipAttributes(rawValue: 1 << 0)
    /// Opacity and blend mode.
    public static let opacity = ClipAttributes(rawValue: 1 << 1)
    /// The effect stack.
    public static let effects = ClipAttributes(rawValue: 1 << 2)
    /// Clip volume.
    public static let volume = ClipAttributes(rawValue: 1 << 3)
    /// Clip pan.
    public static let pan = ClipAttributes(rawValue: 1 << 4)
    /// Audio fade handles.
    public static let fades = ClipAttributes(rawValue: 1 << 5)

    public static let all: ClipAttributes = [.motion, .opacity, .effects, .volume, .pan, .fades]
}

extension Timeline {
    // MARK: Speed, duration and direction

    /// Changes clips' speed (Speed/Duration): each keeps its in point and the span of source it plays,
    /// and its duration becomes that span at the new speed, rounded down to whole frames. Keyframes stay
    /// on their pictures (they are in source time). With `ripple`, what follows on the track and on
    /// sync-locked tracks shifts by the change; without it a longer clip stops at the next clip and a
    /// shorter one leaves a gap. With `linked`, linked partners change too. `reversed` nil keeps direction.
    public mutating func setSpeed(_ clipIDs: Set<UUID>, to speed: Double, reversed: Bool? = nil, ripple: Bool, linked: Bool = false) {
        guard speed.isFinite, speed > 0 else { return }
        let ids = linked ? linkedClipIDs(clipIDs) : clipIDs
        performEdit { timeline, journal in
            // Set the speed everywhere first, then trim each clip to its new length. Linked partners with the
            // same change are trimmed as one multi-edit, so they stay in sync whatever stops the trim.
            struct Key: Hashable { var change: MediaTime; var group: UUID }
            var groups: [Key: [EditPoint]] = [:]
            var order: [Key] = []
            let rate = timeline.settings.frameRate
            for id in ids {
                guard let found = timeline.locate(id), timeline.isEditable(found.address), var clip = timeline.clip(id) else { continue }
                if let reversed, reversed != clip.isReversed { clip = clip.reversedInPlace() }
                let span = clip.sourceRange.duration
                let wanted = max(timeline.frameFloor(Clip.timelineLength(ofSource: span, speed: speed)), rate.frameDuration)
                let change = wanted - clip.duration
                clip.speed = speed
                timeline.mutateTrack(found.address) { $0.clips[found.index] = clip }
                guard change.ticks != 0 else { continue }
                let key = Key(change: change, group: clip.linkID ?? clip.id)
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(EditPoint(id, .tail))
            }
            for key in order {
                let points = groups[key]!
                if ripple {
                    let applied = timeline.applyTrim(points, by: key.change, mode: .ripple, linked: false, journal: &journal)
                    if applied != key.change { _ = timeline.applyTrim(points, by: key.change - applied, mode: .normal, linked: false, journal: &journal) }
                } else {
                    _ = timeline.applyTrim(points, by: key.change, mode: .normal, linked: false, journal: &journal)
                }
            }
        }
    }

    /// Sets clips' duration by changing their speed to fit the same source into it (Speed/Duration's
    /// duration field). See `setSpeed(_:to:reversed:ripple:linked:)`.
    public mutating func setDuration(_ clipID: UUID, to duration: MediaTime, ripple: Bool, linked: Bool = false) {
        guard let clip = clip(clipID), duration.ticks > 0, clip.frameHold == nil else { return }
        let span = clip.sourceRange.duration
        guard span.ticks > 0 else { return }
        setSpeed([clipID], to: Double(span.ticks) / Double(duration.ticks), ripple: ripple, linked: linked)
    }

    /// Reverses or un-reverses clips in place: each keeps its position, length and the span of source
    /// it plays, which now runs the other way.
    public mutating func setReversed(_ clipIDs: Set<UUID>, _ reversed: Bool, linked: Bool = false) {
        let ids = linked ? linkedClipIDs(clipIDs) : clipIDs
        performEdit { timeline, _ in
            for id in ids {
                guard let found = timeline.locate(id), timeline.isEditable(found.address) else { continue }
                timeline.updateClip(id) { clip in if clip.isReversed != reversed { clip = clip.reversedInPlace() } }
            }
        }
    }

    // MARK: Frame holds

    /// Holds one frame for each clip's whole length (Frame Hold Options). Video clips only.
    public mutating func setFrameHold(_ clipIDs: Set<UUID>, at source: FrameHoldSource) {
        performEdit { timeline, _ in
            for id in clipIDs {
                guard let found = timeline.locate(id), found.address.kind == .video, timeline.isEditable(found.address) else { continue }
                let frame = timeline.settings.frameRate.frameDuration
                timeline.updateClip(id) { clip in clip.frameHold = clip.heldSourceTime(source, frame: frame) }
            }
        }
    }

    /// Lets held clips play again.
    public mutating func clearFrameHold(_ clipIDs: Set<UUID>) {
        performEdit { timeline, _ in
            for id in clipIDs where timeline.locate(id).map({ timeline.isEditable($0.address) }) ?? false {
                timeline.updateClip(id) { $0.frameHold = nil }
            }
        }
    }

    /// Add Frame Hold: cuts the clip at `time` and holds the frame there for the rest of the clip.
    /// Returns the held piece's id.
    @discardableResult
    public mutating func addFrameHold(_ clipID: UUID, at time: MediaTime) -> UUID? {
        guard let found = locate(clipID), found.address.kind == .video, isEditable(found.address),
              let clip = clip(clipID), time >= clip.start, time < clip.end else { return nil }
        let frame = settings.frameRate.frameDuration
        return performEdit { timeline, journal in
            let held = clip.heldSourceTime(.time(time), frame: frame)
            var heldID = clipID
            if time > clip.start, let right = timeline.cutClip(on: found.address, at: found.index, time: time, journal: &journal) {
                heldID = right
            }
            timeline.updateClip(heldID) { $0.frameHold = held }
            return heldID
        }
    }

    /// Insert Frame Hold Segment: cuts the clip at `time` and inserts `duration` of the frame there,
    /// rippling what follows (on sync-locked tracks too). Returns the held segment's id.
    @discardableResult
    public mutating func insertFrameHoldSegment(_ clipID: UUID, at time: MediaTime, duration: MediaTime = MediaTime(seconds: 2)) -> UUID? {
        guard let found = locate(clipID), found.address.kind == .video, isEditable(found.address),
              let clip = clip(clipID), time >= clip.start, time < clip.end, duration.ticks > 0 else { return nil }
        let frame = settings.frameRate.frameDuration
        return performEdit { timeline, journal in
            var segment = clip.withHead(at: time).withTail(at: time + duration)
            segment.frameHold = clip.heldSourceTime(.time(time), frame: frame)
            segment.id = UUID()
            segment.linkID = nil
            segment.fadeIn = .zero
            segment.fadeOut = .zero
            timeline.openGap(at: time, duration: duration, on: timeline.rippleTracks(from: [found.address]), journal: &journal)
            timeline.insertSorted(segment, on: found.address)
            return segment.id
        }
    }

    // MARK: Replace, enable, group

    /// Replaces what a clip plays with `asset`, keeping its place, length, effects, transform and sound
    /// settings. The new source starts at the asset's In mark (or its start), or with `matchSourceTime`
    /// at the same source time as before. A clip longer than the new media allows is shortened.
    /// Returns false when the asset has nothing for the clip's track (no picture for a video track).
    @discardableResult
    public mutating func replaceClip(_ clipID: UUID, with asset: MediaAsset, matchSourceTime: Bool = false) -> Bool {
        guard let found = locate(clipID), isEditable(found.address), let original = clip(clipID) else { return false }
        guard found.address.kind == .video ? asset.hasVideo : asset.hasAudio else { return false }
        performEdit { timeline, _ in
            var clip = original
            clip.content = .media(assetID: asset.id)
            clip.name = asset.name
            clip.sourceLimit = asset.sourceLimit
            clip.frameHold = nil
            clip.isReversed = false
            clip.speed = asset.kind == .image ? 1 : original.speed
            let start = asset.kind == .image ? .zero : (matchSourceTime ? original.sourceRange.start : (asset.markIn ?? .zero))
            clip.sourceStart = start
            if let limit = clip.sourceLimit {
                clip.sourceStart = min(max(clip.sourceStart, limit.start), max(limit.end - timeline.settings.frameRate.frameDuration, limit.start))
                let available = timeline.frameFloor(clip.start + Clip.timelineLength(ofSource: limit.end - clip.sourceStart, speed: clip.speed)) - clip.start
                clip.duration = max(min(clip.duration, available), min(timeline.settings.frameRate.frameDuration, clip.duration))
            }
            timeline.mutateTrack(found.address) { $0.clips[found.index] = clip }
        }
        return true
    }

    /// Enables or disables clips (a disabled clip stays on the timeline but shows and plays nothing).
    public mutating func setEnabled(_ clipIDs: Set<UUID>, _ enabled: Bool) {
        for id in clipIDs where locate(id).map({ isEditable($0.address) }) ?? false { updateClip(id) { $0.isEnabled = enabled } }
    }

    /// Groups clips so they select and move together. Needs at least two clips; returns the group id.
    @discardableResult
    public mutating func group(_ clipIDs: Set<UUID>) -> UUID? {
        let editable = clipIDs.filter { locate($0).map { isEditable($0.address) } ?? false }
        guard editable.count >= 2 else { return nil }
        let group = UUID()
        for id in editable { updateClip(id) { $0.groupID = group } }
        clearDanglingLinks()
        return group
    }

    /// Ungroups every group any of these clips belongs to.
    public mutating func ungroup(_ clipIDs: Set<UUID>) {
        let groups = Set(clipIDs.compactMap { clip($0)?.groupID })
        guard !groups.isEmpty else { return }
        for address in trackAddresses where isEditable(address) {
            mutateTrack(address) { track in
                for index in track.clips.indices where track.clips[index].groupID.map(groups.contains) ?? false {
                    track.clips[index].groupID = nil
                }
            }
        }
    }

    /// Links clips (a picture and its sound) so they select, move and trim together. Returns the link id.
    @discardableResult
    public mutating func link(_ clipIDs: Set<UUID>) -> UUID? {
        guard clipIDs.count >= 2 else { return nil }
        let link = UUID()
        for id in clipIDs { updateClip(id) { $0.linkID = link } }
        clearDanglingLinks()
        return link
    }

    /// Unlinks clips from their partners.
    public mutating func unlink(_ clipIDs: Set<UUID>) {
        for id in clipIDs { updateClip(id) { $0.linkID = nil } }
        clearDanglingLinks()
    }

    // MARK: Attributes

    /// Paste Attributes: copies the chosen attributes of `source` onto clips. Keyframes keep their
    /// position relative to the clip's start (so a fade-in on one clip becomes a fade-in on each);
    /// effects are added after the clip's own, as new instances.
    public mutating func pasteAttributes(from source: Clip, to clipIDs: Set<UUID>, _ attributes: ClipAttributes) {
        for id in clipIDs where locate(id).map({ isEditable($0.address) }) ?? false {
            updateClip(id) { clip in
                let target = clip
                func moved(_ value: AnimatedValue) -> AnimatedValue { value.retimed(from: source, to: target) }
                if attributes.contains(.motion) {
                    clip.transform.position = moved(source.transform.position)
                    clip.transform.scale = moved(source.transform.scale)
                    clip.transform.rotation = moved(source.transform.rotation)
                    clip.transform.anchor = moved(source.transform.anchor)
                    clip.transform.cropLeft = moved(source.transform.cropLeft)
                    clip.transform.cropTop = moved(source.transform.cropTop)
                    clip.transform.cropRight = moved(source.transform.cropRight)
                    clip.transform.cropBottom = moved(source.transform.cropBottom)
                }
                if attributes.contains(.opacity) {
                    clip.transform.opacity = moved(source.transform.opacity)
                    clip.blendMode = source.blendMode
                }
                if attributes.contains(.effects) {
                    for effect in source.effects {
                        var copy = effect
                        copy.id = UUID()
                        copy.params = effect.params.mapValues(moved)
                        clip.effects.append(copy)
                    }
                }
                if attributes.contains(.volume) { clip.volume = moved(source.volume) }
                if attributes.contains(.pan) { clip.pan = moved(source.pan) }
                if attributes.contains(.fades) {
                    clip.fadeIn = min(source.fadeIn, clip.duration)
                    clip.fadeOut = min(source.fadeOut, clip.duration)
                }
            }
        }
    }

    /// Remove Attributes: puts the chosen attributes back to their defaults (removing keyframes).
    public mutating func removeAttributes(_ attributes: ClipAttributes, from clipIDs: Set<UUID>) {
        let identity = ClipTransform.identity
        for id in clipIDs where locate(id).map({ isEditable($0.address) }) ?? false {
            updateClip(id) { clip in
                if attributes.contains(.motion) {
                    let opacity = clip.transform.opacity
                    clip.transform = identity
                    clip.transform.opacity = opacity
                }
                if attributes.contains(.opacity) {
                    clip.transform.opacity = identity.opacity
                    clip.blendMode = .normal
                }
                if attributes.contains(.effects) { clip.effects = [] }
                if attributes.contains(.volume) { clip.volume = .number(0) }
                if attributes.contains(.pan) { clip.pan = .number(0) }
                if attributes.contains(.fades) { clip.fadeIn = .zero; clip.fadeOut = .zero }
            }
        }
    }

    // MARK: Edits

    /// Add Edit: cuts the clips under `time` on targeted, unlocked tracks. Returns the new right pieces.
    @discardableResult
    public mutating func addEdit(at time: MediaTime) -> [UUID] {
        let targeted = Set(trackAddresses.filter { self[$0]?.isTargeted ?? false })
        let ids = Set(targeted.compactMap { self[$0]?.clip(at: time)?.id })
        guard !ids.isEmpty else { return [] }
        return split(at: time, clipIDs: ids)
    }

    /// Add Edit to All Tracks: cuts every clip under `time` on every unlocked track.
    @discardableResult
    public mutating func addEditToAllTracks(at time: MediaTime) -> [UUID] { split(at: time) }

    /// The through edits on these tracks (all by default): cuts where the next clip simply continues the
    /// previous one (same media, speed and direction, the next source frame, the same effects and
    /// settings), so joining them changes nothing on screen. Returns the right-hand clip of each.
    public func throughEdits(on addresses: [TrackAddress]? = nil) -> [UUID] {
        var result: [UUID] = []
        for address in addresses ?? trackAddresses {
            guard let track = self[address], track.clips.count > 1 else { continue }
            track.clips.withUnsafeBufferPointer { clips in
                for index in 1..<clips.count where Clip.continues(clips, index - 1, index) { result.append(clips[index].id) }
            }
        }
        return result
    }

    /// Join Through Edits: merges each through edit whose right-hand clip is in `clipIDs` (all of them
    /// when nil) into the clip before it. Returns how many were joined.
    @discardableResult
    public mutating func joinThroughEdits(_ clipIDs: Set<UUID>? = nil) -> Int {
        performEdit { timeline, journal in
            var joined = 0
            for address in timeline.trackAddresses where timeline.isEditable(address) {
                // Only rebuild tracks that have something to join.
                let hasJoin = timeline[address]!.clips.withUnsafeBufferPointer { clips in
                    clips.indices.dropFirst().contains { Clip.continues(clips, $0 - 1, $0) && (clipIDs?.contains(clips[$0].id) ?? true) }
                }
                guard hasJoin else { continue }
                timeline.mutateTrack(address) { track in
                    var result: [Clip] = []
                    result.reserveCapacity(track.clips.count)
                    for clip in track.clips {
                        if let last = result.last, last.continues(into: clip), clipIDs?.contains(clip.id) ?? true {
                            var merged = last.withTail(at: clip.end)
                            merged.fadeOut = clip.fadeOut
                            result[result.count - 1] = merged
                            journal.tailSuccessor[clip.id] = merged.id
                            journal.noteRemoved(clip)
                            joined += 1
                        } else { result.append(clip) }
                    }
                    track.clips = result
                }
            }
            return joined
        }
    }
}

extension Clip {
    /// The same clip playing the other way over the same source span.
    func reversedInPlace() -> Clip {
        var clip = self
        let range = sourceRange
        clip.isReversed.toggle()
        if frameHold == nil { clip.sourceStart = clip.isReversed ? range.end : range.start }
        return clip
    }

    /// The source time a frame hold at `source` shows.
    func heldSourceTime(_ source: FrameHoldSource, frame: MediaTime) -> MediaTime {
        let unheld: Clip = { var c = self; c.frameHold = nil; return c }()
        let time: MediaTime
        switch source {
        case .inPoint: time = start
        case .outPoint: time = max(end - frame, start)
        case .time(let t): time = min(max(t, start), max(end - MediaTime(ticks: 1), start))
        }
        return unheld.pictureSourceTime(at: time)
    }

    /// `continues(into:)` for two clips of a track, checking the plain number fields in place first so a
    /// scan of a long track copies no clips.
    static func continues(_ clips: UnsafeBufferPointer<Clip>, _ a: Int, _ b: Int) -> Bool {
        guard clips[a].start + clips[a].duration == clips[b].start, clips[a].speed == clips[b].speed,
              clips[a].isReversed == clips[b].isReversed, clips[a].frameHold == nil, clips[b].frameHold == nil,
              clips[a].isEnabled == clips[b].isEnabled else { return false }
        let offset = clips[a].duration.scaled(by: clips[a].speed)
        let expected = clips[a].isReversed ? clips[a].sourceStart - offset : clips[a].sourceStart + offset
        guard abs((expected - clips[b].sourceStart).ticks) <= 2 else { return false }
        return clips[a].continues(into: clips[b])
    }

    /// True when `next` starts where this clip ends and simply carries on playing the same thing.
    func continues(into next: Clip) -> Bool {
        guard end == next.start, content == next.content, speed == next.speed, isReversed == next.isReversed,
              frameHold == nil, next.frameHold == nil, sourceLimit == next.sourceLimit, isEnabled == next.isEnabled,
              effects == next.effects, transform == next.transform, blendMode == next.blendMode,
              volume == next.volume, pan == next.pan else { return false }
        let expected = sourceTime(at: end)
        // Speed scaling rounds to the tick; allow that much slack.
        return abs((expected - next.sourceStart).ticks) <= 2
    }
}

extension AnimatedValue {
    /// This value's keyframes moved from `source` clip's source time to `target`'s, keeping each one at
    /// the same distance from the clip's start on the timeline.
    func retimed(from source: Clip, to target: Clip) -> AnimatedValue {
        guard isAnimated else { return self }
        var result = self
        result.keyframes = keyframes.map { keyframe in
            var moved = keyframe
            let offset = source.timelineOffset(ofSourceTime: keyframe.time)
            moved.time = target.playbackSourceTime(at: target.start + offset)
            return moved
        }
        result.keyframes.sort { $0.time < $1.time }
        return result
    }
}

extension Clip {
    /// How far after the clip's start on the timeline the source time `sourceTime` plays.
    func timelineOffset(ofSourceTime sourceTime: MediaTime) -> MediaTime {
        let delta = isReversed ? sourceStart - sourceTime : sourceTime - sourceStart
        return delta.scaled(by: 1 / speed)
    }

    /// The timeline time at which this clip plays `sourceTime` (for keyframes; ignores frame holds).
    public func timelineTime(ofSourceTime sourceTime: MediaTime) -> MediaTime { start + timelineOffset(ofSourceTime: sourceTime) }
}
