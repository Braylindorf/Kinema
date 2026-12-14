// OWNER: lead (contract)
import Foundation

public enum TrackKind: String, Codable, Sendable {
    case video, audio
}

/// Which track: its kind and its index. Video index 0 is V1, the bottom layer. Audio index 0 is A1.
public struct TrackAddress: Hashable, Codable, Sendable {
    public var kind: TrackKind
    public var index: Int

    public init(_ kind: TrackKind, _ index: Int) {
        self.kind = kind
        self.index = index
    }

    public static func video(_ index: Int) -> TrackAddress { TrackAddress(.video, index) }
    public static func audio(_ index: Int) -> TrackAddress { TrackAddress(.audio, index) }
}

public struct Track: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var kind: TrackKind
    public var name: String
    /// Sorted by `start`; clips never overlap. Every editing operation keeps this true.
    public var clips: [Clip]
    /// Sorted by `cut`; at most one per edit point.
    public var transitions: [ClipTransition]

    /// Video: the eye (hidden tracks don't render). Audio: unmuted.
    public var isEnabled: Bool
    /// Locked tracks refuse every edit.
    public var isLocked: Bool
    /// Audio: when any track is soloed, only soloed tracks play.
    public var isSolo: Bool
    /// Ripple edits on other tracks shift this track too, keeping it in sync.
    public var isSyncLocked: Bool
    /// Insert and overwrite edits from the source monitor, paste and "add edit" go to targeted tracks.
    public var isTargeted: Bool
    /// Row height in the timeline panel, in points.
    public var height: Double

    // Audio tracks.
    /// Track gain in dB.
    public var volume: Double
    /// −1 … 1.
    public var pan: Double
    public var effects: [EffectInstance]

    public init(id: UUID = UUID(), kind: TrackKind, name: String) {
        self.id = id
        self.kind = kind
        self.name = name
        clips = []
        transitions = []
        isEnabled = true
        isLocked = false
        isSolo = false
        isSyncLocked = true
        isTargeted = true
        height = kind == .video ? 56 : 48
        volume = 0
        pan = 0
        effects = []
    }

    /// The clip whose range contains `time`, if any (binary search).
    public func clip(at time: MediaTime) -> Clip? {
        guard let index = clipIndex(at: time) else { return nil }
        return clips[index]
    }

    public func clipIndex(at time: MediaTime) -> Int? {
        var low = 0
        var high = clips.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let clip = clips[mid]
            if time < clip.start { high = mid - 1 }
            else if time >= clip.end { low = mid + 1 }
            else { return mid }
        }
        return nil
    }

    public var end: MediaTime { clips.last?.end ?? .zero }
}

public struct Marker: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var time: MediaTime
    /// Zero for a point marker.
    public var duration: MediaTime
    public var name: String
    public var comment: String
    public var color: LabelColor

    public init(id: UUID = UUID(), time: MediaTime, duration: MediaTime = .zero, name: String = "", comment: String = "",
                color: LabelColor = .green) {
        self.id = id
        self.time = time
        self.duration = duration
        self.name = name
        self.comment = comment
        self.color = color
    }
}

public struct TimelineSettings: Hashable, Codable, Sendable {
    public var size: PixelSize
    public var frameRate: FrameRate
    /// Sample rate of the mix. Media at other rates is conformed to this on import.
    public var audioSampleRate: Double
    public var audioChannelCount: Int

    public init(size: PixelSize = .hd1080, frameRate: FrameRate = .fps30, audioSampleRate: Double = 48_000, audioChannelCount: Int = 2) {
        self.size = size
        self.frameRate = frameRate
        self.audioSampleRate = audioSampleRate
        self.audioChannelCount = audioChannelCount
    }
}

/// A sequence: tracks of clips over time. (The interface calls it a "sequence"; the code can't, because
/// Swift owns the name `Sequence`.)
public struct Timeline: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var settings: TimelineSettings
    /// Index 0 is V1, the bottom layer; higher tracks draw on top.
    public var videoTracks: [Track]
    public var audioTracks: [Track]
    public var markers: [Marker]
    /// The In and Out marks on the timeline (for export ranges, lift and extract).
    public var inPoint: MediaTime?
    public var outPoint: MediaTime?

    public init(id: UUID = UUID(), name: String, settings: TimelineSettings = TimelineSettings(),
                videoTrackCount: Int = 3, audioTrackCount: Int = 3) {
        self.id = id
        self.name = name
        self.settings = settings
        videoTracks = (0..<videoTrackCount).map { Track(kind: .video, name: "V\($0 + 1)") }
        audioTracks = (0..<audioTrackCount).map { Track(kind: .audio, name: "A\($0 + 1)") }
        markers = []
        inPoint = nil
        outPoint = nil
    }

    /// The end of the last clip on any track.
    public var duration: MediaTime {
        var end = MediaTime.zero
        for track in videoTracks { end = max(end, track.end) }
        for track in audioTracks { end = max(end, track.end) }
        return end
    }

    public var frameRate: FrameRate { settings.frameRate }

    public func tracks(_ kind: TrackKind) -> [Track] { kind == .video ? videoTracks : audioTracks }

    public subscript(address: TrackAddress) -> Track? {
        get {
            let list = tracks(address.kind)
            return list.indices.contains(address.index) ? list[address.index] : nil
        }
        set {
            guard let newValue, tracks(address.kind).indices.contains(address.index) else { return }
            if address.kind == .video { videoTracks[address.index] = newValue } else { audioTracks[address.index] = newValue }
        }
    }

    /// Every track address, video first.
    public var trackAddresses: [TrackAddress] {
        videoTracks.indices.map { .video($0) } + audioTracks.indices.map { .audio($0) }
    }

    /// Finds a clip by id.
    public func locate(_ clipID: UUID) -> (address: TrackAddress, index: Int)? {
        for address in trackAddresses {
            if let index = self[address]?.clips.firstIndex(where: { $0.id == clipID }) { return (address, index) }
        }
        return nil
    }

    public func clip(_ clipID: UUID) -> Clip? {
        guard let found = locate(clipID) else { return nil }
        return self[found.address]?.clips[found.index]
    }

    /// Changes one clip in place. Use for properties that don't move or resize it (effects, transform,
    /// volume, name); time changes go through the editing operations so tracks stay valid.
    public mutating func updateClip(_ clipID: UUID, _ body: (inout Clip) -> Void) {
        guard let found = locate(clipID) else { return }
        if found.address.kind == .video { body(&videoTracks[found.address.index].clips[found.index]) }
        else { body(&audioTracks[found.address.index].clips[found.index]) }
    }

    /// Every clip on every track.
    public var allClips: [Clip] { videoTracks.flatMap(\.clips) + audioTracks.flatMap(\.clips) }
}

// MARK: - Forward-compatible decoding (Core workstream; see LenientDecoding.swift)

extension Track {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = c.lenient(.kind, or: TrackKind.video)
        self.init(id: try c.value(.id, or: UUID()), kind: kind, name: try c.value(.name, or: ""))
        clips = try c.lenientArray(.clips)
        transitions = try c.lenientArray(.transitions)
        isEnabled = try c.value(.isEnabled, or: isEnabled)
        isLocked = try c.value(.isLocked, or: isLocked)
        isSolo = try c.value(.isSolo, or: isSolo)
        isSyncLocked = try c.value(.isSyncLocked, or: isSyncLocked)
        isTargeted = try c.value(.isTargeted, or: isTargeted)
        height = try c.value(.height, or: height)
        volume = try c.value(.volume, or: volume)
        pan = try c.value(.pan, or: pan)
        effects = try c.lenientArray(.effects)
    }
}

extension Marker {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.value(.id, or: UUID()), time: try c.value(.time, or: .zero),
                  duration: try c.value(.duration, or: .zero), name: try c.value(.name, or: ""),
                  comment: try c.value(.comment, or: ""), color: c.lenient(.color, or: .green))
    }
}

extension TimelineSettings {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TimelineSettings()
        self.init(size: try c.value(.size, or: d.size), frameRate: try c.value(.frameRate, or: d.frameRate),
                  audioSampleRate: try c.value(.audioSampleRate, or: d.audioSampleRate),
                  audioChannelCount: try c.value(.audioChannelCount, or: d.audioChannelCount))
    }
}

extension Timeline {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.value(.id, or: UUID()), name: try c.value(.name, or: ""),
                  settings: try c.value(.settings, or: TimelineSettings()), videoTrackCount: 0, audioTrackCount: 0)
        videoTracks = try c.lenientArray(.videoTracks)
        audioTracks = try c.lenientArray(.audioTracks)
        markers = try c.lenientArray(.markers)
        inPoint = try c.decodeIfPresent(MediaTime.self, forKey: .inPoint)
        outPoint = try c.decodeIfPresent(MediaTime.self, forKey: .outPoint)
    }
}
