// OWNER: lead (contract). These pin the meaning of the session contract; keep them passing.
import Foundation
import Testing
import KinemaCore
import KinemaEngine
import KinemaTestSupport
@testable import KinemaUI

@MainActor @Suite(.serialized) struct SessionContract {
    @Test func importAddCutUndoSaveOpen() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = EditorSession(services: try EngineServices(), usesAudioDevice: false)
        let assets = await session.importMedia([try TestMedia.makeMovie(in: directory, frameCount: 30),
                                                directory.appendingPathComponent("missing.mov")])
        #expect(assets.count == 1 && session.project.assets.count == 1)
        #expect(session.statusMessage != nil)

        // With no sequence open, adding media makes one that matches it.
        session.addToTimeline([assets[0].id])
        let timeline = try #require(session.timeline)
        #expect(timeline.settings.size == PixelSize(width: 320, height: 180))
        #expect(timeline.videoTracks[0].clips.count == 1 && timeline.audioTracks[0].clips.count == 1)
        #expect(session.selectedClipIDs.count == 2)

        session.editTimeline("Add Edit") { $0.split(at: MediaTime(seconds: 0.5)) }
        #expect(session.timeline?.videoTracks[0].clips.count == 2)
        #expect(session.undoName == "Add Edit" && session.hasUnsavedChanges)

        // A drag previews without recording; cancelling restores, committing records one step.
        let base = try #require(session.beginInteractiveEdit())
        var dragged = base
        dragged.remove(Set(base.allClips.map(\.id)), ripple: false)
        session.previewInteractiveEdit(dragged)
        #expect(session.timeline?.allClips.isEmpty == true)
        session.cancelInteractiveEdit()
        #expect(session.timeline?.allClips.count == 4 && session.undoName == "Add Edit")

        session.undo()
        #expect(session.timeline?.videoTracks[0].clips.count == 1 && session.canRedo)
        session.redo()

        let url = directory.appendingPathComponent("Project.kinema")
        try session.save(to: url)
        #expect(!session.hasUnsavedChanges)
        let reopened = EditorSession(services: session.services, usesAudioDevice: false)
        try reopened.open(url)
        #expect(reopened.project == session.project && reopened.timeline?.id == timeline.id)
    }
}
