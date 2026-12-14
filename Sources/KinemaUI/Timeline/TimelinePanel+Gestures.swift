// OWNER: Timeline workstream. Every tool's mouse gesture, expressed as model changes through the
// session's interactive-edit protocol: `beginInteractiveEdit()` once, the drag's *total* change applied to
// a copy of the timeline it returned on every move, `previewInteractiveEdit`, then
// `commitInteractiveEdit(name)` on mouse-up or `cancelInteractiveEdit()` on Escape — one undo step per gesture.
// Each gesture is one call to Core's editing operations per mouse move; linked partners come along through
// Core (its `linked:` variants, or for a move Core's `selectionExpanded` once when the drag begins), with
// linked selection on unless ⌥ picked a single clip, never through the panel's own bookkeeping.
import AppKit
import KinemaCore

enum TimelineGesture {
    struct Move {
        var ids: Set<UUID>
        /// Linked and grouped clips come along (Core's `linked:`).
        var linked: Bool
        var base: Timeline
        var grabTime: MediaTime
        var grabAddress: TrackAddress
        var blockStart: MediaTime
        var blockEnd: MediaTime
        var name = "Move"
        var resultIDs: Set<UUID>?
    }

    struct Trim {
        /// The edit points that move together; the grabbed one first (more than one = a multi-edit trim).
        var points: [EditPoint]
        var mode: TrimMode
        var rateStretch: Bool
        var linked: Bool
        var base: Timeline
        var originalEdge: MediaTime
        var grabTime: MediaTime
        var address: TrackAddress
        /// The trimmed clips and their partners: their edges are no snap targets.
        var excluded: Set<UUID>

        var primary: UUID { points[0].clipID }
        var edge: TrimEdge { points[0].edge }
    }

    struct Slip {
        var id: UUID
        var linked: Bool
        var slide: Bool
        var base: Timeline
        var grabTime: MediaTime
    }

    struct KeyframeDrag {
        var clipID: UUID
        var address: TrackAddress
        var base: Timeline
        /// The source time of the keyframe being moved; nil drags the whole (unanimated) band.
        var originalTime: MediaTime?
        var rect: CGRect
        var name: String
    }

    case pending(start: CGPoint, grabbed: UUID, address: TrackAddress, time: MediaTime, reselect: Set<UUID>?)
    case move(Move)
    case trim(Trim)
    case slip(Slip)
    case fade(id: UUID, fadeIn: Bool, base: Timeline)
    case transition(id: UUID, zone: TransitionZone, base: Timeline, original: TimeRange, grabTime: MediaTime)
    case keyframe(KeyframeDrag)
    case marquee(start: CGPoint, base: Set<UUID>, extending: Bool, started: Bool)
    case hand(start: CGPoint, startTime: MediaTime, video: CGFloat, audio: CGFloat, kind: TrackKind?)
    case divider(startY: CGFloat, startFraction: CGFloat)
    case trackHeight(address: TrackAddress, base: Timeline, startY: CGFloat, startHeight: Double)
}

extension TimelinePanelView {
    // MARK: Helpers

    var rate: FrameRate { timeline?.frameRate ?? .fps30 }

    func hitTester() -> TimelineHitTester? {
        guard let timeline else { return nil }
        return TimelineHitTester(layout: layoutModel, timeline: timeline, showsVideoRubberBands: session.tool == .pen)
    }

    var snapTolerance: MediaTime { layoutModel.duration(ofWidth: Theme.Timeline.snapDistance) }

    /// Snaps a drag of `edges` (their times before the drag) by `delta` through Core's `snap`: clip edges
    /// (except `excluding`'s), markers, In/Out, zero, the playhead (unless `playhead` is false) and the
    /// keyframes of `keyframeClips`. Nil when snapping is off or nothing is within the snap distance.
    func snap(_ edges: [MediaTime], by delta: MediaTime, in timeline: Timeline, excluding: Set<UUID> = [],
              keyframeClips: Set<UUID> = [], playhead: Bool = true) -> SnapResult? {
        guard session.isSnappingEnabled else { return nil }
        return timeline.snap(edges: edges, delta: delta, tolerance: snapTolerance, excluding: excluding,
                             playhead: playhead ? session.program.currentTime : nil, keyframeClips: keyframeClips)
    }

    /// `time` snapped as a single point (razor, drops, the ruler), also to the selected clips' keyframes.
    func snapped(_ time: MediaTime, in timeline: Timeline, playhead: Bool = true) -> MediaTime {
        // Keyframe lookups are per clip; a huge selection (select all) isn't worth searching on every move.
        let keyframeClips = session.selectedClipIDs.count <= 64 ? session.selectedClipIDs : []
        return snap([time], by: .zero, in: timeline, keyframeClips: keyframeClips, playhead: playhead)?.line ?? time
    }

    /// What clicking a clip selects: the clip with everything linked (when linked selection is on) or
    /// grouped with it (Core's `selectionExpanded`); just the clip with ⌥.
    func selectionFor(_ id: UUID, single: Bool) -> Set<UUID> {
        guard let timeline, !single else { return [id] }
        return timeline.selectionExpanded([id], linked: session.isLinkedSelectionEnabled, grouped: true)
    }

    /// Whether edits of `ids` carry their linked partners (Core's `linked:`): linked selection is on and
    /// the selection isn't one clip ⌥-picked out of its pair.
    func linkedEditing(_ ids: Set<UUID>) -> Bool {
        session.isLinkedSelectionEnabled && singlePick != ids
    }

    /// Selects clips (`single`: an ⌥-pick that edits leave unlinked). Picked edit points and a picked gap
    /// give way to a clip selection.
    func select(_ ids: Set<UUID>, single: Bool = false) {
        if session.selectedClipIDs != ids { session.selectedClipIDs = ids }
        if !ids.isEmpty, session.selectedTransitionID != nil { session.selectedTransitionID = nil }
        singlePick = single ? ids : nil
        selectedGap = nil
        selectedEdits = []
        clipView.requestFrame()
    }

    // MARK: Mouse down

    func inputMouseDown(at point: CGPoint, event: NSEvent) {
        window?.makeFirstResponder(inputView)
        lastPointer = point
        lastModifiers = event.modifierFlags
        guard let timeline, let tester = hitTester() else { return }
        let modifiers = event.modifierFlags
        let hit = tester.hit(point)
        let layout = layoutModel
        let time = layout.time(atX: point.x)

        if hit == .divider {
            gesture = .divider(startY: point.y, startFraction: dividerFraction)
            return
        }
        if event.clickCount == 2, case .clip(let id, _, _) = hit {
            openClip(id)
            return
        }
        switch session.tool {
        case .hand:
            gesture = .hand(start: point, startTime: startTime, video: videoOffset, audio: audioOffset, kind: hit.address?.kind)
            NSCursor.closedHand.set()
        case .zoom:
            zoom(to: modifiers.contains(.option) ? pointsPerSecond / 2 : pointsPerSecond * 2, aboutX: point.x)
        case .razor:
            razor(at: point, hit: hit, allTracks: modifiers.contains(.shift), single: modifiers.contains(.option))
        case .rippleEdit, .rollingEdit:
            beginEditPointTrim(at: point, roll: session.tool == .rollingEdit, single: modifiers.contains(.option),
                               extend: modifiers.contains(.shift))
        case .rateStretch:
            if case .clip(let id, let address, let zone) = hit, zone == .head || zone == .tail {
                beginTrim(id, address: address, edge: zone == .head ? .head : .tail, mode: .normal, rateStretch: true,
                          single: modifiers.contains(.option), at: point)
            }
        case .slip, .slide:
            if case .clip(let id, _, _) = hit {
                let single = modifiers.contains(.option)
                if !session.selectedClipIDs.contains(id) { select(selectionFor(id, single: single), single: single) }
                guard let base = session.beginInteractiveEdit() else { return }
                gesture = .slip(.init(id: id, linked: session.isLinkedSelectionEnabled && !single, slide: session.tool == .slide,
                                      base: base, grabTime: time))
            }
        case .pen:
            if case .clip(let id, let address, let zone) = hit {
                penMouseDown(id, address: address, zone: zone, at: point, option: modifiers.contains(.option))
            }
        case .trackSelectForward:
            // ⇧: only the clicked track.
            let addresses = modifiers.contains(.shift) ? hit.address.map { [$0] } ?? [] : nil
            let forward = timeline.clipIDs(from: time, on: addresses)
            select(forward)
            let first = (addresses ?? timeline.trackAddresses).lazy.compactMap { address in
                timeline[address]?.clips.first { forward.contains($0.id) }.map { ($0.id, address) }
            }.first
            if let (id, address) = first {
                gesture = .pending(start: point, grabbed: id, address: address, time: time, reselect: nil)
            }
        case .selection, .text:
            selectionMouseDown(hit, at: point, time: time, modifiers: modifiers)
        }
    }

    private func selectionMouseDown(_ hit: TimelineHit, at point: CGPoint, time: MediaTime, modifiers: NSEvent.ModifierFlags) {
        let extending = modifiers.contains(.shift) || modifiers.contains(.command)
        switch hit {
        case .clip(let id, let address, let zone):
            switch zone {
            case .fadeIn, .fadeOut:
                guard let base = session.beginInteractiveEdit() else { return }
                gesture = .fade(id: id, fadeIn: zone == .fadeIn, base: base)
                return
            case .head, .tail:
                let edge: TrimEdge = zone == .head ? .head : .tail
                var mode = TrimMode.normal
                if modifiers.contains(.command) {
                    // ⌘ = ripple; ⌘ again on the same edge = roll.
                    let roll = commandEdgeCycle.map { $0.clipID == id && $0.edge == edge && !$0.roll } ?? false
                    mode = roll ? .roll : .ripple
                    commandEdgeCycle = (id, edge, roll)
                } else {
                    commandEdgeCycle = nil
                }
                beginTrim(id, address: address, edge: edge, mode: mode, rateStretch: false, single: modifiers.contains(.option), at: point,
                          extend: modifiers.contains(.shift))
                return
            case .rubberBand(let keyframe):
                if keyframe != nil || modifiers.contains(.command) {
                    penMouseDown(id, address: address, zone: zone, at: point, option: false)
                    return
                }
            case .body:
                break
            }
            commandEdgeCycle = nil
            var reselect: Set<UUID>?
            let single = modifiers.contains(.option)
            let group = selectionFor(id, single: single)
            if extending {
                let current = session.selectedClipIDs
                select(current.isSuperset(of: group) ? current.subtracting(group) : current.union(group))
            } else if !session.selectedClipIDs.contains(id) || single {
                select(group, single: single)
            } else {
                // Clicking one clip of a multiple selection selects just it, unless the click becomes a drag.
                reselect = group
            }
            gesture = session.selectedClipIDs.contains(id) ? .pending(start: point, grabbed: id, address: address, time: time, reselect: reselect) : nil
        case .transition(let id, _, let zone):
            session.selectedTransitionID = id
            if !session.selectedClipIDs.isEmpty { session.selectedClipIDs = [] }
            selectedGap = nil
            selectedEdits = []
            clipView.requestFrame()
            guard let base = session.beginInteractiveEdit(), let transition = base.transition(id)?.transition else { return }
            gesture = .transition(id: id, zone: zone, base: base, original: transition.range, grabTime: time)
        case .gap(let address, let range):
            if !extending { select([]) }
            selectedGap = (address, range)
            if session.selectedTransitionID != nil { session.selectedTransitionID = nil }
            gesture = .marquee(start: point, base: session.selectedClipIDs, extending: extending, started: false)
        case .emptyTrack, .none, .divider:
            if !extending {
                select([])
                if session.selectedTransitionID != nil { session.selectedTransitionID = nil }
            }
            gesture = .marquee(start: point, base: session.selectedClipIDs, extending: extending, started: false)
        }
    }

    /// Starts trimming one edge. `extend` (⇧) adds the edge to the picked edit points, or takes it out
    /// again; a trim that grabs a picked edge moves every picked edge (a multi-edit trim). The trim tools
    /// pick the edge they grab, so ⌥←/→ can trim it afterwards.
    func beginTrim(_ id: UUID, address: TrackAddress, edge: TrimEdge, mode: TrimMode, rateStretch: Bool, single: Bool, at point: CGPoint,
                   extend: Bool = false) {
        let grabbed = EditPoint(id, edge)
        if extend && !rateStretch {
            if selectedEdits.contains(grabbed) { selectedEdits.remove(grabbed); return }
            selectedEdits.insert(grabbed)
        } else if !selectedEdits.contains(grabbed) || rateStretch {
            selectedEdits = session.tool == .rippleEdit || session.tool == .rollingEdit ? [grabbed] : []
        }
        if !selectedEdits.isEmpty, !session.selectedClipIDs.isEmpty { session.selectedClipIDs = [] }
        guard let base = session.beginInteractiveEdit(), let clip = base.clip(id) else { return }
        let edgeTime = edge == .head ? clip.start : clip.end
        let points = selectedEdits.contains(grabbed) && !rateStretch ? [grabbed] + selectedEdits.filter { $0 != grabbed } : [grabbed]
        let linked = session.isLinkedSelectionEnabled && !single
        let trimmed = Set(points.map(\.clipID))
        gesture = .trim(.init(points: points, mode: mode, rateStretch: rateStretch, linked: linked, base: base,
                              originalEdge: edgeTime, grabTime: layoutModel.time(atX: point.x), address: address,
                              excluded: linked ? base.linkedClipIDs(trimmed) : trimmed))
        let neighbour = mode == .roll ? (edge == .tail ? base[address]?.clips.first { $0.start == clip.end }?.id : base[address]?.clips.last { $0.end == clip.start }?.id) : nil
        overlay.highlightCut = TimelineEditPoint(address: address, time: edgeTime,
                                         outgoing: edge == .tail ? id : neighbour, incoming: edge == .head ? id : neighbour)
    }

    /// Ripple Edit and Rolling Edit tools: grab the edit point nearest the pointer (⇧ adds it to the
    /// picked edit points). A roll at an edge with no neighbour trims that edge normally (Core's rule).
    private func beginEditPointTrim(at point: CGPoint, roll: Bool, single: Bool, extend: Bool) {
        guard let edit = hitTester()?.editPoint(near: point) else { return }
        let cutX = layoutModel.x(for: edit.time)
        let mode: TrimMode = roll ? .roll : .ripple
        if let outgoing = edit.outgoing, roll || point.x < cutX || edit.incoming == nil {
            beginTrim(outgoing, address: edit.address, edge: .tail, mode: mode, rateStretch: false, single: single, at: point, extend: extend)
        } else if let incoming = edit.incoming {
            beginTrim(incoming, address: edit.address, edge: .head, mode: mode, rateStretch: false, single: single, at: point, extend: extend)
        }
    }

    private func penMouseDown(_ id: UUID, address: TrackAddress, zone: ClipZone, at point: CGPoint, option: Bool) {
        guard let timeline, let clip = timeline.clip(id) else { return }
        let layout = layoutModel
        let rect = layout.clipRect(start: clip.start, end: clip.end, on: address)
        guard let band = RubberBand(clip: clip, kind: address.kind, rect: rect, layout: layout) else { return }
        let name = address.kind == .audio ? "Volume Keyframe" : "Opacity Keyframe"
        if case .rubberBand(let index?) = zone {
            let keyframe = band.value.keyframes[index]
            if option {
                session.editTimeline("Delete Keyframe") { $0.updateClip(id) { $0.editBand(address.kind) { $0.removeKeyframe(at: keyframe.time) } } }
                return
            }
            guard let base = session.beginInteractiveEdit() else { return }
            gesture = .keyframe(.init(clipID: id, address: address, base: base, originalTime: keyframe.time, rect: rect, name: name))
            return
        }
        guard case .rubberBand = zone else { return }
        if session.tool == .pen || band.value.isAnimated {
            // Add a keyframe where the band was clicked, then drag it.
            let time = rate.round(min(max(layout.time(atX: point.x), clip.start), clip.end))
            let source = clip.sourceTime(at: time)
            let value = band.value.value(at: source)
            guard let base = session.beginInteractiveEdit() else { return }
            var added = base
            added.updateClip(id) { $0.editBand(address.kind) { $0.setKeyframe(Keyframe(time: source, value: value)) } }
            session.previewInteractiveEdit(added)
            gesture = .keyframe(.init(clipID: id, address: address, base: added, originalTime: source, rect: rect, name: name))
        } else {
            guard let base = session.beginInteractiveEdit() else { return }
            gesture = .keyframe(.init(clipID: id, address: address, base: base, originalTime: nil, rect: rect,
                                      name: address.kind == .audio ? "Volume" : "Opacity"))
        }
    }

    // MARK: Drag

    func inputMouseDragged(to point: CGPoint, event: NSEvent) {
        lastPointer = point
        lastModifiers = event.modifierFlags
        drag(to: point)
        updateAutoscroll(point)
    }

    func drag(to point: CGPoint) {
        guard let gesture else { return }
        let layout = layoutModel
        let time = layout.time(atX: point.x)
        let modifiers = lastModifiers
        switch gesture {
        case .pending(let start, let grabbed, let address, let grabTime, _):
            guard hypot(point.x - start.x, point.y - start.y) >= Theme.Timeline.dragThreshold,
                  let base = session.beginInteractiveEdit() else { return }
            var ids = session.selectedClipIDs.contains(grabbed) ? session.selectedClipIDs : [grabbed]
            let linked = linkedEditing(ids)
            // The clips that will travel (Core adds the linked and grouped ones), so snapping ignores them all.
            if linked { ids = base.selectionExpanded(ids) }
            let clips = ids.compactMap { base.clip($0) }
            guard let blockStart = clips.map(\.start).min(), let blockEnd = clips.map(\.end).max() else { return }
            self.gesture = .move(.init(ids: ids, linked: linked, base: base, grabTime: grabTime, grabAddress: address,
                                       blockStart: blockStart, blockEnd: blockEnd))
            drag(to: point)

        case .move(var move):
            var delta = rate.round(move.blockStart + (time - move.grabTime)) - move.blockStart
            var snapLine: MediaTime?
            if let snap = snap([move.blockStart, move.blockEnd], by: delta, in: move.base, excluding: move.ids) {
                delta = snap.delta
                snapLine = snap.line
            }
            delta = max(delta, -move.blockStart)
            let newStart = move.blockStart + delta
            let trackDelta = clampedTrackDelta(move, pointY: point.y, layout: layout)
            let videoDelta = move.grabAddress.kind == .video ? trackDelta : 0
            let audioDelta = move.grabAddress.kind == .audio ? trackDelta : 0
            var result = move.base
            move.resultIDs = nil
            if modifiers.contains(.option) && modifiers.contains(.command) {
                move.name = "Rearrange"
                if !result.rearrange(move.ids, to: newStart, videoTrackDelta: videoDelta, audioTrackDelta: audioDelta) { result = move.base }
            } else if modifiers.contains(.option) {
                move.name = "Duplicate"
                move.resultIDs = Set(result.duplicate(move.ids, to: newStart, videoTrackDelta: videoDelta, audioTrackDelta: audioDelta,
                                                      mode: .overwrite))
            } else {
                move.name = modifiers.contains(.command) ? "Insert" : "Move"
                // `move.ids` already holds the linked and grouped partners (expanded once, when the drag began),
                // so each mouse move is the plain operation: expanding again per move costs as much as a third
                // of the move itself on a long sequence.
                if !result.move(move.ids, by: delta, videoTrackDelta: videoDelta, audioTrackDelta: audioDelta,
                                mode: modifiers.contains(.command) ? .insert : .overwrite) { result = move.base }
            }
            overlay.snapTime = snapLine
            overlay.insertTime = modifiers.contains(.command) ? newStart : nil
            self.gesture = .move(move)
            session.previewInteractiveEdit(result)
            showHUD("\(signed(delta))", at: point)

        case .trim(let trim):
            var target = rate.round(trim.originalEdge + (time - trim.grabTime))
            var snapLine: MediaTime?
            if let snap = snap([trim.originalEdge], by: target - trim.originalEdge, in: trim.base, excluding: trim.excluded,
                               keyframeClips: Set(trim.points.map(\.clipID))) {
                target = trim.originalEdge + snap.delta
                snapLine = snap.line
            }
            var result = trim.base
            let reached: MediaTime
            if trim.rateStretch {
                reached = result.rateStretch(trim.primary, edge: trim.edge, to: target, linked: trim.linked)
            } else {
                reached = trim.originalEdge + result.trim(trim.points, by: target - trim.originalEdge, mode: trim.mode, linked: trim.linked)
            }
            overlay.snapTime = snapLine == reached ? reached : nil
            var cut = overlay.highlightCut
            cut?.time = reached
            overlay.highlightCut = cut
            session.previewInteractiveEdit(result)
            let delta = reached - trim.originalEdge
            let duration = result.clip(trim.primary)?.duration ?? .zero
            var readout = "\(signed(delta))   \(Timecode.string(for: duration, rate: rate))"
            if trim.rateStretch, let speed = result.clip(trim.primary)?.speed { readout += "   \(Int((speed * 100).rounded()))%" }
            showHUD(readout, at: point)
            onTrimPreview?(TimelineTrimPreview(outgoingFrame: reached - rate.frameDuration, incomingFrame: reached, delta: delta, duration: duration))

        case .slip(let slip):
            let delta = rate.round(time - slip.grabTime)
            var result = slip.base
            // Dragging right moves the picture right: slip shows earlier source, slide moves the clip later.
            let applied = slip.slide ? result.slide([slip.id], by: delta, linked: slip.linked)
                                     : result.slip([slip.id], by: -delta, linked: slip.linked)
            session.previewInteractiveEdit(result)
            guard let clip = result.clip(slip.id) else { return }
            let shown = slip.slide ? applied : -applied
            let sourceIn = Timecode.string(for: clip.sourceRange.start, rate: rate)
            showHUD("\(signed(shown))   In \(sourceIn)", at: point)
            onTrimPreview?(TimelineTrimPreview(outgoingFrame: clip.start, incomingFrame: clip.end - rate.frameDuration, delta: shown, duration: clip.duration))

        case .fade(let id, let fadeIn, let base):
            guard let clip = base.clip(id) else { return }
            var result = base
            let length: MediaTime
            if fadeIn {
                length = min(max(rate.round(time) - clip.start, .zero), clip.duration - clip.fadeOut)
                result.updateClip(id) { $0.fadeIn = length }
            } else {
                length = min(max(clip.end - rate.round(time), .zero), clip.duration - clip.fadeIn)
                result.updateClip(id) { $0.fadeOut = length }
            }
            session.previewInteractiveEdit(result)
            showHUD("Fade \(Timecode.string(for: length, rate: rate))", at: point)

        case .transition(let id, let zone, let base, let original, let grabTime):
            let delta = rate.round(time - grabTime)
            var result = base
            let applied: TimeRange?
            let frame = rate.frameDuration
            switch zone {
            case .body:
                applied = result.moveTransition(id, by: delta)
            case .head:
                // A transition stays at least a frame long.
                result.moveTransitionEdge(id, edge: .start, to: min(original.start + delta, original.end - frame))
                applied = result.transition(id)?.transition.range
            case .tail:
                result.moveTransitionEdge(id, edge: .end, to: max(original.end + delta, original.start + frame))
                applied = result.transition(id)?.transition.range
            }
            session.previewInteractiveEdit(result)
            if let applied { showHUD(Timecode.string(for: applied.duration, rate: rate), at: point) }

        case .keyframe(let drag):
            guard let clip = drag.base.clip(drag.clipID),
                  let band = RubberBand(clip: clip, kind: drag.address.kind, rect: drag.rect, layout: layout) else { return }
            let value = band.value(atY: point.y)
            var result = drag.base
            if let original = drag.originalTime {
                let keepTime = modifiers.contains(.shift)
                let timelineTime = rate.round(min(max(time, clip.start), clip.end))
                let source = keepTime ? original : clip.sourceTime(at: timelineTime)
                result.updateClip(drag.clipID) { clip in
                    clip.editBand(drag.address.kind) { animated in
                        let interpolation = animated.keyframe(at: original)?.interpolation ?? .linear
                        animated.removeKeyframe(at: original)
                        animated.setKeyframe(Keyframe(time: source, value: .number(value), interpolation: interpolation))
                    }
                }
            } else {
                result.updateClip(drag.clipID) { $0.editBand(drag.address.kind) { $0.base = .number(value) } }
            }
            session.previewInteractiveEdit(result)
            showHUD(drag.address.kind == .audio ? String(format: "%+.1f dB", value) : "\(Int((value * 100).rounded()))%", at: point)

        case .marquee(let start, let base, let extending, var started):
            if !started {
                guard hypot(point.x - start.x, point.y - start.y) >= Theme.Timeline.dragThreshold else { return }
                started = true
                self.gesture = .marquee(start: start, base: base, extending: extending, started: true)
            }
            let rect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y))
            overlay.marquee = rect
            var hits = hitTester()?.clips(in: rect) ?? []
            if let timeline { hits = timeline.selectionExpanded(hits, linked: session.isLinkedSelectionEnabled, grouped: true) }
            liveSelection = extending ? base.symmetricDifference(hits) : hits

        case .hand(let start, let startTime, let video, let audio, let kind):
            scroll(toStart: startTime - layout.duration(ofWidth: point.x - start.x))
            if kind == .video { videoOffset = video + (point.y - start.y) } else if kind == .audio { audioOffset = audio - (point.y - start.y) }
            clampOffsets()
            viewStateDidChange()

        case .divider(let startY, let startFraction):
            let height = clipAreaFrame.height - TimelineLayout.dividerHeight
            setDividerFraction(startFraction + (point.y - startY) / max(height, 1))

        case .trackHeight(let address, let base, let startY, let startHeight):
            // Video rows grow upward (drag their top edge up); audio rows grow downward.
            let delta = Double(point.y - startY) * (address.kind == .video ? -1 : 1)
            let height = min(max(startHeight + delta, Double(Theme.Timeline.trackHeightMin)), Double(Theme.Timeline.trackHeightMax))
            var result = base
            if var track = result[address] { track.height = height.rounded(); result[address] = track }
            session.previewInteractiveEdit(result)
        }
    }

    private func clampedTrackDelta(_ move: TimelineGesture.Move, pointY: CGFloat, layout: TimelineLayout) -> Int {
        let kind = move.grabAddress.kind
        guard let target = layout.nearestTrack(of: kind, atY: pointY) else { return 0 }
        var delta = target.address.index - move.grabAddress.index
        let indices = move.base.trackAddresses.filter { $0.kind == kind }.filter { address in
            move.base[address]?.clips.contains { move.ids.contains($0.id) } ?? false
        }.map(\.index)
        guard let low = indices.min(), let high = indices.max() else { return 0 }
        let count = move.base.tracks(kind).count
        delta = min(max(delta, -low), count - 1 - high)
        return delta
    }

    // MARK: Up and cancel

    func inputMouseUp(at point: CGPoint, event: NSEvent) {
        lastModifiers = event.modifierFlags
        guard let gesture else { return }
        self.gesture = nil
        switch gesture {
        case .pending(_, _, _, _, let reselect):
            if let reselect { select(reselect) }
        case .move(let move):
            session.commitInteractiveEdit(move.name)
            if let ids = move.resultIDs { select(ids) }
        case .trim(let trim):
            session.commitInteractiveEdit(SessionCommands.trimName(trim.mode, rateStretch: trim.rateStretch, multi: trim.points.count > 1))
        case .slip(let slip):
            session.commitInteractiveEdit(slip.slide ? "Slide" : "Slip")
        case .fade(_, let fadeIn, _):
            session.commitInteractiveEdit(fadeIn ? "Fade In" : "Fade Out")
        case .transition(_, let zone, _, _, _):
            session.commitInteractiveEdit(zone == .body ? "Move Transition" : "Trim Transition")
        case .keyframe(let drag):
            session.commitInteractiveEdit(drag.name)
        case .marquee(_, _, _, let started):
            if started, let live = liveSelection { select(live) }
            liveSelection = nil
        case .trackHeight:
            session.commitInteractiveEdit("Track Height")
        case .hand, .divider:
            break
        }
        endGestureDisplay()
        inputView.updateCursor(at: point)
    }

    /// Escape during a drag: puts everything back.
    @discardableResult
    func cancelGesture() -> Bool {
        guard let gesture else { return false }
        self.gesture = nil
        switch gesture {
        case .move, .trim, .slip, .fade, .transition, .keyframe, .trackHeight: session.cancelInteractiveEdit()
        case .hand(_, let startTime, let video, let audio, _):
            self.startTime = startTime
            videoOffset = video
            audioOffset = audio
            viewStateDidChange()
        case .divider(_, let fraction): setDividerFraction(fraction)
        case .marquee, .pending: break
        }
        liveSelection = nil
        endGestureDisplay()
        return true
    }

    private func endGestureDisplay() {
        overlay.snapTime = nil
        overlay.insertTime = nil
        overlay.marquee = nil
        overlay.highlightCut = nil
        hud.isHidden = true
        autoscrollTimer?.invalidate()
        autoscrollTimer = nil
        onTrimPreview?(nil)
        clipView.requestFrame()
    }

    // MARK: Hover

    func inputMouseMoved(to point: CGPoint, event: NSEvent) {
        lastPointer = point
        lastModifiers = event.modifierFlags
        switch session.tool {
        case .razor:
            guard let timeline, let tester = hitTester() else { return }
            let time = snapped(rate.round(layoutModel.time(atX: point.x)), in: timeline)
            let hit = tester.hit(point)
            let linked = session.isLinkedSelectionEnabled && !event.modifierFlags.contains(.option)
            let addresses = event.modifierFlags.contains(.shift) ? timeline.trackAddresses
                : (hit.clipID.map { id in (linked ? timeline.linkedClipIDs(id) : [id]).compactMap { timeline.locate($0)?.address } } ?? [])
            overlay.razor = addresses.isEmpty ? nil : (time, addresses)
        case .rippleEdit, .rollingEdit:
            overlay.highlightCut = hitTester()?.editPoint(near: point)
        default:
            if overlay.razor != nil { overlay.razor = nil }
        }
    }

    func inputMouseExited() {
        guard gesture == nil else { return }
        overlay.razor = nil
        overlay.highlightCut = nil
    }

    // MARK: Razor and opening

    func razor(at point: CGPoint, hit: TimelineHit, allTracks: Bool, single: Bool) {
        guard let timeline else { return }
        let time = snapped(rate.round(layoutModel.time(atX: point.x)), in: timeline)
        if allTracks {
            session.editTimeline("Razor All Tracks") { $0.addEditToAllTracks(at: time) }
        } else if let id = hit.clipID {
            let linked = session.isLinkedSelectionEnabled && !single
            session.editTimeline("Razor") { $0.split(at: time, clipIDs: [id], linked: linked) }
        }
    }

    /// Double-click: a media clip opens in the source monitor, a nested sequence opens in the timeline.
    func openClip(_ id: UUID) {
        guard let clip = timeline?.clip(id) else { return }
        switch clip.content {
        case .media(let assetID): session.openInSource(assetID)
        case .nested(let timelineID): session.activateTimeline(timelineID)
        default: break
        }
    }

    // MARK: Scroll wheel and pinch

    func inputScroll(_ event: NSEvent, at point: CGPoint) {
        let layout = layoutModel
        if event.modifierFlags.contains(.option) {
            let amount = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
            zoom(to: pointsPerSecond * exp(Double(amount) * 0.01), aboutX: point.x)
            return
        }
        var dx = event.scrollingDeltaX
        var dy = event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas {
            // A mouse wheel scrolls time; with ⇧, tracks.
            if event.modifierFlags.contains(.shift) { dx = 0; dy *= 10 } else { dx = dy * 10; dy = 0 }
        }
        if dx != 0 { scroll(toStart: startTime - layout.duration(ofWidth: dx)) }
        if dy != 0 {
            let kind: TrackKind = point.y < layout.dividerY ? .video : .audio
            scrollTracks(kind, by: kind == .video ? dy : -dy)
        }
    }

    func inputMagnify(_ event: NSEvent, at point: CGPoint) {
        zoom(to: pointsPerSecond * (1 + Double(event.magnification)), aboutX: point.x)
    }

    // MARK: Autoscroll while dragging past an edge

    private func updateAutoscroll(_ point: CGPoint) {
        let width = clipAreaFrame.width
        let outside = point.x < 0 || point.x > width
        guard outside, gesture != nil else {
            autoscrollTimer?.invalidate()
            autoscrollTimer = nil
            return
        }
        guard autoscrollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoscrollTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoscrollTimer = timer
    }

    private func autoscrollTick() {
        guard let point = lastPointer, gesture != nil else {
            autoscrollTimer?.invalidate()
            autoscrollTimer = nil
            return
        }
        let width = clipAreaFrame.width
        let distance = point.x < 0 ? point.x : point.x > width ? point.x - width : 0
        guard distance != 0 else { return }
        let speed = min(max(abs(distance), 4), 80) * (distance < 0 ? -1 : 1)
        scroll(toStart: startTime + layoutModel.duration(ofWidth: speed))
        drag(to: point)
    }

    // MARK: HUD

    func showHUD(_ text: String, at point: CGPoint) {
        let area = clipAreaFrame
        if hud.text != text { hud.text = text }
        let size = hud.fittingSize
        var origin = CGPoint(x: area.minX + point.x + 14, y: area.minY + point.y - size.height - 10)
        origin.x = min(max(origin.x, area.minX + 2), area.maxX - size.width - 2)
        origin.y = min(max(origin.y, area.minY + 2), area.maxY - size.height - 2)
        let frame = CGRect(origin: origin, size: size)
        if hud.frame != frame { hud.frame = frame }
        if hud.isHidden { hud.isHidden = false }
    }

    func signed(_ time: MediaTime) -> String {
        (time.ticks < 0 ? "−" : "+") + Timecode.string(for: MediaTime(ticks: abs(time.ticks)), rate: rate)
    }
}

extension Clip {
    /// Edits the value the rubber band shows: volume on audio tracks, opacity on video tracks.
    mutating func editBand(_ kind: TrackKind, _ body: (inout AnimatedValue) -> Void) {
        if kind == .audio { body(&volume) } else { body(&transform.opacity) }
    }
}
