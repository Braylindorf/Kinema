// OWNER: Timeline workstream. Context menus (clips, transitions, gaps, track headers, the ruler) and drops:
// files from Finder (imported through `session.importMedia`, then placed), and `KinemaPasteboard` items
// from other panels — assets and sequences land as clips with a live preview (⌘ = insert; above the top
// video track or below the last audio track makes a new track), effects and presets highlight their clip,
// transitions highlight their cut.
import AppKit
import KinemaAudio
import KinemaCore
import KinemaRender

extension TimelinePanelView {
    // MARK: Context menus

    func contextMenu(at point: CGPoint) -> NSMenu? {
        guard let timeline, let tester = hitTester() else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let hit = tester.hit(point)
        switch hit {
        case .clip(let id, _, _):
            if !session.selectedClipIDs.contains(id) { select(selectionFor(id, single: false)) }
            let ids = session.selectedClipIDs
            let clips = ids.compactMap { timeline.clip($0) }
            menu.addItem(menuItem("Cut", key: "x", modifiers: .command) { [weak self] in self?.cut(nil) })
            menu.addItem(menuItem("Copy", key: "c", modifiers: .command) { [weak self] in self?.copy(nil) })
            menu.addItem(menuItem("Paste", key: "v", modifiers: .command) { [weak self] in self?.paste(nil) })
            menu.addItem(.separator())
            menu.addItem(menuItem("Delete", key: "\u{8}") { [weak self] in self?.delete(nil) })
            menu.addItem(menuItem("Ripple Delete", key: "\u{8}", modifiers: .shift) { [weak self] in self?.rippleDelete(nil) })
            menu.addItem(.separator())
            menu.addItem(menuItem("Enable", key: "e", modifiers: .shift, state: clips.allSatisfy(\.isEnabled)) { [weak self] in self?.toggleClipEnabled(nil) })
            let linked = commands.selectionIsLinked
            menu.addItem(menuItem(linked ? "Unlink" : "Link", key: "l", modifiers: .command, enabled: clips.count > 1) { [weak self] in self?.linkUnlink(nil) })
            menu.addItem(menuItem("Group", key: "g", modifiers: .command, enabled: clips.count > 1) { [weak self] in self?.groupClips(nil) })
            menu.addItem(menuItem("Ungroup", key: "g", modifiers: [.command, .shift], enabled: clips.contains { $0.groupID != nil }) { [weak self] in
                self?.ungroupClips(nil)
            })
            menu.addItem(.separator())
            menu.addItem(menuItem("Speed/Duration…", key: "r", modifiers: .command) { [weak self] in self?.showSpeedDuration() })
            if let clip = timeline.clip(id), timeline.locate(id)?.address.kind == .video {
                // At the playhead when it is over the clip (as Premiere does), otherwise where the menu opened.
                let playhead = session.program.currentTime
                let time = clip.range.contains(playhead) ? playhead : min(max(rate.floor(layoutModel.time(atX: point.x)), clip.start), clip.end - rate.frameDuration)
                menu.addItem(menuItem("Add Frame Hold", enabled: clip.frameHold == nil) { [weak self] in self?.perform { $0.addFrameHold(id, at: time) } })
                menu.addItem(menuItem("Insert Frame Hold Segment") { [weak self] in self?.perform { $0.insertFrameHoldSegment(id, at: time) } })
                let held = Set(clips.filter { $0.frameHold != nil }.map(\.id))
                menu.addItem(menuItem("Clear Frame Hold", enabled: !held.isEmpty) { [weak self] in self?.perform { $0.clearFrameHold(held) } })
            }
            menu.addItem(menuItem("Join Through Edits", enabled: !commands.throughEdits(touching: ids).isEmpty) { [weak self] in self?.perform { $0.joinThroughEdits() } })
            menu.addItem(.separator())
            menu.addItem(menuItem("Apply Default Transitions", key: "D") { [weak self] in self?.applyDefaultTransitionsToSelection(nil) })
            let labels = NSMenuItem(title: "Label", action: nil, keyEquivalent: "")
            let labelMenu = NSMenu()
            labelMenu.addItem(menuItem("None") { [weak self] in self?.perform { $0.setLabel(nil) } })
            for color in LabelColor.allCases {
                let item = menuItem(color.rawValue.capitalized, state: clips.allSatisfy { $0.label == color }) { [weak self] in self?.perform { $0.setLabel(color) } }
                item.image = Self.swatch(Theme.NS.label(color))
                labelMenu.addItem(item)
            }
            labels.submenu = labelMenu
            menu.addItem(labels)
            if let clip = timeline.clip(id) {
                menu.addItem(.separator())
                switch clip.content {
                case .media: menu.addItem(menuItem("Open in Source Monitor") { [weak self] in self?.openClip(id) })
                case .nested: menu.addItem(menuItem("Open Sequence") { [weak self] in self?.openClip(id) })
                default: break
                }
            }
        case .transition(let id, _, _):
            session.selectedTransitionID = id
            clipView.requestFrame()
            menu.addItem(menuItem("Delete Transition") { [weak self] in self?.session.editTimeline("Delete Transition") { $0.removeTransition(id) } })
            let current = timeline.transition(id)?.transition.range.duration
            let durations = NSMenuItem(title: "Duration", action: nil, keyEquivalent: "")
            let durationMenu = NSMenu()
            for frames in [rate.timecodeBase / 2, rate.timecodeBase, rate.timecodeBase * 2] {
                let length = rate.time(ofFrame: frames)
                durationMenu.addItem(menuItem(Timecode.string(forFrame: frames, rate: rate), state: current == length) { [weak self] in
                    self?.session.editTimeline("Transition Duration") { $0.setTransitionDuration(id, to: length) }
                })
            }
            durations.submenu = durationMenu
            menu.addItem(durations)
            let alignment = NSMenuItem(title: "Alignment", action: nil, keyEquivalent: "")
            let alignmentMenu = NSMenu()
            let aligned = timeline.alignment(ofTransition: id)
            for (title, value) in [("Center at Cut", TransitionAlignment.center), ("Start at Cut", .startAtCut), ("End at Cut", .endAtCut)] {
                alignmentMenu.addItem(menuItem(title, state: aligned == value) { [weak self] in self?.alignTransition(id, value) })
            }
            alignment.submenu = alignmentMenu
            menu.addItem(alignment)
        case .gap(let address, let range):
            select([])
            selectedGap = (address, range)
            menu.addItem(menuItem("Close Gap", key: "\u{8}", modifiers: .shift) { [weak self] in self?.rippleDelete(nil) })
            menu.addItem(menuItem("Close All Gaps") { [weak self] in self?.perform { $0.closeAllGaps() } })
        case .emptyTrack, .none, .divider:
            menu.addItem(menuItem("Paste", key: "v", modifiers: .command) { [weak self] in self?.paste(nil) })
            menu.addItem(menuItem("Add Marker", key: "m") { [weak self] in self?.addMarker(nil) })
            menu.addItem(menuItem("Close All Gaps") { [weak self] in self?.perform { $0.closeAllGaps() } })
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// Puts a transition at the cut by `alignment`, keeping its duration where the handles allow.
    func alignTransition(_ id: UUID, _ alignment: TransitionAlignment) {
        guard let duration = timeline?.transition(id)?.transition.range.duration else { return }
        session.editTimeline("Transition Alignment") { $0.setTransitionDuration(id, to: duration, alignment: alignment) }
    }

    func trackMenu(for address: TrackAddress) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let count = timeline?.tracks(address.kind).count ?? 0
        menu.addItem(menuItem("Rename…") { [weak self] in self?.headers.rows[address]?.beginRename() })
        menu.addItem(.separator())
        menu.addItem(menuItem("Add Video Track") { [weak self] in self?.addVideoTrack(nil) })
        menu.addItem(menuItem("Add Audio Track") { [weak self] in self?.addAudioTrack(nil) })
        menu.addItem(menuItem("Delete Track", enabled: count > 1) { [weak self] in
            self?.session.editTimeline("Delete Track") { $0.removeTrack(address) }
        })
        menu.addItem(.separator())
        let heights = NSMenuItem(title: "Track Height", action: nil, keyEquivalent: "")
        let heightMenu = NSMenu()
        for (name, height) in [("Small", Theme.Timeline.trackHeightSmall), ("Medium", Theme.Timeline.trackHeightMedium), ("Large", Theme.Timeline.trackHeightLarge)] {
            heightMenu.addItem(menuItem(name, state: timeline?[address].map { CGFloat($0.height) == height } ?? false) { [weak self] in
                self?.setTrackHeight(Double(height), for: [address])
            })
        }
        heightMenu.addItem(.separator())
        for (name, height) in [("All Small", Theme.Timeline.trackHeightSmall), ("All Medium", Theme.Timeline.trackHeightMedium), ("All Large", Theme.Timeline.trackHeightLarge)] {
            heightMenu.addItem(menuItem(name) { [weak self] in
                guard let self, let timeline = self.timeline else { return }
                self.setTrackHeight(Double(height), for: timeline.trackAddresses.filter { $0.kind == address.kind })
            })
        }
        heights.submenu = heightMenu
        menu.addItem(heights)
        return menu
    }

    func setTrackHeight(_ height: Double, for addresses: [TrackAddress]) {
        session.editTimeline("Track Height") { timeline in
            for address in addresses { if var track = timeline[address] { track.height = height; timeline[address] = track } }
        }
    }

    func rulerMenu(atX x: CGFloat) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(menuItem("Add Marker", key: "m") { [weak self] in self?.addMarker(nil) })
        menu.addItem(menuItem("Remove All Markers", enabled: !(timeline?.markers.isEmpty ?? true)) { [weak self] in self?.perform { $0.clearAllMarkers() } })
        menu.addItem(.separator())
        menu.addItem(menuItem("Mark In", key: "i") { [weak self] in self?.commands.markIn(.program) })
        menu.addItem(menuItem("Mark Out", key: "o") { [weak self] in self?.commands.markOut(.program) })
        menu.addItem(menuItem("Clear In and Out", enabled: timeline?.inPoint != nil || timeline?.outPoint != nil) { [weak self] in self?.commands.clearMarks(.program, in: true, out: true) })
        menu.addItem(.separator())
        let follow = NSMenuItem(title: "Playback Auto-Scrolling", action: nil, keyEquivalent: "")
        let followMenu = NSMenu()
        for (name, mode) in [("Page Scroll", TimelineAutoScroll.page), ("Smooth Scroll", .smooth), ("No Scroll", .off)] {
            followMenu.addItem(menuItem(name, state: autoScroll == mode) { [weak self] in self?.autoScroll = mode })
        }
        follow.submenu = followMenu
        menu.addItem(follow)
        return menu
    }

    private static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 2, yRadius: 2).fill()
            return true
        }
    }

    // MARK: Drops

    /// Where a drop at `point` lands: the time (snapped, frame-aligned), the video and audio tracks, and
    /// whether a new track is needed (dropped beyond the outermost track).
    struct DropTarget: Equatable {
        var time: MediaTime
        var videoTrack: Int?
        var audioTrack: Int?
        var newVideoTrack = false
        var newAudioTrack = false
    }

    func dropTarget(at point: CGPoint, in timeline: Timeline) -> DropTarget {
        let layout = layoutModel
        let time = snapped(timeline.frameRate.round(max(layout.time(atX: point.x), .zero)), in: timeline)
        var target = DropTarget(time: time, videoTrack: timeline.videoTracks.isEmpty ? nil : 0, audioTrack: timeline.audioTracks.isEmpty ? nil : 0)
        if point.y < layout.dividerY {
            if let nearest = layout.nearestTrack(of: .video, atY: point.y) {
                target.videoTrack = nearest.beyond ? timeline.videoTracks.count : nearest.address.index
                target.newVideoTrack = nearest.beyond
                target.audioTrack = min(nearest.address.index, max(timeline.audioTracks.count - 1, 0))
            }
        } else if let nearest = layout.nearestTrack(of: .audio, atY: point.y) {
            target.audioTrack = nearest.beyond ? timeline.audioTracks.count : nearest.address.index
            target.newAudioTrack = nearest.beyond
        }
        return target
    }

    /// The clips a drop of `contents` at `target` puts on the timeline (after any new tracks are added).
    /// An asset dragged by the source monitor's video-only or audio-only handle leaves the other part out.
    func dropPlacements(_ contents: KinemaPasteboard.Contents, target: DropTarget, in timeline: Timeline) -> [PlacedClip] {
        var timeline = timeline
        if target.newVideoTrack { timeline.addTrack(.video) }
        if target.newAudioTrack { timeline.addTrack(.audio) }
        var cursor = target.time
        var placed: [PlacedClip] = []
        for drag in contents.assets {
            guard let asset = assetsByID[drag.assetID] ?? session.project.asset(drag.assetID) else { continue }
            var clips = timeline.makeClips(for: asset, at: cursor, videoTrack: drag.includesVideo ? target.videoTrack : nil,
                                           audioTrack: drag.includesAudio ? target.audioTrack : nil)
            if asset.kind == .image {
                for index in clips.indices { clips[index].clip.duration = timeline.frameRate.round(stillDuration) }
            }
            placed += clips
            cursor = clips.map(\.clip.end).max() ?? cursor
        }
        for id in contents.sequences where id != timeline.id {
            guard let nested = session.project.timeline(id), nested.duration.ticks > 0 else { continue }
            let link = UUID()
            var video = Clip(name: nested.name, content: .nested(timelineID: id), start: cursor, duration: nested.duration,
                             sourceLimit: TimeRange(start: .zero, duration: nested.duration))
            video.linkID = link
            if let track = target.videoTrack { placed.append(PlacedClip(video, on: .video(track))) }
            if let track = target.audioTrack, nested.audioTracks.contains(where: { !$0.clips.isEmpty }) {
                var audio = video
                audio.id = UUID()
                placed.append(PlacedClip(audio, on: .audio(track)))
            }
            cursor += nested.duration
        }
        return placed
    }

    /// The effects a drop carries (presets as their saved instances), each with a fresh id, and their kind.
    func droppedEffects(_ contents: KinemaPasteboard.Contents) -> [(EffectInstance, EffectKind)] {
        var result: [(EffectInstance, EffectKind)] = []
        for id in contents.effects {
            guard let descriptor = EffectCatalog.descriptor(for: id) else { continue }
            result.append((descriptor.makeInstance(), descriptor.kind))
        }
        for id in contents.effectPresets {
            guard let preset = EffectLibrary.shared.preset(id), let descriptor = EffectCatalog.descriptor(for: preset.effect.typeID) else { continue }
            var instance = preset.effect
            instance.id = UUID()
            result.append((instance, descriptor.kind))
        }
        return result
    }

    /// The kind of track a dropped transition belongs on.
    static func transitionKind(_ id: String) -> TrackKind? {
        guard let descriptor = EffectCatalog.transition(for: id) else { return nil }
        return descriptor.kind == .audio ? .audio : .video
    }

    func dropUpdated(_ pasteboard: NSPasteboard, at point: CGPoint, modifiers: NSEvent.ModifierFlags) -> NSDragOperation {
        let contents = KinemaPasteboard.contents(of: pasteboard)
        guard !contents.isEmpty else { return [] }
        var next = TimelineOverlay()
        guard let timeline, let tester = hitTester() else {
            overlay = next
            return contents.placesClips || !contents.files.isEmpty ? .copy : []
        }
        if contents.appliesToClip {
            let kinds = Set(droppedEffects(contents).map { $0.1 == .audio ? TrackKind.audio : .video })
            let hit = tester.hit(point)
            if let id = hit.clipID, let kind = hit.address?.kind, kinds.contains(kind) { next.highlightClip = id }
            overlay = next
            return next.highlightClip == nil ? [] : .copy
        }
        if let typeID = contents.transitions.first {
            if let cut = transitionDropCut(at: point, tester: tester), cut.address.kind == Self.transitionKind(typeID) { next.highlightCut = cut }
            overlay = next
            return next.highlightCut == nil ? [] : .copy
        }
        let target = dropTarget(at: point, in: timeline)
        if contents.placesClips {
            next.dropPreview = dropPlacements(contents, target: target, in: timeline).map { ($0.address, $0.clip.range) }
            if modifiers.contains(.command) { next.insertTime = target.time }
            overlay = next
            return next.dropPreview.isEmpty ? [] : .copy
        }
        // Files: the duration isn't known until import; show where they will start.
        next.insertTime = target.time
        overlay = next
        return .copy
    }

    private func transitionDropCut(at point: CGPoint, tester: TimelineHitTester) -> TimelineEditPoint? {
        if let edit = tester.editPoint(near: point) { return edit }
        // Anywhere over a clip: its nearer edge.
        guard case .clip(let id, let address, _) = tester.hit(point), let clip = timeline?.clip(id) else { return nil }
        let time = layoutModel.time(atX: point.x)
        let head = (time - clip.start) < (clip.end - time)
        let track = timeline?[address]
        return head ? TimelineEditPoint(address: address, time: clip.start, outgoing: track?.clips.last { $0.end == clip.start }?.id, incoming: id)
                    : TimelineEditPoint(address: address, time: clip.end, outgoing: id, incoming: track?.clips.first { $0.start == clip.end }?.id)
    }

    func dropEnded() {
        overlay.dropPreview = []
        overlay.insertTime = nil
        overlay.highlightClip = nil
        overlay.highlightCut = nil
    }

    @discardableResult
    func performDrop(_ pasteboard: NSPasteboard, at point: CGPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
        defer { dropEnded() }
        let mode: PlaceMode = modifiers.contains(.command) ? .insert : .overwrite
        let contents = KinemaPasteboard.contents(of: pasteboard)
        if !contents.files.isEmpty, !contents.placesClips, !contents.appliesToClip, contents.transitions.isEmpty {
            let target = timeline.map { dropTarget(at: point, in: $0) }
            let urls = contents.files
            Task { [weak self] in
                guard let self else { return }
                let assets = await session.importMedia(MediaFiles.collect(urls).flatMap(\.files))
                guard !assets.isEmpty else { return }
                let dropped = KinemaPasteboard.Contents(assets: assets.map { KinemaPasteboard.AssetDrag(assetID: $0.id) })
                if let target, let timeline = self.timeline {
                    place(dropped, target: target, in: timeline, mode: mode)
                } else {
                    session.addToTimeline(assets.map(\.id), at: .zero, mode: mode)
                }
            }
            return true
        }
        return drop(contents, at: point, mode: mode)
    }

    /// Drops `contents` at `point` (also the test entry point): clips land where the preview showed,
    /// effects go on the clip under the pointer (and the rest of the selection, when it is selected),
    /// a transition goes on the cut nearest the pointer on a track of its kind.
    @discardableResult
    func drop(_ contents: KinemaPasteboard.Contents, at point: CGPoint, mode: PlaceMode) -> Bool {
        guard let timeline, let tester = hitTester() else {
            // No sequence yet: assets make one that matches the first.
            if !contents.assets.isEmpty { session.addToTimeline(contents.assets.map(\.assetID), at: .zero, mode: mode); return true }
            return false
        }
        if contents.appliesToClip {
            let hit = tester.hit(point)
            guard let id = hit.clipID, let kind = hit.address?.kind else { return false }
            let effects = droppedEffects(contents).filter { ($0.1 == .audio ? TrackKind.audio : .video) == kind }.map(\.0)
            guard !effects.isEmpty else { return false }
            let targets = session.selectedClipIDs.contains(id) ? session.selectedClipIDs.filter { timeline.locate($0)?.address.kind == kind } : [id]
            session.editTimeline(effects.count == 1 ? "Apply Effect" : "Apply Effects") { timeline in
                for target in targets { timeline.updateClip(target) { $0.effects += effects.map { var e = $0; e.id = UUID(); return e } } }
            }
            if !session.selectedClipIDs.contains(id) { select(selectionFor(id, single: false)) }
            return true
        }
        if let typeID = contents.transitions.first {
            guard let cut = transitionDropCut(at: point, tester: tester), cut.address.kind == Self.transitionKind(typeID) else { return false }
            var added = false
            perform { added = $0.addTransition(typeID, at: cut.time, on: cut.address) }
            return added
        }
        return place(contents, target: dropTarget(at: point, in: timeline), in: timeline, mode: mode)
    }

    @discardableResult
    private func place(_ contents: KinemaPasteboard.Contents, target: DropTarget, in timeline: Timeline, mode: PlaceMode) -> Bool {
        let placed = dropPlacements(contents, target: target, in: timeline)
        guard !placed.isEmpty else { return false }
        session.editTimeline(mode == .insert ? "Insert" : "Overwrite") { timeline in
            if target.newVideoTrack { timeline.addTrack(.video) }
            if target.newAudioTrack { timeline.addTrack(.audio) }
            timeline.place(placed, mode: mode)
        }
        select(Set(placed.map(\.clip.id)))
        return true
    }
}
