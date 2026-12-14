// OWNER: App workstream (A1). Clip menu commands that change time or content — speed and duration, nest,
// audio gain, frame size — and the source monitor's insert, overwrite, match frame and replace, through
// Core's operations (`setSpeed`, `Project.nest`, three- and four-point edits, `replaceClip`).
import Foundation
import KinemaCore

extension SessionCommands {
    // MARK: Speed and duration

    /// ⌘R's result: Core's `setSpeed` (1 = normal) and direction for the selected clips, with their linked
    /// partners unless ⌥-picked.
    public func setSpeed(_ speed: Double, reversed: Bool, ripple: Bool) {
        let ids = Set(selectedClips.map(\.id))
        guard !ids.isEmpty, speed > 0 else { return }
        let linked = linkedEditing(ids)
        session.editTimeline("Speed/Duration") { $0.setSpeed(ids, to: speed, reversed: reversed, ripple: ripple, linked: linked) }
    }

    // MARK: Nest

    /// Core's `Project.nest`: moves the selected clips into a new sequence and puts it back in their place.
    /// Selects the nested clip(s) and returns the new sequence's id.
    @discardableResult
    public func nestSelection(name: String? = nil) -> UUID? {
        guard let timeline else { return nil }
        let ids = session.selectedClipIDs
        guard !ids.isEmpty else { return nil }
        let activeID = timeline.id
        var nestedID: UUID?
        session.edit("Nest") { nestedID = $0.nest(ids, in: activeID, name: name) }
        guard let nestedID else { session.statusMessage = "These clips can't be nested (a track is locked)."; return nil }
        if let updated = session.timeline {
            session.selectedClipIDs = Set(updated.allClips.filter { if case .nested(let id) = $0.content { id == nestedID } else { false } }.map(\.id))
        }
        return nestedID
    }

    // MARK: Audio gain

    /// G: adds `db` to the selected audio clips' volume, or sets it to `db` when `absolute`.
    public func audioGain(_ db: Double, absolute: Bool) {
        guard let timeline else { return }
        let ids = selectedClips.filter { timeline.locate($0.id)?.address.kind == .audio }.map(\.id)
        guard !ids.isEmpty else { session.statusMessage = "Select an audio clip first."; return }
        session.editTimeline("Audio Gain") { timeline in
            for id in ids {
                timeline.updateClip(id) { clip in
                    clip.volume = absolute ? AnimatedValue.number(db) : Self.adjustGain(clip.volume, by: db)
                }
            }
        }
    }

    /// Adds `db` to a volume: its base and every keyframe.
    public static func adjustGain(_ value: AnimatedValue, by db: Double) -> AnimatedValue {
        var result = value
        if case .number(let v) = result.base { result.base = .number(v + db) }
        result.keyframes = result.keyframes.map { key in
            var key = key
            if case .number(let v) = key.value { key.value = .number(v + db) }
            return key
        }
        return result
    }

    // MARK: Frame size

    /// Set to Frame Size (fit) and Fill Frame: scales the selected clips' pictures to the sequence frame.
    public func scaleToFrame(fill: Bool) {
        guard let timeline else { return }
        let frame = timeline.settings.size
        var changes: [(UUID, Double)] = []
        for clip in selectedClips {
            guard timeline.locate(clip.id)?.address.kind == .video else { continue }
            let size = pictureSize(of: clip, frame: frame)
            changes.append((clip.id, Self.frameScale(source: size, frame: frame, fill: fill)))
        }
        guard !changes.isEmpty else { return }
        session.editTimeline(fill ? "Fill Frame" : "Set to Frame Size") { timeline in
            for (id, scale) in changes { timeline.updateClip(id) { $0.transform.scale = .point(scale, scale) } }
        }
    }

    /// The scale that fits (or fills) `source` in `frame`.
    public static func frameScale(source: PixelSize, frame: PixelSize, fill: Bool) -> Double {
        guard !source.isEmpty, !frame.isEmpty else { return 1 }
        let sx = Double(frame.width) / Double(source.width)
        let sy = Double(frame.height) / Double(source.height)
        return fill ? max(sx, sy) : min(sx, sy)
    }

    /// The picture size a clip's source has (titles, solids and adjustment layers are frame-sized).
    public func pictureSize(of clip: Clip, frame: PixelSize) -> PixelSize {
        if let id = clip.assetID, let video = session.project.asset(id)?.info.video, !video.displaySize.isEmpty { return video.displaySize }
        if case .nested(let id) = clip.content, let nested = session.project.timeline(id) { return nested.settings.size }
        return frame
    }

    // MARK: Source monitor edits

    /// , (insert) and . (overwrite): Core's three- and four-point `perform` of the source asset (its In
    /// and Out marks) into the active timeline (at its In/Out marks, else at the playhead) on the lowest
    /// targeted tracks. `video` / `audio` false leave that part out (the source monitor's drag-video-only
    /// and drag-audio-only handles). Moves the playhead to the end of the edit.
    public func editFromSource(_ mode: PlaceMode, video: Bool = true, audio: Bool = true, at time: MediaTime? = nil,
                               stillDuration: MediaTime = MediaTime(seconds: 5)) {
        guard let id = session.sourceAssetID, let asset = session.project.asset(id) else {
            session.statusMessage = "Open a clip in the source monitor first."
            return
        }
        place(asset, mode: mode, video: video, audio: audio, at: time, stillDuration: stillDuration, usesMarks: time == nil)
    }

    /// Puts `asset` on the active timeline through Core's `perform` (making a matching sequence when none
    /// is open). With `usesMarks`, the sequence's In/Out marks place it; otherwise it starts at `time`
    /// (default: the playhead).
    public func place(_ asset: MediaAsset, mode: PlaceMode, video: Bool = true, audio: Bool = true, at time: MediaTime? = nil,
                      stillDuration: MediaTime = MediaTime(seconds: 5), usesMarks: Bool = false) {
        if timeline == nil { session.addTimeline(Timeline(matching: asset, name: asset.name)) }
        guard let current = timeline else { return }
        let start = current.frameRate.floor(time ?? playhead)
        let patching = SourcePatching(videoTrack: video ? targetedTracks(.video).map(\.index).min() : nil,
                                      audioTrack: audio ? targetedTracks(.audio).map(\.index).min() : nil)
        guard patching.videoTrack != nil && asset.hasVideo || patching.audioTrack != nil && asset.hasAudio else {
            session.statusMessage = video && audio ? "There's no targeted track for this clip." : "There's no targeted \(video ? "video" : "audio") track."
            return
        }
        var edit = PointEdit(asset: asset, playhead: start, patching: patching)
        if asset.kind == .image { edit.sourceIn = .zero; edit.sourceOut = current.frameRate.round(stillDuration) }
        // Without marks (a drop, a click), the edit starts where asked whatever the sequence's marks say.
        var marks = current
        if !usesMarks { edit.timelineIn = start; marks.inPoint = nil; marks.outPoint = nil }
        let placed: [PlacedClip]
        do { placed = try marks.clips(for: edit) } catch {
            session.statusMessage = "\(error)"
            return
        }
        guard placed.allSatisfy({ current[$0.address]?.isLocked == false }) else {
            session.statusMessage = "A destination track is locked."
            return
        }
        // Core's `perform` is `clips(for:)` then `place`: placing what was built keeps the new clips' ids.
        session.editTimeline(mode == .insert ? "Insert" : "Overwrite") { $0.place(placed, mode: mode) }
        session.selectedClipIDs = Set(placed.map(\.clip.id))
        session.program.seek(to: placed.map(\.clip.end).max() ?? start)
    }

    /// F: opens the clip under the playhead in the source monitor at the same frame.
    public func matchFrame() {
        guard let timeline else { return }
        let time = playhead
        let candidates = selectedClips.filter { $0.range.contains(time) } + timeline.videoTracks.reversed().compactMap { $0.clip(at: time) }
            + timeline.audioTracks.compactMap { $0.clip(at: time) }
        guard let clip = candidates.first(where: { $0.assetID != nil }), let id = clip.assetID else {
            session.statusMessage = "There's no media clip under the playhead."
            return
        }
        session.openInSource(id)
        session.source.seek(to: clip.sourceTime(at: time))
    }

    /// Core's `replaceClip`: the selected clips play the source monitor's asset from its In mark, keeping
    /// their place, length (shortened if the new media runs out), effects and transform.
    public func replaceWithSource() {
        guard let id = session.sourceAssetID, let asset = session.project.asset(id) else {
            session.statusMessage = "Open a clip in the source monitor first."
            return
        }
        let ids = selectedClips.map(\.id)
        guard !ids.isEmpty else { return }
        session.editTimeline("Replace with Clip") { timeline in for clip in ids { timeline.replaceClip(clip, with: asset) } }
    }
}
