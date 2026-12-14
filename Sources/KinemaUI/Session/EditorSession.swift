// OWNER: lead (contract). The app's document: the project, its undo history, what is selected, and the
// two playback engines. Every panel reads and edits through this. Existing public members keep their
// meaning; workstreams add to it with extensions in their own folders.
import AppKit
import KinemaCore
import KinemaEngine
import KinemaMedia
import KinemaRender
import Observation

/// The timeline tools (the toolbar beside the timeline).
public enum EditTool: String, CaseIterable, Sendable {
    case selection, trackSelectForward, rippleEdit, rollingEdit, rateStretch, razor, slip, slide, pen, hand, zoom, text
}

/// A background job the status area shows (import, conform, export).
public struct SessionJob: Identifiable, Sendable {
    public let id: UUID
    public var title: String
    /// 0…1.
    public var progress: Double

    public init(id: UUID = UUID(), title: String, progress: Double = 0) {
        self.id = id
        self.title = title
        self.progress = progress
    }
}

/// One open project. Headless-testable: nothing here needs a window.
///
/// SwiftUI views observe it, so every stored property here changes rarely (per edit, per selection
/// change). Anything that moves every frame (the playhead, meters) is read from the engines by AppKit
/// views instead: see AGENTS.md "SwiftUI observation rule".
@Observable
public final class EditorSession {
    // MARK: Model

    /// The project as it is shown: the last committed state, or the preview of a drag in progress.
    public private(set) var project: Project
    public private(set) var activeTimelineID: UUID?
    public var fileURL: URL?
    /// True when there are changes that haven't been saved.
    public private(set) var hasUnsavedChanges = false
    public private(set) var canUndo = false
    public private(set) var canRedo = false
    public private(set) var undoName: String?
    public private(set) var redoName: String?

    /// The timeline open in the timeline panel and the program monitor.
    public var timeline: Timeline? { activeTimelineID.flatMap { project.timeline($0) } }

    // MARK: Selection and tools

    public var selectedClipIDs: Set<UUID> = []
    public var selectedTransitionID: UUID?
    /// Selection in the project panel.
    public var selectedAssetIDs: Set<UUID> = []
    /// The asset open in the source monitor.
    public private(set) var sourceAssetID: UUID?
    public var tool: EditTool = .selection
    public var isSnappingEnabled = true
    /// Selecting a clip also selects the clips linked to it.
    public var isLinkedSelectionEnabled = true

    // MARK: Status

    /// The one place messages go (the status bar): the last thing that happened or went wrong.
    public var statusMessage: String?
    public private(set) var jobs: [SessionJob] = []

    // MARK: Engines

    @ObservationIgnored public let services: EngineServices
    /// Plays the active timeline (the program monitor).
    @ObservationIgnored public let program: PlaybackEngine
    /// Plays the asset open in the source monitor.
    @ObservationIgnored public let source: PlaybackEngine

    @ObservationIgnored private var history: History<Project>
    @ObservationIgnored private var interactiveBase: Project?

    public init(project: Project = Project(), services: EngineServices, usesAudioDevice: Bool = true) {
        self.project = project
        self.services = services
        history = History(project)
        program = PlaybackEngine(services: services, usesAudioDevice: usesAudioDevice)
        source = PlaybackEngine(services: services, usesAudioDevice: usesAudioDevice)
        activeTimelineID = project.timelines.first?.id
        syncEngine()
    }

    // MARK: Editing

    /// Changes the project as one undoable step named `name` ("Ripple Delete"). Nothing is recorded
    /// when `body` leaves the project unchanged.
    public func edit(_ name: String, _ body: (inout Project) -> Void) {
        var changed = history.current
        body(&changed)
        guard changed != history.current else { return }
        history.commit(name, changed)
        interactiveBase = nil
        didChange(unsaved: true)
    }

    /// Changes the active timeline as one undoable step.
    public func editTimeline(_ name: String, _ body: (inout Timeline) -> Void) {
        guard let id = activeTimelineID else { return }
        edit(name) { $0.updateTimeline(id, body) }
    }

    /// Starts a drag. Returns the active timeline as it is now: apply the drag's total change to a copy
    /// of *this* value on every mouse move and pass the result to `previewInteractiveEdit`.
    @discardableResult
    public func beginInteractiveEdit() -> Timeline? {
        interactiveBase = history.current
        return timeline
    }

    /// Shows `timeline` in place of the active one without recording an undo step.
    public func previewInteractiveEdit(_ timeline: Timeline) {
        guard let base = interactiveBase, let id = activeTimelineID else { return }
        var preview = base
        preview.updateTimeline(id) { $0 = timeline }
        project = preview
        syncEngine()
    }

    /// Ends a drag, recording what is shown as one undoable step.
    public func commitInteractiveEdit(_ name: String) {
        guard interactiveBase != nil else { return }
        interactiveBase = nil
        guard project != history.current else { return }
        history.commit(name, project)
        didChange(unsaved: true)
    }

    /// Ends a drag, putting everything back as it was (Escape).
    public func cancelInteractiveEdit() {
        guard interactiveBase != nil else { return }
        interactiveBase = nil
        didChange(unsaved: hasUnsavedChanges)
    }

    public func undo() {
        guard history.undo() else { return }
        didChange(unsaved: true)
    }

    public func redo() {
        guard history.redo() else { return }
        didChange(unsaved: true)
    }

    // MARK: Timelines

    /// Adds a timeline to the project and opens it.
    @discardableResult
    public func addTimeline(_ timeline: Timeline) -> UUID {
        edit("New Sequence") { $0.timelines.append(timeline) }
        activateTimeline(timeline.id)
        return timeline.id
    }

    public func activateTimeline(_ id: UUID) {
        guard project.timeline(id) != nil, id != activeTimelineID else { return }
        program.pause()
        activeTimelineID = id
        selectedClipIDs = []
        selectedTransitionID = nil
        syncEngine()
        program.seek(to: .zero)
    }

    // MARK: Media

    /// Imports files into the project (as one undoable step) and returns the new assets. Files that
    /// can't be read are reported in `statusMessage` and skipped.
    @discardableResult
    public func importMedia(_ urls: [URL]) async -> [MediaAsset] {
        let job = SessionJob(title: urls.count == 1 ? "Importing \(urls[0].lastPathComponent)" : "Importing \(urls.count) files")
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        var assets: [MediaAsset] = []
        var failures: [String] = []
        for (index, url) in urls.enumerated() {
            do { assets.append(try await services.media.importAsset(at: url)) }
            catch { failures.append("\(error)") }
            if let position = jobs.firstIndex(where: { $0.id == job.id }) { jobs[position].progress = Double(index + 1) / Double(urls.count) }
        }
        if !assets.isEmpty {
            let imported = assets
            edit(imported.count == 1 ? "Import" : "Import \(imported.count) Files") { $0.assets.append(contentsOf: imported) }
        }
        statusMessage = failures.first ?? (assets.isEmpty ? nil : "Imported \(assets.count) \(assets.count == 1 ? "file" : "files")")
        return assets
    }

    /// Opens an asset in the source monitor (nil closes it).
    public func openInSource(_ assetID: UUID?) {
        source.pause()
        sourceAssetID = assetID
        if let asset = assetID.flatMap({ project.asset($0) }) {
            var preview = Project()
            preview.assets = [asset]
            source.setTimeline(Timeline(previewing: asset), project: preview)
            source.seek(to: asset.markIn ?? .zero)
        } else {
            source.setTimeline(nil, project: Project())
        }
    }

    /// Puts assets on the active timeline one after another starting at `time` (default: the playhead),
    /// on the first targeted, unlocked video and audio tracks. With no timeline open, makes one that
    /// matches the first asset. Selects the new clips.
    public func addToTimeline(_ assetIDs: [UUID], at time: MediaTime? = nil, mode: PlaceMode = .overwrite) {
        let assets = assetIDs.compactMap { project.asset($0) }
        guard let first = assets.first else { return }
        if timeline == nil { addTimeline(Timeline(matching: first, name: first.name)) }
        guard let current = timeline else { return }
        var cursor = time ?? program.currentTime
        var placed: [PlacedClip] = []
        let videoTrack = current.videoTracks.firstIndex { $0.isTargeted && !$0.isLocked }
        let audioTrack = current.audioTracks.firstIndex { $0.isTargeted && !$0.isLocked }
        for asset in assets {
            let clips = current.makeClips(for: asset, at: cursor, videoTrack: videoTrack, audioTrack: audioTrack)
            placed += clips
            cursor = clips.map(\.clip.end).max() ?? cursor
        }
        guard !placed.isEmpty else { return }
        editTimeline(mode == .insert ? "Insert" : "Overwrite") { $0.place(placed, mode: mode) }
        selectedClipIDs = Set(placed.map(\.clip.id))
    }

    // MARK: Files

    public func save(to url: URL) throws {
        try ProjectFile.write(history.current, to: url)
        fileURL = url
        hasUnsavedChanges = false
    }

    /// Replaces everything with the project at `url`.
    public func open(_ url: URL) throws {
        let loaded = try ProjectFile.read(from: url)
        program.pause()
        history = History(loaded)
        fileURL = url
        activeTimelineID = loaded.timelines.first?.id
        selectedClipIDs = []
        selectedTransitionID = nil
        selectedAssetIDs = []
        didChange(unsaved: false)
        openInSource(nil)
    }

    // MARK: Export

    /// Exports the active timeline. Progress shows in `jobs`.
    public func export(to url: URL, settings: ExportSettings) async throws {
        guard let timeline else { throw KinemaError("There is no sequence to export.") }
        let job = SessionJob(title: "Exporting \(url.lastPathComponent)")
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        let jobID = job.id
        let context = WorkContext(progress: { [weak self] value in
            Task { @MainActor in
                guard let self, let index = self.jobs.firstIndex(where: { $0.id == jobID }) else { return }
                self.jobs[index].progress = value
            }
        })
        try await Exporter.export(timeline: timeline, project: history.current, settings: settings, to: url,
                                  services: services, context: context)
        statusMessage = "Exported \(url.lastPathComponent)"
    }

    // MARK: Internals

    private func didChange(unsaved: Bool) {
        project = history.current
        canUndo = history.canUndo
        canRedo = history.canRedo
        undoName = history.undoName
        redoName = history.redoName
        hasUnsavedChanges = unsaved
        if let id = activeTimelineID, project.timeline(id) == nil { activeTimelineID = project.timelines.first?.id }
        if let timeline {
            let existing = Set(timeline.allClips.map(\.id))
            if !selectedClipIDs.isSubset(of: existing) { selectedClipIDs.formIntersection(existing) }
        } else if !selectedClipIDs.isEmpty {
            selectedClipIDs = []
        }
        syncEngine()
    }

    private func syncEngine() {
        program.setTimeline(timeline, project: project)
    }
}
