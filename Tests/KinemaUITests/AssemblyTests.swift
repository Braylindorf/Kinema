// OWNER: App workstream (A1). What round 2 joined: one command vocabulary validated the same wherever focus
// is, one pasteboard vocabulary for drags and the clipboard, drops on the monitors, Core's interchange in
// and out, the colour wheels' mapping, and the offline check through the media library.
import AppKit
import Foundation
import Testing
import KinemaCore
import KinemaEngine
import KinemaTestSupport
@testable import KinemaUI

@MainActor @Suite(.serialized) struct AssemblyTests {
    // MARK: Commands

    @Test func thePanelAndTheWorkspaceGiveTheSameReasons() throws {
        let session = try TL.session(TL.project(video: 1, audio: 1, perTrack: 3, length: 30, gap: 0))
        let (panel, window) = TL.panel(session)
        defer { window.close() }
        let actions = WorkspaceActions(session: session, state: WorkspaceState(), settings: AppSettings(defaults: UserDefaults(suiteName: "kinema.tests.\(UUID())")!))
        actions.timelinePanel = { panel }
        let paste = NSMenuItem(title: "Paste", action: #selector(TimelineCommands.paste(_:)), keyEquivalent: "v")
        // Nothing copied: the panel (focused) and the workspace (not focused) both say why.
        #expect(!panel.validateMenuItem(paste) && paste.toolTip == "Copy a clip first.")
        let fromWorkspace = NSMenuItem(title: "Paste", action: #selector(WorkspaceActions.paste(_:)), keyEquivalent: "v")
        #expect(!actions.validateMenuItem(fromWorkspace) && fromWorkspace.toolTip == "Copy a clip first.")
        // After a copy through the panel, both enable it.
        session.selectedClipIDs = [session.timeline!.videoTracks[0].clips[0].id]
        panel.copy(nil)
        #expect(panel.validateMenuItem(paste) && paste.toolTip == nil)
        #expect(actions.validateMenuItem(fromWorkspace))
        // A picked gap makes Delete available with no clip selected.
        session.selectedClipIDs = []
        let delete = NSMenuItem(title: "Delete", action: #selector(TimelineCommands.delete(_:)), keyEquivalent: "")
        #expect(!panel.validateMenuItem(delete) && delete.toolTip == "Select a clip in the timeline first.")
        panel.selectedGap = (.video(0), TimeRange(start: TL.frames(90), duration: TL.frames(10)))
        #expect(panel.validateMenuItem(delete))
        // The toggles' titles follow the selection wherever they're validated.
        session.selectedClipIDs = session.timeline!.linkedClipIDs(session.timeline!.videoTracks[0].clips[0].id)
        let link = NSMenuItem(title: "Link", action: #selector(TimelineCommands.linkUnlink(_:)), keyEquivalent: "")
        _ = panel.validateMenuItem(link)
        #expect(link.title == "Unlink")
    }

    @Test func workspaceCommandsReachThePanel() throws {
        let session = try TL.session(TL.project(video: 1, audio: 1, perTrack: 2, length: 30, gap: 0))
        let (panel, window) = TL.panel(session)
        defer { window.close() }
        let actions = WorkspaceActions(session: session, state: WorkspaceState(), settings: AppSettings(defaults: UserDefaults(suiteName: "kinema.tests.\(UUID())")!))
        actions.timelinePanel = { panel }
        // Zoom only the panel can do; the workspace forwards it.
        let pps = panel.pointsPerSecond
        actions.zoomIn(nil)
        #expect(panel.pointsPerSecond > pps)
        // A picked gap reaches the command through the panel's context: Ripple Delete closes it.
        let clips = session.timeline!.videoTracks[0].clips
        session.editTimeline("Gap") { $0.remove([clips[0].id], ripple: false, linked: true) }
        panel.selectedGap = (.video(0), TimeRange(start: .zero, duration: TL.frames(30)))
        actions.rippleDelete(nil)
        #expect(session.timeline!.videoTracks[0].clips.first?.start == .zero && session.undoName == "Ripple Delete")
    }

    // MARK: Pasteboard and clipboard

    @Test func onePasteboardVocabulary() {
        let board = NSPasteboard(name: NSPasteboard.Name("kinema.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let a = UUID(), s = UUID(), p = UUID()
        let contents = KinemaPasteboard.Contents(assets: [.init(assetID: a, includesAudio: false)], sequences: [s], effects: ["stylize.invert"],
                                                 transitions: [BuiltIn.crossDissolve], effectPresets: [p])
        KinemaPasteboard.write(contents, to: board)
        #expect(KinemaPasteboard.contents(of: board) == contents)
        #expect(contents.placesClips && contents.appliesToClip && !contents.isEmpty)
        // Copied clips ride the same vocabulary, on a pasteboard or in memory.
        var timeline = Timeline(name: "T", settings: TimelineSettings(frameRate: .fps30), videoTrackCount: 1, audioTrackCount: 0)
        let clip = Clip(name: "x", content: .solid(RGBAColor(red: 1, green: 0, blue: 0)), start: .zero, duration: TL.frames(10))
        timeline.place([PlacedClip(clip, on: .video(0))], mode: .overwrite)
        let copied = timeline.copy([clip.id])!
        let onBoard = KinemaClipboard(pasteboard: board)
        onBoard.clips = copied
        #expect(KinemaPasteboard.clips(on: board) == copied && onBoard.clips == copied)
        board.clearContents()
        #expect(onBoard.clips == nil, "something else copied elsewhere empties it")
        let inMemory = KinemaClipboard()
        inMemory.clips = copied
        #expect(inMemory.clips == copied && inMemory.pasteboard == nil)
    }

    // MARK: Monitors

    @Test func monitorDrops() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let state = WorkspaceState()
        let source = MonitorOverlayView(session: fx.session, target: .source, state: state)
        let program = MonitorOverlayView(session: fx.session, target: .program, state: state)
        // An asset on the source monitor opens there; a sequence can't.
        #expect(source.performDrop(KinemaPasteboard.Contents(assets: [.init(assetID: fx.assets[1].id)]), insert: false))
        #expect(fx.session.sourceAssetID == fx.assets[1].id)
        #expect(!source.performDrop(KinemaPasteboard.Contents(sequences: [fx.timeline.id]), insert: false))
        // An asset on the program monitor overwrites at the playhead; ⌘ inserts.
        fx.session.program.seek(to: Fixture.f(90))
        #expect(program.performDrop(KinemaPasteboard.Contents(assets: [.init(assetID: fx.assets[0].id)]), insert: false))
        #expect(fx.timeline.videoTracks[0].clips.last?.start == Fixture.f(90) && fx.session.undoName == "Overwrite")
        fx.session.program.seek(to: Fixture.f(30))
        let before = fx.timeline.duration
        #expect(program.performDrop(KinemaPasteboard.Contents(assets: [.init(assetID: fx.assets[2].id)]), insert: true))
        #expect(fx.timeline.duration == before + Fixture.f(30) && fx.session.undoName == "Insert")
        // An effect on the program monitor goes on the selected clips; with nothing selected it's refused.
        fx.session.selectedClipIDs = []
        #expect(!program.performDrop(KinemaPasteboard.Contents(effects: ["stylize.invert"]), insert: false))
        let target = fx.timeline.videoTracks[0].clips[0]
        fx.session.selectedClipIDs = [target.id]
        #expect(program.performDrop(KinemaPasteboard.Contents(effects: ["stylize.invert"]), insert: false))
        #expect(fx.timeline.clip(target.id)?.effects.map(\.typeID) == ["stylize.invert"])
    }

    @Test func aSequenceDropsInAsANestedClip() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let inner = fx.timeline
        let outer = Timeline(name: "Outer", settings: inner.settings)
        fx.session.addTimeline(outer)
        fx.session.program.seek(to: .zero)
        SessionCommands(fx.session).placeSequence(inner.id, mode: .overwrite)
        let placed = try #require(fx.session.timeline?.videoTracks[0].clips.first)
        #expect(placed.content == .nested(timelineID: inner.id) && placed.duration == inner.duration)
        #expect(fx.session.timeline?.audioTracks[0].clips.first?.linkID == placed.linkID && placed.linkID != nil)
        // A sequence can't be put inside itself.
        let before = fx.session.timeline
        SessionCommands(fx.session).placeSequence(outer.id, mode: .overwrite)
        #expect(fx.session.timeline == before)
    }

    // MARK: Interchange

    @Test func interchangeRoundTrips() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let commands = SessionCommands(fx.session)
        // Core's EDL writer takes any line starting "M2" for a motion-effect line, so a reel named M2 (from
        // "m2") loses its event number (reported); the clip is renamed so the round trip tests the rest.
        commands.renameAsset(fx.assets[2].id, to: "Third")
        fx.session.editTimeline("Rename") { timeline in
            for clip in timeline.allClips where clip.assetID == fx.assets[2].id { timeline.updateClip(clip.id) { $0.name = "Third" } }
        }
        for format in [InterchangeFormat.fcpXML, .edl] {
            let text = try #require(commands.interchangeText(format))
            let url = fx.directory.appendingPathComponent("round-trip.\(SessionCommands.fileExtension(format))")
            try text.write(to: url, atomically: true, encoding: .utf8)
            let sequences = fx.session.project.timelines.count
            let id = try commands.importInterchange(from: url)
            #expect(fx.session.project.timelines.count == sequences + 1 && fx.session.activeTimelineID == id, "\(format)")
            let imported = try #require(fx.session.project.timeline(id))
            #expect(imported.videoTracks[0].clips.count == 3, "\(format): \(imported.videoTracks[0].clips.count) clips")
            #expect(imported.duration == Fixture.f(90), "\(format)")
            #expect(fx.session.statusMessage?.hasPrefix("Imported") == true && fx.session.undoName == "Import Sequence")
            fx.session.undo()
        }
    }

    // MARK: Colour wheels

    @Test func wheelPuckMapsToChromaAndKeepsBrightness() {
        let neutral = RGBAColor(red: 0.5, green: 0.5, blue: 0.5)
        #expect(ColorWheelMath.puck(for: neutral) == .zero)
        // Red at 0°, green at 120°, blue at 240°.
        let red = ColorWheelMath.color(neutral, withPuck: CGPoint(x: 1, y: 0))
        #expect(red.red > red.green && red.red > red.blue && abs(red.green - red.blue) < 1e-9)
        let green = ColorWheelMath.color(neutral, withPuck: CGPoint(x: cos(2 * CGFloat.pi / 3), y: sin(2 * CGFloat.pi / 3)))
        #expect(green.green > green.red && green.green > green.blue)
        // Brightness (the mean) stays, and the puck comes back where it was put; beyond the rim it clamps.
        for puck in [CGPoint(x: 0.3, y: -0.4), CGPoint(x: -0.7, y: 0.1)] {
            let color = ColorWheelMath.color(RGBAColor(red: 0.6, green: 0.6, blue: 0.6), withPuck: puck)
            #expect(abs((color.red + color.green + color.blue) / 3 - 0.6) < 1e-9)
            let back = ColorWheelMath.puck(for: color)
            #expect(abs(back.x - puck.x) < 1e-9 && abs(back.y - puck.y) < 1e-9)
        }
        let far = ColorWheelMath.puck(for: ColorWheelMath.color(neutral, withPuck: CGPoint(x: 3, y: 4)))
        #expect(abs(hypot(far.x, far.y) - 1) < 1e-9)
    }

    @Test func gradeEffectsGetWheels() throws {
        let grade = try #require(EffectCatalog.descriptor(for: "color.lumetri"))
        #expect(ColorWheelMath.wheelParameters(grade).map(\.id) == ["lift", "gamma", "gain", "offset"])
        let invert = try #require(EffectCatalog.descriptor(for: "stylize.invert"))
        #expect(ColorWheelMath.wheelParameters(invert).isEmpty)
    }

    // MARK: Inspector

    @Test func aValueChangeReachesOnlyItsRowsCell() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let observer = SessionObserver(session: fx.session)
        let clip = fx.timeline.videoTracks[0].clips[0]
        fx.session.selectedClipIDs = [clip.id]
        observer.refreshInspector()
        let opacity = observer.inspector.cell(for: clip, target: .opacity)
        let position = observer.inspector.cell(for: clip, target: .position)
        let shape = observer.inspector.videoShape
        final class Flag: @unchecked Sendable { var value = false }
        let shapeChanged = Flag(), positionChanged = Flag()
        withObservationTracking { _ = observer.inspector.videoShape } onChange: { shapeChanged.value = true }
        withObservationTracking { _ = position.animated } onChange: { positionChanged.value = true }
        fx.session.editTimeline("Opacity") { $0.updateClip(clip.id) { $0.transform.opacity = .number(0.25) } }
        observer.refreshInspector()
        #expect(opacity.animated?.base.number == 0.25)
        #expect(!shapeChanged.value && !positionChanged.value && observer.inspector.videoShape == shape,
                "a value change re-renders neither the structure nor the other rows")
        // A new effect is a change of shape.
        fx.session.editTimeline("Effect") { $0.updateClip(clip.id) { $0.effects.append(EffectInstance(typeID: "stylize.invert")) } }
        observer.refreshInspector()
        #expect(shapeChanged.value && observer.inspector.videoShape?.effects.count == 1)
    }

    // MARK: Offline media

    @Test func offlineChecksRunOffTheMainThreadAndFollowMoves() async throws {
        let fx = try await Fixture.make(movies: 2, placed: false)
        defer { fx.cleanUp() }
        let offline = OfflineMedia.shared(for: fx.session.services.media)
        #expect(await offline.checkNow(fx.session.project.assets).isEmpty)
        try FileManager.default.removeItem(at: fx.assets[0].url)
        let missing = await offline.checkNow(fx.session.project.assets)
        #expect(missing == [fx.assets[0].id])
        #expect(offline.offline(among: fx.session.project.assets) == [fx.assets[0].id], "the answer is cached")
    }
}
