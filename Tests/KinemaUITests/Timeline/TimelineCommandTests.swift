// OWNER: Timeline workstream. Keyboard commands, drops, the panel's extra editing operations, and pixel
// checks through the offscreen path.
import AppKit
import Foundation
import Testing
import KinemaCore
import KinemaRender
import KinemaTestSupport
@testable import KinemaUI

@MainActor @Suite(.serialized) struct TimelineCommandTests {
    static func make(tracks: Int = 2, gap: Int = 10) throws -> (EditorSession, TimelinePanelView, NSWindow) {
        let session = try TL.session(TL.project(video: tracks, audio: tracks, perTrack: 3, length: 30, gap: gap))
        let (panel, window) = TL.panel(session)
        TL.setView(panel, pps: 300)
        return (session, panel, window)
    }

    static func v1(_ session: EditorSession) -> [Clip] { session.timeline!.videoTracks[0].clips }

    static func pair(_ session: EditorSession, _ index: Int) -> Set<UUID> {
        [session.timeline!.videoTracks[0].clips[index].id, session.timeline!.audioTracks[0].clips[index].id]
    }

    @Test func deleteAndRippleDelete() throws {
        let (session, panel, window) = try Self.make(tracks: 1)
        defer { window.close() }
        session.selectedClipIDs = Self.pair(session, 0)
        TL.key(panel, "\u{7F}", .shift, keyCode: 51)
        #expect(Self.v1(session).map(\.start) == [TL.frames(10), TL.frames(50)])
        #expect(session.timeline!.audioTracks[0].clips.first?.start == TL.frames(10))
        #expect(session.undoName == "Ripple Delete")
        session.selectedClipIDs = Self.pair(session, 0)
        TL.key(panel, "\u{7F}", keyCode: 51)
        #expect(Self.v1(session).map(\.start) == [TL.frames(50)] && session.undoName == "Delete")
        // A selected gap ripple-deletes.
        TL.click(panel, CGPoint(x: TL.x(TL.frames(20), panel), y: TL.centre(of: Self.v1(session)[0].id, panel).y))
        TL.key(panel, "\u{7F}", keyCode: 51)
        #expect(Self.v1(session).map(\.start) == [.zero])
    }

    @Test func addEditOnTargetedTracksOrEverywhere() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.program.seek(to: TL.frames(15))
        session.editTimeline("Untarget") { $0.videoTracks[1].isTargeted = false; $0.audioTracks[1].isTargeted = false }
        TL.key(panel, "k", .command)
        #expect(Self.v1(session).count == 4 && session.timeline!.videoTracks[1].clips.count == 3 && session.undoName == "Add Edit")
        session.program.seek(to: TL.frames(50))
        TL.key(panel, "k", [.command, .shift])
        #expect(session.timeline!.videoTracks[1].clips.count == 4 && session.undoName == "Add Edit to All Tracks")
    }

    @Test func rippleTrimPreviousAndNextEditToPlayhead() throws {
        let (session, panel, window) = try Self.make(tracks: 1)
        defer { window.close() }
        session.program.seek(to: TL.frames(50))
        TL.key(panel, "q")
        var v1 = Self.v1(session)
        #expect(v1[1].start == TL.frames(40) && v1[1].duration == TL.frames(20) && v1[2].start == TL.frames(70))
        #expect(session.program.currentTime == TL.frames(40))
        session.undo()
        session.program.seek(to: TL.frames(50))
        TL.key(panel, "w")
        v1 = Self.v1(session)
        #expect(v1[1].end == TL.frames(50) && v1[2].start == TL.frames(60) && session.undoName == "Ripple Trim Next Edit")
    }

    @Test func nudgeAndMoveBetweenTracks() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.selectedClipIDs = Self.pair(session, 0)
        let right = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        let left = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        TL.key(panel, right, [.option, .numericPad, .function])
        #expect(Self.v1(session)[0].start == TL.frames(1))
        TL.key(panel, right, [.option, .shift, .numericPad, .function])
        #expect(Self.v1(session)[0].start == TL.frames(6))
        TL.key(panel, left, [.option, .numericPad, .function])
        #expect(Self.v1(session)[0].start == TL.frames(5) && session.undoName == "Nudge Left")
        // ⌥↑ moves the video clip up a track and its audio down one (both away from the divider).
        let id = Self.v1(session)[0].id
        TL.key(panel, String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)), [.option, .numericPad, .function])
        #expect(session.timeline?.locate(id)?.address == .video(1))
        // Without a selection, ←/→ step the playhead.
        session.selectedClipIDs = []
        session.program.seek(to: TL.frames(10))
        TL.key(panel, right, [.numericPad, .function])
        #expect(session.program.currentTime == TL.frames(11))
    }

    @Test func editNavigationAndMarks() throws {
        let (session, panel, window) = try Self.make(tracks: 1)
        defer { window.close() }
        session.program.seek(to: TL.frames(50))
        TL.key(panel, String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)), [.numericPad, .function])
        #expect(session.program.currentTime == TL.frames(70))
        TL.key(panel, String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)), [.numericPad, .function])
        TL.key(panel, String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)), [.numericPad, .function])
        #expect(session.program.currentTime == TL.frames(30))
        session.program.seek(to: TL.frames(10))
        TL.key(panel, "i")
        session.program.seek(to: TL.frames(20))
        TL.key(panel, "o")
        #expect(session.timeline?.inPoint == TL.frames(10) && session.timeline?.outPoint == TL.frames(21))
        session.program.seek(to: .zero)
        TL.key(panel, "I", .shift)
        #expect(session.program.currentTime == TL.frames(10))
        TL.key(panel, "O", .shift)
        #expect(session.program.currentTime == TL.frames(20), "the last marked frame")
        session.program.seek(to: TL.frames(50))
        TL.key(panel, "x")
        #expect(session.timeline?.inPoint == TL.frames(40) && session.timeline?.outPoint == TL.frames(70))
        TL.key(panel, "m")
        #expect(session.timeline?.markers.map(\.time) == [TL.frames(50)])
        TL.key(panel, "m")
        #expect(session.timeline?.markers.count == 1)
    }

    @Test func liftLeavesAGapAndExtractClosesIt() throws {
        let (session, panel, window) = try Self.make(tracks: 1)
        defer { window.close() }
        session.editTimeline("Marks") { $0.inPoint = TL.frames(40); $0.outPoint = TL.frames(70) }
        TL.key(panel, ";")
        #expect(Self.v1(session).map(\.start) == [.zero, TL.frames(80)] && session.timeline?.inPoint == nil)
        session.undo()
        TL.key(panel, "'")
        #expect(Self.v1(session).map(\.start) == [.zero, TL.frames(50)] && session.undoName == "Extract")
    }

    @Test func defaultTransitionsGoOnTheSelectedClipsEdges() throws {
        let (session, panel, window) = try Self.make(tracks: 1, gap: 0)
        defer { window.close() }
        session.selectedClipIDs = Self.pair(session, 1)
        TL.key(panel, "d", .command)
        #expect(session.timeline?.videoTracks[0].transitions.map(\.cut) == [TL.frames(30), TL.frames(60)])
        #expect(session.timeline?.audioTracks[0].transitions.isEmpty == true)
        TL.key(panel, "d", [.command, .shift])
        #expect(session.timeline?.audioTracks[0].transitions.map(\.typeID) == [BuiltIn.constantPowerCrossfade, BuiltIn.constantPowerCrossfade])
        // Without a selection: the edit nearest the playhead on the targeted tracks.
        session.selectedClipIDs = []
        session.editTimeline("Clear") { $0.videoTracks[0].transitions = [] }
        session.program.seek(to: TL.frames(58))
        TL.key(panel, "d", .command)
        #expect(session.timeline?.videoTracks[0].transitions.map(\.cut) == [TL.frames(60)])
    }

    @Test func copyAndPasteKeepTheArrangementAtThePlayhead() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        session.selectedClipIDs = Self.pair(session, 0)
        TL.key(panel, "c", .command)
        session.program.seek(to: TL.frames(110))
        TL.key(panel, "v", .command)
        let v1 = Self.v1(session)
        #expect(v1.count == 4 && v1[3].start == TL.frames(110) && session.timeline!.audioTracks[0].clips.count == 4)
        // The copies are linked to each other, not to the originals.
        let copies = session.selectedClipIDs.compactMap { session.timeline?.clip($0) }
        #expect(copies.count == 2 && Set(copies.map(\.linkID)).count == 1 && copies[0].linkID != v1[0].linkID)
        TL.key(panel, "x", .command)
        #expect(Self.v1(session).count == 3 && session.undoName == "Cut")
        session.program.seek(to: TL.frames(40))
        TL.key(panel, "v", [.command, .shift])
        #expect(Self.v1(session).map(\.start) == [0, 40, 70, 110].map { TL.frames($0) } && session.undoName == "Paste Insert")
        // The test's clipboard is private: the user's clipboard was never touched.
        #expect(panel.clipboard.pasteboard == nil)
    }

    @Test func selectionLinkEnableAndToolKeys() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        TL.key(panel, "a", .command)
        #expect(session.selectedClipIDs.count == 12)
        TL.key(panel, "a", [.command, .shift])
        #expect(session.selectedClipIDs.isEmpty)
        session.selectedClipIDs = Self.pair(session, 0)
        TL.key(panel, "l", .command)
        #expect(session.timeline!.videoTracks[0].clips[0].linkID == nil && session.undoName == "Unlink")
        TL.key(panel, "l", .command)
        #expect(session.timeline!.videoTracks[0].clips[0].linkID != nil && session.undoName == "Link")
        TL.key(panel, "E", .shift)
        #expect(session.timeline!.videoTracks[0].clips[0].isEnabled == false && session.undoName == "Disable")
        session.program.seek(to: TL.frames(45))
        TL.key(panel, "d")
        #expect(session.selectedClipIDs.count == 4)
        TL.escape(panel)
        #expect(session.selectedClipIDs.isEmpty)
        for (key, tool) in [("c", EditTool.razor), ("y", .slip), ("u", .slide), ("b", .rippleEdit), ("n", .rollingEdit), ("r", .rateStretch),
                            ("p", .pen), ("h", .hand), ("z", .zoom), ("t", .text), ("a", .trackSelectForward), ("v", .selection)] {
            TL.key(panel, key)
            #expect(session.tool == tool)
            #expect(panel.toolsPalette.buttons[tool]?.isOn == true)
        }
        let snapping = session.isSnappingEnabled
        TL.key(panel, "s")
        #expect(session.isSnappingEnabled == !snapping && panel.headerCorner.snapButton.isOn == !snapping)
        let pps = panel.pointsPerSecond
        TL.key(panel, "=")
        #expect(panel.pointsPerSecond == pps * 1.5)
        TL.key(panel, "-")
        #expect(abs(panel.pointsPerSecond - pps) < 1e-9)
        TL.key(panel, "\\")
        #expect(panel.startTime == .zero && panel.pointsPerSecond < pps)
    }

    @Test func toolsPaletteButtonsChooseToolsAndSayTheirShortcut() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let razor = try #require(panel.toolsPalette.buttons[.razor])
        #expect(razor.toolTip == "Razor Tool (C)")
        razor.performClick(nil)
        #expect(session.tool == .razor && razor.isOn && panel.toolsPalette.buttons[.selection]?.isOn == false)
    }

    // MARK: Drops

    static func pasteboard(_ contents: KinemaPasteboard.Contents) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("kinema.tests.drop.\(UUID().uuidString)"))
        KinemaPasteboard.write(contents, to: board)
        return board
    }

    static func assets(_ ids: UUID...) -> KinemaPasteboard.Contents {
        KinemaPasteboard.Contents(assets: ids.map { KinemaPasteboard.AssetDrag(assetID: $0) })
    }

    @Test func assetDropsPreviewAndPlaceWhereThePointerIs() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let asset = session.project.assets[0]
        let board = Self.pasteboard(Self.assets(asset.id))
        let y = panel.layoutModel.rowRect(for: .video(1)).midY
        let point = CGPoint(x: TL.x(TL.frames(120), panel) + 1, y: y)
        #expect(panel.dropUpdated(board, at: point, modifiers: []) == .copy)
        #expect(panel.overlay.dropPreview.map(\.address) == [.video(1), .audio(1)])
        #expect(panel.overlay.dropPreview.first?.range.start == TL.frames(120))
        #expect(panel.performDrop(board, at: point, modifiers: []))
        #expect(panel.overlay.dropPreview.isEmpty)
        let placed = session.timeline!.videoTracks[1].clips.last!
        #expect(placed.start == TL.frames(120) && placed.assetID == asset.id && session.undoName == "Overwrite")
        #expect(session.selectedClipIDs.contains(placed.id))
    }

    @Test func dropAboveTheTopTrackMakesANewTrackAndCommandInserts() throws {
        let (session, panel, window) = try Self.make()
        defer { window.close() }
        let asset = session.project.assets[1]
        let board = Self.pasteboard(Self.assets(asset.id))
        let top = panel.layoutModel.rowRect(for: .video(1)).minY
        #expect(panel.performDrop(board, at: CGPoint(x: TL.x(TL.frames(5), panel), y: top - 6), modifiers: []))
        #expect(session.timeline!.videoTracks.count == 3 && session.timeline!.videoTracks[2].clips.first?.start == TL.frames(5))
        session.undo()
        #expect(session.timeline!.videoTracks.count == 2)
        let y = panel.layoutModel.rowRect(for: .video(0)).midY
        #expect(panel.performDrop(board, at: CGPoint(x: TL.x(TL.frames(40), panel) + 1, y: y), modifiers: .command))
        #expect(session.undoName == "Insert" && Self.v1(session)[1].assetID == asset.id && Self.v1(session)[2].start == TL.frames(40 + 1800))
    }

    @Test func effectAndTransitionDropsTargetAClipAndACut() throws {
        let (session, panel, window) = try Self.make(tracks: 1, gap: 0)
        defer { window.close() }
        let clip = Self.v1(session)[1]
        let effects = Self.pasteboard(KinemaPasteboard.Contents(effects: ["stylize.invert"]))
        let over = TL.centre(of: clip.id, panel)
        #expect(panel.dropUpdated(effects, at: over, modifiers: []) == .copy && panel.overlay.highlightClip == clip.id)
        #expect(panel.performDrop(effects, at: over, modifiers: []))
        #expect(Self.v1(session)[1].effects.map(\.typeID) == ["stylize.invert"] && session.undoName == "Apply Effect")
        // A video effect over an audio clip is refused.
        let audioPoint = TL.centre(of: session.timeline!.audioTracks[0].clips[1].id, panel)
        #expect(panel.dropUpdated(effects, at: audioPoint, modifiers: []) == [])
        let transition = Self.pasteboard(KinemaPasteboard.Contents(transitions: [BuiltIn.crossDissolve]))
        let nearCut = CGPoint(x: TL.x(TL.frames(30), panel) + 2, y: over.y)
        #expect(panel.dropUpdated(transition, at: nearCut, modifiers: []) == .copy && panel.overlay.highlightCut?.time == TL.frames(30))
        #expect(panel.performDrop(transition, at: nearCut, modifiers: []))
        #expect(session.timeline?.videoTracks[0].transitions.first?.cut == TL.frames(30) && session.selectedTransitionID != nil)
        // An audio transition goes on an audio cut, never a video one.
        let crossfade = Self.pasteboard(KinemaPasteboard.Contents(transitions: [BuiltIn.constantPowerCrossfade]))
        #expect(panel.dropUpdated(crossfade, at: CGPoint(x: TL.x(TL.frames(60), panel) + 2, y: over.y), modifiers: []) == [])
        let audioCut = CGPoint(x: TL.x(TL.frames(60), panel) + 2, y: audioPoint.y)
        #expect(panel.performDrop(crossfade, at: audioCut, modifiers: []))
        #expect(session.timeline?.audioTracks[0].transitions.map(\.typeID) == [BuiltIn.constantPowerCrossfade])
    }

    @Test func presetSequenceAndVideoOnlyDrops() throws {
        let (session, panel, window) = try Self.make(tracks: 1, gap: 0)
        defer { window.close() }
        // A saved preset lands as its effect with its values.
        let library = EffectLibrary.shared
        var effect = try #require(EffectCatalog.descriptor(for: "stylize.invert")).makeInstance()
        effect.params[effect.params.keys.sorted().first ?? ""] = .number(0.25)
        let preset = library.savePreset(named: "Test Preset \(UUID())", from: effect)
        defer { library.deletePreset(preset.id) }
        let clip = Self.v1(session)[0]
        #expect(panel.performDrop(Self.pasteboard(KinemaPasteboard.Contents(effectPresets: [preset.id])), at: TL.centre(of: clip.id, panel), modifiers: []))
        #expect(Self.v1(session)[0].effects.first?.params == effect.params && Self.v1(session)[0].effects.first?.id != effect.id)
        // The source monitor's video-only handle leaves the sound behind.
        let asset = session.project.assets[2]
        let videoOnly = KinemaPasteboard.Contents(assets: [KinemaPasteboard.AssetDrag(assetID: asset.id, includesAudio: false)])
        let point = CGPoint(x: TL.x(TL.frames(200), panel) + 1, y: panel.layoutModel.rowRect(for: .video(0)).midY)
        let audioBefore = session.timeline!.audioTracks[0].clips.count
        #expect(panel.performDrop(Self.pasteboard(videoOnly), at: point, modifiers: []))
        #expect(Self.v1(session).last?.start == TL.frames(200) && session.timeline!.audioTracks[0].clips.count == audioBefore)
        // A sequence lands as a nested clip.
        var other = Timeline(name: "Other", settings: session.timeline!.settings, videoTrackCount: 1, audioTrackCount: 1)
        other.place([PlacedClip(Clip(name: "x", content: .solid(RGBAColor(red: 1, green: 0, blue: 0)), start: .zero, duration: TL.frames(15)), on: .video(0))], mode: .overwrite)
        session.edit("Add") { $0.timelines.append(other) }
        let later = CGPoint(x: TL.x(TL.frames(300), panel) + 1, y: point.y)
        #expect(panel.performDrop(Self.pasteboard(KinemaPasteboard.Contents(sequences: [other.id])), at: later, modifiers: []))
        let nestedClip = session.timeline!.videoTracks[0].clip(at: TL.frames(300))
        guard case .nested(let id)? = nestedClip?.content else { Issue.record("no nested clip"); return }
        #expect(id == other.id && nestedClip?.duration == TL.frames(15))
    }

    @Test func finderFilesAreImportedThenPlacedAtTheDrop() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (session, panel, window) = try Self.make(tracks: 1)
        defer { window.close() }
        let url = try TestMedia.makeMovie(in: directory, name: "dropped", frameCount: 20)
        let board = NSPasteboard(name: NSPasteboard.Name("kinema.tests.files.\(UUID().uuidString)"))
        board.clearContents()
        board.writeObjects([url as NSURL])
        let point = CGPoint(x: TL.x(TL.frames(150), panel) + 1, y: panel.layoutModel.rowRect(for: .video(0)).midY)
        #expect(panel.dropUpdated(board, at: point, modifiers: []) == .copy && panel.overlay.insertTime == TL.frames(150))
        #expect(panel.performDrop(board, at: point, modifiers: []))
        let deadline = Date().addingTimeInterval(20)
        while session.timeline?.videoTracks[0].clips.count != 4, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let placed = try #require(session.timeline?.videoTracks[0].clips.last)
        #expect(placed.start == TL.frames(150) && placed.duration == TL.frames(20) && placed.name == "dropped")
        #expect(session.timeline?.audioTracks[0].clips.last?.start == TL.frames(150))
        #expect(session.project.assets.contains { $0.name == "dropped" })
    }

    // MARK: Pixels

    @Test(arguments: [NSAppearance.Name.darkAqua, .aqua])
    func clipBodiesLandWhereTheLayoutSaysAndThePlayheadIsThePlayheadColor(appearance: NSAppearance.Name) throws {
        let session = try TL.session(TL.project(video: 1, audio: 1, perTrack: 3, length: 30, gap: 10))
        let (panel, window) = TL.panel(session, appearance: appearance)
        defer { window.close() }
        TL.setView(panel, pps: 300)
        session.program.seek(to: TL.frames(35))
        panel.updatePlayhead()
        for scale in [CGFloat(1), 2] {
            let image = try #require(panel.snapshotImage(scale: scale))
            let area = panel.clipAreaFrame
            let clip = Self.v1(session)[1]
            let rect = panel.layoutModel.clipRect(start: clip.start, end: clip.end, on: .video(0)).offsetBy(dx: area.minX, dy: area.minY)
            // The name strip is the clip's label color (default video clip color).
            let strip = TL.pixel(image, CGPoint(x: rect.maxX - 6, y: rect.minY + 3), scale: scale)
            #expect(TL.close(strip, TL.rgb(Theme.NS.videoClip, appearance), tolerance: 8), "strip \(strip) at \(scale)x")
            // Just left of the clip is lane, not clip.
            let lane = TL.pixel(image, CGPoint(x: rect.minX - 4, y: rect.midY), scale: scale)
            #expect(TL.close(lane, TL.rgb(Theme.NS.laneVideo, appearance), tolerance: 4), "lane \(lane)")
            // The playhead column.
            let x = try #require(panel.playheadX)
            #expect(abs(x - 0.5 - (area.minX + panel.layoutModel.x(for: TL.frames(35)))) <= 0.5)
            let head = TL.pixel(image, CGPoint(x: x, y: area.minY + 40), scale: scale)
            #expect(TL.close(head, TL.rgb(Theme.NS.playhead, appearance), tolerance: 10), "playhead \(head)")
        }
    }

    @Test func idlePanelSchedulesNothing() async throws {
        let session = try TL.session(TL.project())
        let (panel, window) = TL.panel(session)
        defer { window.close() }
        _ = panel.snapshotImage(scale: 1)
        // Fake assets have no picture or sound: once those loads fail there is nothing left to do.
        let deadline = Date().addingTimeInterval(10)
        while !panel.isIdle, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            _ = panel.snapshotImage(scale: 1)
        }
        #expect(panel.isIdle)
        #expect(!panel.meters.isLinkRunning && panel.autoscrollTimer == nil)
        // Nothing draws by itself: no frame is pending and none is presented while the panel sits.
        let frames = panel.presentedFrameCount
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(panel.presentedFrameCount == frames && panel.isIdle)
    }
}

/// The few helpers the panel keeps on top of Core's operations (see `Timeline+PanelEditing.swift`).
@MainActor @Suite struct TimelinePanelEditingTests {
    static func timeline(gap: Int = 0) -> Timeline { TL.project(video: 1, audio: 1, perTrack: 3, length: 30, gap: gap).timelines[0] }

    @Test func rateStretchKeepsTheSourceAndTheOppositeEdge() {
        var timeline = Self.timeline(gap: 10)
        let id = timeline.videoTracks[0].clips[1].id
        let original = timeline.clip(id)!
        let reached = timeline.rateStretch(id, edge: .head, to: TL.frames(35), linked: false)
        let clip = timeline.clip(id)!
        #expect(reached == TL.frames(35) && clip.start == TL.frames(35) && clip.end == original.end && clip.sourceStart == original.sourceStart)
        #expect(abs(clip.speed - 30.0 / 35) < 1e-9)
        #expect(abs(clip.sourceRange.duration.seconds - original.sourceRange.duration.seconds) < 1e-6)
        #expect(timeline.isValid)
        // Shortening from the head keeps the end too.
        var shorter = Self.timeline(gap: 10)
        #expect(shorter.rateStretch(shorter.videoTracks[0].clips[1].id, edge: .head, to: TL.frames(55), linked: false) == TL.frames(55))
        let short = shorter.videoTracks[0].clips[1]
        #expect(short.start == TL.frames(55) && short.end == TL.frames(70) && abs(short.speed - 2) < 1e-9)
        // Stops at the previous clip, and at one frame.
        let stopped = timeline.rateStretch(id, edge: .head, to: .zero, linked: false)
        #expect(stopped == TL.frames(30))
        var tiny = timeline
        let firstID = tiny.videoTracks[0].clips[0].id
        let shortest = tiny.rateStretch(firstID, edge: .tail, to: TL.frames(0), linked: false)
        #expect(shortest == TL.frames(1) && tiny.clip(firstID)?.duration == TL.frames(1))
    }

    @Test func rateStretchOfALinkedPairStretchesBothAndStopsForEither() {
        var timeline = Self.timeline(gap: 10)
        let video = timeline.videoTracks[0].clips[0].id
        let audio = timeline.audioTracks[0].clips[0].id
        // The sound's neighbour is closer than the picture's: the stretch stops there for both.
        timeline.audioTracks[0].clips[1].start = TL.frames(35)
        let reached = timeline.rateStretch(video, edge: .tail, to: TL.frames(40), linked: true)
        #expect(reached == TL.frames(35))
        #expect(timeline.clip(video)?.end == TL.frames(35) && timeline.clip(audio)?.end == TL.frames(35))
        #expect(timeline.clip(video)?.speed == timeline.clip(audio)?.speed)
        #expect(abs((timeline.clip(video)?.speed ?? 0) - 30.0 / 35) < 1e-9)
    }

    @Test func speedFittingNeverLosesAFrameToRounding() {
        let rate = FrameRate.fps30
        for spanFrames in [1, 7, 30, 31, 299, 1001] {
            for durationFrames in [1, 3, 29, 35, 97, 2000] {
                let span = rate.time(ofFrame: spanFrames)
                let duration = rate.time(ofFrame: durationFrames)
                let speed = Timeline.speed(fitting: span, into: duration)
                let length = Int64((Double(span.ticks) / speed).rounded(.down))
                #expect(length >= duration.ticks && length < duration.ticks + rate.frameDuration.ticks)
            }
        }
    }

    @Test func movingATransitionKeepsItsLengthAndItsCut() {
        var timeline = Self.timeline()
        let id = timeline.addTransition(typeID: BuiltIn.crossDissolve, at: TL.frames(30), on: .video(0), duration: TL.frames(10))!
        #expect(timeline.moveTransition(id, by: TL.frames(3)) == TimeRange(start: TL.frames(28), end: TL.frames(38)))
        // Past the point where the cut would leave it: it stops with the cut at its edge, still 10 long.
        #expect(timeline.moveTransition(id, by: TL.frames(-100)) == TimeRange(start: TL.frames(20), end: TL.frames(30)))
        #expect(timeline.moveTransition(id, by: TL.frames(100)) == TimeRange(start: TL.frames(30), end: TL.frames(40)))
        #expect(timeline.isValid)
        timeline.videoTracks[0].isLocked = true
        #expect(timeline.moveTransition(id, by: TL.frames(-2)) == nil)
    }

    @Test func editPointsListEveryClipEdgeOnTheTracksGiven() {
        var timeline = Self.timeline(gap: 10)
        timeline.audioTracks[0].clips[0].duration = TL.frames(25)
        #expect(timeline.editPoints(on: [.video(0)]) == [0, 30, 40, 70, 80, 110].map { TL.frames($0) })
        #expect(timeline.editPoints(on: [.video(0), .audio(0)]) == [0, 25, 30, 40, 70, 80, 110].map { TL.frames($0) })
        #expect(timeline.editPoints(on: []).isEmpty)
        #expect(timeline.clipsUnder(TL.frames(45), on: [.audio(0), .video(0)]).map(\.id) == [timeline.audioTracks[0].clips[1].id, timeline.videoTracks[0].clips[1].id])
    }
}

@MainActor @Suite struct TimelineRendererTests {
    @Test func instanceStructsMatchTheShaderLayouts() {
        // Metal: 5 float4 + 4 scalars; 4 float4; 3 float4 + 8 scalars; float2 + float2.
        #expect(MemoryLayout<ShapeInstance>.stride == 96)
        #expect(MemoryLayout<SpriteInstance>.stride == 64)
        #expect(MemoryLayout<WaveInstance>.stride == 80)
        #expect(MemoryLayout<TimelineUniforms>.stride == 16)
    }

    @Test func cachesStayWithinBudgetsAndEmptyWhenPurged() throws {
        let renderer = try TimelineRenderer()
        #expect(renderer.thumbnails.budgetBytes >= 8 << 20 && renderer.thumbnails.budgetBytes <= 32 << 20)
        #expect(renderer.waveforms.budgetBytes >= 4 << 20 && renderer.waveforms.budgetBytes <= 32 << 20)
        #expect(renderer.thumbnails.residentBytes == 0)
        // Waveform blocks that load past the budget evict the least recently drawn.
        let cache = WaveformCache(physicalMemory: 1 << 30)
        #expect(cache.budgetBytes == 4 << 20)
        renderer.purge()
        #expect(renderer.thumbnails.residentBytes == 0 && renderer.waveforms.residentBytes == 0 && renderer.thumbnails.cachedCount == 0)
    }

    @Test func waveformLevelsGiveColumnsOneToTwoPixelsWide() {
        for pixelsPerSecond in [0.01, 0.7, 1, 3, 100, 48_000, 1e6] {
            let level = WaveformCache.level(forPixelsPerSecond: pixelsPerSecond)
            let width = pixelsPerSecond / WaveformCache.columnsPerSecond(level: level)
            #expect(width >= 1 - 1e-9 && width < 2 + 1e-9)
        }
    }

    @Test func labelAtlasRasterizesOnceAndStartsOverWhenFull() throws {
        let atlas = try LabelAtlas(device: RenderDevice.shared().device)
        let a = try #require(atlas.entry("Interview wide", style: .name, scale: 2))
        let b = try #require(atlas.entry("Interview wide", style: .name, scale: 2))
        #expect(a.uv == b.uv && atlas.rasterizedCount == 1)
        #expect(a.height > 20 && a.width > 100)
        let generation = atlas.generation
        for index in 0..<4000 { _ = atlas.entry("Clip name number \(index) with some length", style: .name, scale: 2) }
        #expect(atlas.generation > generation)
        #expect(atlas.entry("textformat", style: .symbol, scale: 2) != nil)
    }
}
