// OWNER: App workstream (A1). Drops on the monitors, read through `KinemaPasteboard`: an asset dropped on
// the source monitor opens there; assets and sequences dropped on the program monitor go into the
// sequence at the playhead (overwrite, ⌘ inserts), on the targeted tracks; effects and presets dropped on
// the program monitor go on the selected clips; Finder files are imported first.
import AppKit
import KinemaCore

extension MonitorOverlayView {
    func registerDrops() {
        registerForDraggedTypes([.fileURL] + KinemaPasteboard.allTypes)
    }

    /// What a drop of `contents` would do here, or nil when it can't land.
    func dropAction(_ contents: KinemaPasteboard.Contents) -> NSDragOperation {
        switch target {
        case .source:
            return contents.assets.isEmpty && contents.files.isEmpty ? [] : .copy
        case .program:
            if contents.placesClips || !contents.files.isEmpty { return .copy }
            if contents.appliesToClip, !session.selectedClipIDs.isEmpty { return .copy }
            return []
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let operation = dropAction(KinemaPasteboard.contents(of: sender.draggingPasteboard))
        isDropTarget = operation != []
        return operation
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { isDropTarget = false }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isDropTarget = false
        return performDrop(KinemaPasteboard.contents(of: sender.draggingPasteboard), insert: NSEvent.modifierFlags.contains(.command))
    }

    /// Drops `contents` (also the self-test's and the tests' entry point).
    @discardableResult
    func performDrop(_ contents: KinemaPasteboard.Contents, insert: Bool) -> Bool {
        guard dropAction(contents) != [] else { return false }
        let commands = SessionCommands(session, transitionDuration: AppSettings.shared.transitionDuration(at: session.timeline?.frameRate ?? .fps30))
        if !contents.files.isEmpty, !contents.placesClips {
            let urls = MediaFiles.collect(contents.files).flatMap(\.files)
            Task { [weak self] in
                guard let self else { return }
                let assets = await session.importMedia(urls)
                guard let first = assets.first else { return }
                if target == .source { session.openInSource(first.id) }
                else { for asset in assets { commands.place(asset, mode: insert ? .insert : .overwrite, stillDuration: AppSettings.shared.stillDuration) } }
            }
            return true
        }
        switch target {
        case .source:
            guard let id = contents.assets.first?.assetID else { return false }
            session.openInSource(id)
            state.focusedPanel = .source
        case .program:
            if contents.appliesToClip {
                for id in contents.effects { if let descriptor = EffectCatalog.descriptor(for: id) { commands.applyEffect(descriptor) } }
                for id in contents.effectPresets { if let preset = EffectLibrary.shared.preset(id) { commands.applyPreset(preset) } }
                return true
            }
            for drag in contents.assets {
                guard let asset = session.project.asset(drag.assetID) else { continue }
                commands.place(asset, mode: insert ? .insert : .overwrite, video: drag.includesVideo, audio: drag.includesAudio,
                               stillDuration: AppSettings.shared.stillDuration)
            }
            for id in contents.sequences { commands.placeSequence(id, mode: insert ? .insert : .overwrite) }
            state.activeMonitor = .program
        }
        return true
    }
}

extension SessionCommands {
    /// A sequence as a nested clip on the active timeline at the playhead, on the lowest targeted tracks.
    public func placeSequence(_ id: UUID, mode: PlaceMode) {
        guard let timeline, id != timeline.id, let nested = session.project.timeline(id), nested.duration > .zero else { return }
        let start = timeline.frameRate.floor(playhead)
        let link = UUID()
        var placed: [PlacedClip] = []
        var video = Clip(name: nested.name, content: .nested(timelineID: id), start: start, duration: nested.duration,
                         sourceLimit: TimeRange(start: .zero, duration: nested.duration))
        video.linkID = link
        if let track = targetedTracks(.video).map(\.index).min() { placed.append(PlacedClip(video, on: .video(track))) }
        if let track = targetedTracks(.audio).map(\.index).min(), nested.audioTracks.contains(where: { !$0.clips.isEmpty }) {
            var audio = video
            audio.id = UUID()
            placed.append(PlacedClip(audio, on: .audio(track)))
        }
        guard !placed.isEmpty else { session.statusMessage = "There's no targeted track for this sequence."; return }
        session.editTimeline(mode == .insert ? "Insert" : "Overwrite") { $0.place(placed, mode: mode) }
        session.selectedClipIDs = Set(placed.map(\.clip.id))
        session.program.seek(to: start + nested.duration)
    }
}
