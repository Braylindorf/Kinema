// OWNER: W1 (Core)
import Foundation

/// Which timeline track the source's picture and sound go to (the source patch buttons beside the
/// track headers). Nil = that part of the source isn't edited in.
public struct SourcePatching: Hashable, Sendable {
    public var videoTrack: Int?
    public var audioTrack: Int?

    public init(videoTrack: Int?, audioTrack: Int?) {
        self.videoTrack = videoTrack
        self.audioTrack = audioTrack
    }
}

/// What a four-point edit does when the source and timeline spans differ (Premiere's Fit Clip dialog).
public enum FourPointRule: Sendable {
    /// Change the clip's speed so the source span fills the timeline span exactly.
    case fitToFill
    /// Keep the source Out and the timeline span; the source In moves.
    case ignoreSourceIn
    /// Keep the source In and the timeline span; the source Out moves.
    case ignoreSourceOut
    /// Keep the source span and the timeline Out; the clip starts where it must.
    case ignoreTimelineIn
    /// Keep the source span and the timeline In; the clip ends where it must.
    case ignoreTimelineOut
}

/// A three- or four-point edit from the source monitor: any of the source In/Out and timeline In/Out.
///
/// Missing source marks fall back to the asset's own marks, then to its whole length; missing timeline
/// marks fall back to the timeline's In/Out, then to the playhead as the In.
/// - Source In and Out with a timeline In (or the playhead): the clip starts there.
/// - Source In and Out with only a timeline Out: the clip is backtimed to end there.
/// - Timeline In and Out with one source mark: the timeline span sets the length; the source mark given
///   is kept (a source Out alone backtimes the source).
/// - All four: `fourPointRule` decides.
public struct PointEdit: Sendable {
    public var asset: MediaAsset
    public var sourceIn: MediaTime?
    public var sourceOut: MediaTime?
    public var timelineIn: MediaTime?
    public var timelineOut: MediaTime?
    public var playhead: MediaTime
    /// Nil = the lowest targeted track of each kind.
    public var patching: SourcePatching?
    public var fourPointRule: FourPointRule
    /// Scale a picture of another size to the frame, as `makeClips` does.
    public var fitToFrame: Bool

    public init(asset: MediaAsset, sourceIn: MediaTime? = nil, sourceOut: MediaTime? = nil, timelineIn: MediaTime? = nil,
                timelineOut: MediaTime? = nil, playhead: MediaTime = .zero, patching: SourcePatching? = nil,
                fourPointRule: FourPointRule = .fitToFill, fitToFrame: Bool = true) {
        self.asset = asset
        self.sourceIn = sourceIn
        self.sourceOut = sourceOut
        self.timelineIn = timelineIn
        self.timelineOut = timelineOut
        self.playhead = playhead
        self.patching = patching
        self.fourPointRule = fourPointRule
        self.fitToFrame = fitToFrame
    }
}

extension Timeline {
    /// The lowest targeted video and audio tracks.
    public var defaultPatching: SourcePatching {
        SourcePatching(videoTrack: videoTracks.indices.first { videoTracks[$0].isTargeted },
                       audioTrack: audioTracks.indices.first { audioTracks[$0].isTargeted })
    }

    /// The clips a three- or four-point edit puts on the timeline, without placing them.
    /// Throws a `KinemaError` when the marks can't be satisfied (not enough media, before zero, nothing patched).
    public func clips(for edit: PointEdit) throws -> [PlacedClip] {
        let asset = edit.asset
        let rate = settings.frameRate
        let isStill = asset.kind == .image
        let sourceEnd: MediaTime? = isStill ? nil : asset.info.duration
        let sIn = edit.sourceIn ?? asset.markIn
        let sOut = edit.sourceOut ?? asset.markOut
        let tIn = edit.timelineIn ?? inPoint
        let tOut = edit.timelineOut ?? outPoint

        var sourceStart: MediaTime
        var sourceLength: MediaTime
        var start: MediaTime
        var duration: MediaTime
        var speed = 1.0

        if let tIn, let tOut {
            guard tOut > tIn else { throw KinemaError("The sequence Out mark is before its In mark.") }
            let span = tOut - tIn
            switch (sIn, sOut) {
            case (let a?, let b?):
                guard b > a else { throw KinemaError("The source Out mark is before its In mark.") }
                switch edit.fourPointRule {
                case .fitToFill:
                    (sourceStart, sourceLength, start, duration) = (a, b - a, tIn, span)
                    speed = Double((b - a).ticks) / Double(span.ticks)
                case .ignoreSourceIn: (sourceStart, sourceLength, start, duration) = (b - span, span, tIn, span)
                case .ignoreSourceOut: (sourceStart, sourceLength, start, duration) = (a, span, tIn, span)
                case .ignoreTimelineIn: (sourceStart, sourceLength, start, duration) = (a, b - a, tOut - (b - a), b - a)
                case .ignoreTimelineOut: (sourceStart, sourceLength, start, duration) = (a, b - a, tIn, b - a)
                }
            case (let a?, nil): (sourceStart, sourceLength, start, duration) = (a, span, tIn, span)
            case (nil, let b?): (sourceStart, sourceLength, start, duration) = (b - span, span, tIn, span)
            case (nil, nil): (sourceStart, sourceLength, start, duration) = (.zero, span, tIn, span)
            }
        } else {
            let a = sIn ?? .zero
            let b = sOut ?? sourceEnd ?? (a + MediaTime(seconds: 5))
            guard b > a else { throw KinemaError("The source Out mark is before its In mark.") }
            sourceStart = a
            sourceLength = b - a
            duration = sourceLength
            if let tOut, tIn == nil { start = tOut - duration } else { start = tIn ?? edit.playhead }
        }

        // Whole frames on the timeline, never needing more source than the marks allow.
        if speed == 1 {
            let end = rate.round(start + duration)
            duration = end - start
            if duration > sourceLength { duration = rate.floor(start + sourceLength) - start }
        }
        duration = max(duration, rate.frameDuration)
        guard start >= .zero else { throw KinemaError("The edit would start before the beginning of the sequence.") }
        if let sourceEnd {
            guard sourceStart >= .zero, sourceStart + sourceLength <= sourceEnd + MediaTime(ticks: 1) else {
                throw KinemaError("The source doesn't have enough media for this edit.")
            }
        }

        let patch = edit.patching ?? defaultPatching
        var placed = makeClips(for: asset, at: start, videoTrack: patch.videoTrack, audioTrack: patch.audioTrack, fitToFrame: edit.fitToFrame)
        guard !placed.isEmpty else { throw KinemaError("No track is patched for this source.") }
        for index in placed.indices {
            placed[index].clip.start = start
            placed[index].clip.duration = duration
            placed[index].clip.sourceStart = isStill ? .zero : sourceStart
            placed[index].clip.speed = isStill ? 1 : speed
        }
        return placed
    }

    /// Performs a three- or four-point edit as an insert or an overwrite. Returns the new clips' ids.
    @discardableResult
    public mutating func perform(_ edit: PointEdit, mode: PlaceMode) throws -> [UUID] {
        let placed = try clips(for: edit)
        guard placed.allSatisfy({ isEditable($0.address) }) else { throw KinemaError("A destination track is locked.") }
        place(placed, mode: mode)
        return placed.map(\.clip.id)
    }
}
