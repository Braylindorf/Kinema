// OWNER: App workstream (W7). The menu bar's editing commands, headless, through the same code the menus run.
import Foundation
import Testing
import KinemaCore
import KinemaEngine
import KinemaTestSupport
@testable import KinemaUI

@MainActor @Suite(.serialized) struct SessionCommandsTests {
    typealias F = Fixture

    @Test func addEditCutsTargetedClipsUnderThePlayhead() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.session.program.seek(to: F.f(15))
        fx.commands.addEdit()
        #expect(fx.timeline.videoTracks[0].clips.count == 4)
        #expect(fx.timeline.audioTracks[0].clips.count == 4)
        #expect(fx.session.undoName == "Add Edit")
        // On a cut nothing is under the playhead's interior: nothing changes, and it says so.
        fx.session.program.seek(to: F.f(30))
        fx.session.editTimeline("Untarget") { $0.videoTracks[0].isTargeted = false; $0.audioTracks[0].isTargeted = false }
        fx.commands.addEdit()
        #expect(fx.timeline.videoTracks[0].clips.count == 4)
        #expect(fx.session.statusMessage?.contains("no clip under the playhead") == true)
        // ⇧⌘K ignores targeting.
        fx.session.program.seek(to: F.f(45))
        fx.commands.addEdit(allTracks: true)
        #expect(fx.timeline.videoTracks[0].clips.count == 5)
    }

    @Test func deleteAndRippleDelete() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let second = fx.timeline.videoTracks[0].clips[1]
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(second.id)
        fx.commands.deleteSelection(ripple: false)
        #expect(fx.timeline.videoTracks[0].clips.count == 2 && fx.timeline.duration == F.f(90))
        #expect(fx.session.selectedClipIDs.isEmpty)
        fx.session.undo()
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(second.id)
        fx.commands.deleteSelection(ripple: true)
        #expect(fx.timeline.duration == F.f(60) && fx.session.undoName == "Ripple Delete")
        #expect(fx.timeline.videoTracks[0].clips[1].start == F.f(30))
    }

    @Test func marksOnProgramAndSource() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.session.program.seek(to: F.f(10))
        fx.commands.markIn(.program)
        fx.session.program.seek(to: F.f(20))
        fx.commands.markOut(.program)
        // Out sits after the frame under the playhead: In and Out on one frame mark one frame.
        #expect(fx.timeline.inPoint == F.f(10) && fx.timeline.outPoint == F.f(21))
        // An In after the Out clears the Out.
        fx.session.program.seek(to: F.f(40))
        fx.commands.markIn(.program)
        #expect(fx.timeline.inPoint == F.f(40) && fx.timeline.outPoint == nil)
        fx.commands.clearMarks(.program, in: true, out: true)
        #expect(fx.timeline.inPoint == nil)
        // X marks the clip under the playhead.
        fx.session.program.seek(to: F.f(35))
        fx.commands.markClip()
        #expect(fx.timeline.inPoint == F.f(30) && fx.timeline.outPoint == F.f(60))
        fx.commands.goToMark(.program, out: true)
        #expect(fx.session.program.currentTime == F.f(59))

        // Source marks live on the asset.
        let asset = fx.assets[0]
        fx.session.openInSource(asset.id)
        fx.session.source.seek(to: F.f(5))
        fx.commands.markIn(.source)
        fx.session.source.seek(to: F.f(14))
        fx.commands.markOut(.source)
        #expect(fx.session.project.asset(asset.id)?.markIn == F.f(5) && fx.session.project.asset(asset.id)?.markOut == F.f(15))
        #expect(fx.commands.marks(.source).0 == F.f(5))
    }

    @Test func liftAndExtract() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.commands.liftOrExtract(ripple: false)
        #expect(fx.session.statusMessage == "Mark an In and an Out point, or select clips, first.")
        fx.session.editTimeline("Mark") { $0.inPoint = F.f(20); $0.outPoint = F.f(40) }
        fx.commands.liftOrExtract(ripple: false)
        #expect(fx.timeline.duration == F.f(90) && fx.timeline.videoTracks[0].clip(at: F.f(30)) == nil)
        fx.session.undo()
        fx.commands.liftOrExtract(ripple: true)
        #expect(fx.timeline.duration == F.f(70) && fx.timeline.inPoint == nil && fx.session.undoName == "Extract")
    }

    @Test func markersAddNavigateClear() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        for frame in [10, 50, 30] {
            fx.session.program.seek(to: F.f(frame))
            fx.commands.addMarker(name: "m\(frame)")
        }
        #expect(fx.timeline.markers.map(\.time) == [F.f(10), F.f(30), F.f(50)])
        fx.session.program.seek(to: F.f(30))
        #expect(fx.commands.addMarker() == nil, "a second marker on one frame is refused")
        fx.commands.goToMarker(next: true)
        #expect(fx.session.program.currentTime == F.f(50))
        fx.commands.goToMarker(next: false)
        #expect(fx.session.program.currentTime == F.f(30))
        fx.commands.clearMarkerAtPlayhead()
        #expect(fx.timeline.markers.count == 2)
        fx.commands.clearAllMarkers()
        #expect(fx.timeline.markers.isEmpty)
    }

    @Test func defaultTransitions() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.session.program.seek(to: F.f(28))
        #expect(fx.commands.applyDefaultTransition(.video) == 1)
        let transition = try #require(fx.timeline.videoTracks[0].transitions.first)
        #expect(transition.cut == F.f(30) && transition.typeID == BuiltIn.crossDissolve)
        #expect(fx.session.selectedTransitionID == transition.id)
        #expect(fx.commands.applyDefaultTransition(.audio) == 1)
        #expect(fx.timeline.audioTracks[0].transitions.first?.typeID == BuiltIn.constantPowerCrossfade)
        // ⇧D: both ends of the selected clip, on each of its tracks.
        let middle = fx.timeline.videoTracks[0].clips[1]
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(middle.id)
        #expect(fx.commands.applyDefaultTransitionsToSelection() == 4)
        #expect(fx.timeline.videoTracks[0].transitions.map(\.cut) == [F.f(30), F.f(60)])
        // Deleting a selected transition (no clips selected).
        fx.session.selectedClipIDs = []
        fx.session.selectedTransitionID = fx.timeline.videoTracks[0].transitions[0].id
        fx.commands.deleteSelection(ripple: false)
        #expect(fx.timeline.videoTracks[0].transitions.count == 1)
    }

    @Test func rippleTrimToPlayhead() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.session.program.seek(to: F.f(40))
        fx.commands.rippleTrimToPlayhead(.head)
        // The middle clip now starts where the playhead was in its content, and everything closes up.
        #expect(fx.timeline.duration == F.f(80) && fx.session.program.currentTime == F.f(30))
        #expect(fx.timeline.videoTracks[0].clips[1].sourceStart == F.f(10) && fx.timeline.audioTracks[0].clips[1].sourceStart == F.f(10))
        fx.session.undo()
        fx.session.program.seek(to: F.f(40))
        fx.commands.rippleTrimToPlayhead(.tail)
        #expect(fx.timeline.videoTracks[0].clips[1].end == F.f(40) && fx.timeline.duration == F.f(70))
    }

    @Test func enableLinkGroupLabelRename() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clip = fx.timeline.videoTracks[0].clips[0]
        let audio = fx.timeline.audioTracks[0].clips[0]
        fx.session.selectedClipIDs = [clip.id, audio.id]
        fx.commands.toggleEnabled()
        #expect(fx.timeline.clip(clip.id)?.isEnabled == false && fx.timeline.clip(audio.id)?.isEnabled == false)
        fx.commands.toggleEnabled()
        #expect(fx.timeline.clip(clip.id)?.isEnabled == true)
        // They share a link already: ⌘L unlinks, again links.
        fx.commands.linkUnlink()
        #expect(fx.timeline.clip(clip.id)?.linkID == nil && fx.session.undoName == "Unlink")
        fx.commands.linkUnlink()
        #expect(fx.timeline.clip(clip.id)?.linkID != nil && fx.timeline.clip(clip.id)?.linkID == fx.timeline.clip(audio.id)?.linkID)
        let other = fx.timeline.videoTracks[0].clips[1]
        fx.session.selectedClipIDs = [clip.id, other.id]
        fx.commands.group(true)
        // Core's groups: grouped clips select together (and keep their own links).
        #expect(fx.timeline.clip(clip.id)?.groupID != nil && fx.timeline.clip(clip.id)?.groupID == fx.timeline.clip(other.id)?.groupID)
        #expect(fx.timeline.selectionExpanded([clip.id], linked: false, grouped: true) == [clip.id, other.id])
        fx.commands.group(false)
        #expect(fx.timeline.clip(clip.id)?.groupID == nil && fx.session.undoName == "Ungroup")
        fx.commands.setLabel(.rose)
        #expect(fx.timeline.clip(other.id)?.label == .rose)
        fx.commands.rename(clip: clip.id, to: "  Opening  ")
        #expect(fx.timeline.clip(clip.id)?.name == "Opening")
        fx.commands.rename(clip: clip.id, to: "   ")
        #expect(fx.timeline.clip(clip.id)?.name == "Opening", "a blank name is ignored")
    }

    @Test func nudgeAndMoveBetweenTracks() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let last = fx.timeline.videoTracks[0].clips[2]
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(last.id)
        fx.commands.nudge(frames: 5)
        #expect(fx.timeline.clip(last.id)?.start == F.f(65))
        fx.commands.nudge(frames: -1)
        #expect(fx.timeline.clip(last.id)?.start == F.f(64))
        // Up on screen: the picture to V2; its sound would go above A1, where there's no track, so it stays.
        fx.commands.moveSelection(tracks: 1)
        #expect(fx.timeline.locate(last.id)?.address == .video(1))
        let audio = fx.timeline.linkedClipIDs(last.id).subtracting([last.id]).first!
        #expect(fx.timeline.locate(audio)?.address == .audio(0))
        // Down on screen: the picture back to V1 and the sound down to A2 (both away from the divider's other side).
        fx.commands.moveSelection(tracks: -1)
        #expect(fx.timeline.locate(last.id)?.address == .video(0) && fx.timeline.locate(audio)?.address == .audio(1))
        // A locked destination: nothing can move, and it says so.
        fx.session.editTimeline("Lock") { $0.audioTracks[2].isLocked = true }
        fx.commands.moveSelection(tracks: -1)
        #expect(fx.timeline.locate(audio)?.address == .audio(1) && fx.session.statusMessage == "There's no unlocked track to move to.")
    }

    @Test func editPointNavigation() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.session.program.seek(to: F.f(40))
        #expect(fx.commands.editPoint(after: true) == F.f(60))
        #expect(fx.commands.editPoint(after: false) == F.f(30))
        fx.commands.goToEdit(next: false)
        #expect(fx.session.program.currentTime == F.f(30))
    }

    @Test func tracksAddAndDeleteTargeted() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.commands.addTrack(.video)
        #expect(fx.timeline.videoTracks.count == 4 && fx.timeline.videoTracks[3].name == "V4")
        fx.session.editTimeline("Target") { timeline in
            for index in timeline.videoTracks.indices { timeline.videoTracks[index].isTargeted = index == 3 }
            for index in timeline.audioTracks.indices { timeline.audioTracks[index].isTargeted = false }
        }
        fx.commands.deleteTargetedTracks()
        #expect(fx.timeline.videoTracks.count == 3)
    }

    @Test func clipboardCopyPasteInsertDuplicate() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clipboard = KinemaClipboard()
        let first = fx.timeline.videoTracks[0].clips[0]
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(first.id)
        #expect(fx.commands(using: clipboard).copy())
        #expect(clipboard.clips?.items.count == 2 && clipboard.clips?.duration == F.f(30))
        // Paste at the playhead overwrites and moves the playhead to the end of what was pasted.
        fx.session.program.seek(to: F.f(90))
        fx.commands(using: clipboard).paste()
        #expect(fx.timeline.duration == F.f(120) && fx.session.program.currentTime == F.f(120))
        let pasted = fx.session.selectedClipIDs
        #expect(pasted.count == 2 && pasted.isDisjoint(with: [first.id]))
        // The pasted pair is linked to each other, not to the original.
        let pastedLinks = Set(pasted.compactMap { fx.timeline.clip($0)?.linkID })
        #expect(pastedLinks.count == 1 && pastedLinks.first != first.linkID)
        // Paste Insert pushes later clips along.
        fx.session.program.seek(to: F.f(30))
        fx.commands(using: clipboard).paste(insert: true)
        #expect(fx.timeline.duration == F.f(150) && fx.session.undoName == "Paste Insert")
        // Cut leaves a gap.
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(first.id)
        fx.commands(using: clipboard).cut()
        #expect(fx.timeline.videoTracks[0].clip(at: F.f(10)) == nil && fx.timeline.duration == F.f(150))
        // Duplicate places a copy right after the selection.
        let last = fx.timeline.videoTracks[0].clips.last!
        fx.session.selectedClipIDs = [last.id]
        fx.commands.duplicateSelection()
        #expect(fx.timeline.videoTracks[0].clips.last?.start == last.end)
        // Nothing to paste: nothing happens.
        let before = fx.timeline
        fx.commands(using: KinemaClipboard()).paste()
        #expect(fx.timeline == before)
    }

    @Test func pasteAttributesCopiesChosenValues() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clipboard = KinemaClipboard()
        let source = fx.timeline.videoTracks[0].clips[0]
        let invert = try #require(EffectCatalog.descriptor(for: "stylize.invert"))
        fx.session.editTimeline("Setup") { timeline in
            timeline.updateClip(source.id) { clip in
                clip.transform.position = .point(0.25, 0.75)
                clip.transform.opacity = .number(0.5)
                clip.effects = [invert.makeInstance()]
            }
        }
        fx.session.selectedClipIDs = [source.id]
        fx.commands(using: clipboard).copy()
        let target = fx.timeline.videoTracks[0].clips[2]
        fx.session.selectedClipIDs = [target.id]
        var options = PasteAttributeOptions()
        options.opacity = false
        options.effects = [0]
        fx.commands(using: clipboard).pasteAttributes(options)
        let result = try #require(fx.timeline.clip(target.id))
        #expect(result.transform.position.base.point?.x == 0.25)
        #expect(result.transform.opacity.base.number == 1, "opacity wasn't chosen")
        #expect(result.effects.count == 1 && result.effects[0].typeID == invert.id && result.effects[0].id != fx.timeline.clip(source.id)?.effects[0].id)
        #expect(fx.session.undoName == "Paste Attributes")
    }

    @Test func speedChangesDurationAndRipples() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let middle = fx.timeline.videoTracks[0].clips[1]
        fx.session.selectedClipIDs = [middle.id]
        // Slower without ripple stops at the next clip.
        fx.commands.setSpeed(0.5, reversed: false, ripple: false)
        #expect(fx.timeline.clip(middle.id)?.duration == F.f(30) && fx.timeline.clip(middle.id)?.speed == 0.5)
        fx.session.undo()
        // With ripple, it doubles and later clips move along.
        fx.commands.setSpeed(0.5, reversed: false, ripple: true)
        #expect(fx.timeline.clip(middle.id)?.duration == F.f(60) && fx.timeline.duration == F.f(120))
        fx.session.undo()
        // Faster shortens; reversing starts from the last source frame.
        fx.commands.setSpeed(2, reversed: true, ripple: true)
        let fast = try #require(fx.timeline.clip(middle.id))
        #expect(fast.duration == F.f(15) && fast.isReversed && fast.sourceStart == F.f(30) && fx.timeline.videoTracks[0].end == F.f(75))
        #expect(fast.sourceRange == TimeRange(start: .zero, duration: F.f(30)))
    }

    @Test func nestReplacesSelectionWithOneClip() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let a = fx.timeline.videoTracks[0].clips[0], b = fx.timeline.videoTracks[0].clips[1]
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(a.id).union(fx.timeline.linkedClipIDs(b.id))
        let nestedID = try #require(fx.commands.nestSelection(name: "Nest"))
        let nested = try #require(fx.session.project.timeline(nestedID))
        #expect(nested.videoTracks[0].clips.count == 2 && nested.audioTracks[0].clips.count == 2 && nested.duration == F.f(60))
        #expect(fx.timeline.videoTracks[0].clips.count == 2)
        let replacement = fx.timeline.videoTracks[0].clips[0]
        #expect(replacement.content == .nested(timelineID: nestedID) && replacement.duration == F.f(60))
        #expect(fx.session.undoName == "Nest")
        fx.session.undo()
        #expect(fx.session.project.timelines.count == 1 && fx.timeline.videoTracks[0].clips.count == 3)
    }

    @Test func audioGainAndFrameSize() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let audio = fx.timeline.audioTracks[0].clips[0]
        fx.session.selectedClipIDs = [audio.id]
        fx.session.editTimeline("Key") { $0.updateClip(audio.id) { $0.volume = AnimatedValue(.number(0), keyframes: [Keyframe(time: .zero, value: .number(-6))]) } }
        fx.commands.audioGain(3, absolute: false)
        #expect(fx.timeline.clip(audio.id)?.volume.base == .number(3) && fx.timeline.clip(audio.id)?.volume.keyframes.first?.value == .number(-3))
        fx.commands.audioGain(-10, absolute: true)
        #expect(fx.timeline.clip(audio.id)?.volume == .number(-10))
        // Selecting only video: gain says why.
        let video = fx.timeline.videoTracks[0].clips[0]
        fx.session.selectedClipIDs = [video.id]
        fx.commands.audioGain(1, absolute: false)
        #expect(fx.session.statusMessage == "Select an audio clip first.")
        // A 320×180 sequence made 640×360: fit = 2, fill = 2 (same aspect).
        fx.session.editTimeline("Size") { $0.settings.size = PixelSize(width: 640, height: 480) }
        fx.commands.scaleToFrame(fill: false)
        #expect(fx.timeline.clip(video.id)?.transform.scale == .point(2, 2))
        fx.commands.scaleToFrame(fill: true)
        #expect(fx.timeline.clip(video.id)?.transform.scale == .point(480.0 / 180, 480.0 / 180))
        #expect(SessionCommands.frameScale(source: PixelSize(width: 0, height: 0), frame: .hd1080, fill: false) == 1)
    }

    @Test func insertAndOverwriteFromSource() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.commands.editFromSource(.overwrite)
        #expect(fx.session.statusMessage == "Open a clip in the source monitor first.")
        let asset = fx.assets[1]
        fx.session.openInSource(asset.id)
        fx.session.edit("Marks") { project in
            let index = project.assets.firstIndex { $0.id == asset.id }!
            project.assets[index].markIn = F.f(10)
            project.assets[index].markOut = F.f(20)
        }
        fx.session.program.seek(to: F.f(30))
        fx.commands.editFromSource(.insert)
        #expect(fx.timeline.duration == F.f(100) && fx.session.program.currentTime == F.f(40))
        let inserted = fx.timeline.videoTracks[0].clip(at: F.f(30))
        #expect(inserted?.sourceStart == F.f(10) && inserted?.duration == F.f(10))
        // Video only: no sound clip is placed.
        let audioBefore = fx.timeline.audioTracks[0].clips.count
        fx.commands.editFromSource(.overwrite, video: true, audio: false)
        #expect(fx.timeline.audioTracks[0].clips.count == audioBefore && fx.timeline.duration == F.f(100))
        // Match frame: the source opens at the same picture.
        fx.session.program.seek(to: F.f(35))
        fx.commands.matchFrame()
        #expect(fx.session.sourceAssetID == asset.id && fx.session.source.currentTime == F.f(15))
    }

    @Test func replaceWithSourceKeepsPlaceAndLength() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let target = fx.timeline.videoTracks[0].clips[0]
        fx.session.selectedClipIDs = [target.id]
        fx.session.openInSource(fx.assets[2].id)
        fx.commands.replaceWithSource()
        let replaced = try #require(fx.timeline.videoTracks[0].clips.first)
        #expect(replaced.assetID == fx.assets[2].id && replaced.start == .zero && replaced.duration == F.f(30))
    }

    @Test func binsMoveRenameDeleteRelink() async throws {
        let fx = try await F.make(placed: true)
        defer { fx.cleanUp() }
        let bin = fx.commands.newBin()
        let second = fx.commands.newBin()
        #expect(fx.session.project.bins.map(\.name) == ["Bin", "Bin 2"])
        let child = fx.commands.newBin(named: "Selects", in: bin)
        fx.commands.move(assets: [fx.assets[0].id], bins: [], into: child)
        #expect(fx.session.project.asset(fx.assets[0].id)?.binID == child)
        // A bin can't go inside itself.
        fx.commands.move(assets: [], bins: [bin], into: child)
        #expect(fx.session.project.bins.first { $0.id == bin }?.parentID == nil)
        fx.commands.move(assets: [], bins: [second], into: bin)
        #expect(fx.commands.binsWithDescendants([bin]) == [bin, child, second])
        fx.commands.renameBin(bin, to: "Footage")
        fx.commands.renameAsset(fx.assets[1].id, to: "Wide")
        #expect(fx.session.project.bins.first { $0.id == bin }?.name == "Footage" && fx.session.project.asset(fx.assets[1].id)?.name == "Wide")
        fx.commands.setAssetLabel(.forest, for: [fx.assets[1].id])
        #expect(fx.session.project.asset(fx.assets[1].id)?.label == .forest)
        // Deleting the bin takes the asset inside it and that asset's clips.
        #expect(fx.commands.clipCount(using: [fx.assets[0].id]) == 2)
        fx.commands.deleteItems(assets: [], bins: [bin], sequences: [])
        #expect(fx.session.project.bins.isEmpty && fx.session.project.asset(fx.assets[0].id) == nil)
        #expect(fx.timeline.allClips.count == 4)
        fx.session.undo()
        #expect(fx.session.project.bins.count == 3 && fx.timeline.allClips.count == 6)
        // Duplicate and offline.
        fx.commands.duplicate(assets: [fx.assets[2].id])
        #expect(fx.session.project.assets.count == 4 && fx.session.project.assets.last?.name.hasSuffix("copy") == true)
        let none = await fx.commands.offlineAssets()
        #expect(none.isEmpty)
        // A moved file is followed through its bookmark (MediaLibrary.location): not offline.
        try FileManager.default.moveItem(at: fx.assets[2].url, to: fx.directory.appendingPathComponent("moved.mp4"))
        let afterMove = await fx.commands.offlineAssets()
        #expect(!afterMove.contains(fx.assets[2].id))
        // A deleted one is offline until relinked to a copy.
        try FileManager.default.copyItem(at: fx.directory.appendingPathComponent("moved.mp4"), to: fx.directory.appendingPathComponent("copy.mp4"))
        try FileManager.default.removeItem(at: fx.directory.appendingPathComponent("moved.mp4"))
        let afterDelete = await fx.commands.offlineAssets()
        #expect(afterDelete.contains(fx.assets[2].id))
        try FileManager.default.moveItem(at: fx.directory.appendingPathComponent("copy.mp4"), to: fx.directory.appendingPathComponent("moved.mp4"))
        try await fx.commands.relink(fx.assets[2].id, to: fx.directory.appendingPathComponent("moved.mp4"))
        let afterRelink = await fx.commands.offlineAssets()
        #expect(fx.session.project.asset(fx.assets[2].id)?.url.lastPathComponent == "moved.mp4" && !afterRelink.contains(fx.assets[2].id))
    }

    @Test func generatedItemsFindAFreeTrack() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.session.program.seek(to: F.f(10))
        let title = try #require(fx.commands.newTitle(text: "Hello", duration: F.f(30)))
        #expect(fx.timeline.locate(title)?.address == .video(1))
        if case .title(let document) = fx.timeline.clip(title)?.content { #expect(document.layers.first?.kind == .text("Hello")) } else { Issue.record("not a title") }
        let matte = try #require(fx.commands.newColorMatte(.white, duration: F.f(30)))
        #expect(fx.timeline.locate(matte)?.address == .video(2))
        let adjustment = try #require(fx.commands.newAdjustmentLayer(duration: F.f(30)))
        // V2 and V3 are busy here, V1 too: a new track is made.
        #expect(fx.timeline.locate(adjustment)?.address == .video(3) && fx.timeline.videoTracks.count == 4)
        // A shape joins the selected title.
        fx.session.selectedClipIDs = [title]
        fx.commands.addShape(.ellipse)
        if case .title(let document) = fx.timeline.clip(title)?.content { #expect(document.layers.count == 2) }
        let bars = SessionCommands.smpteBars()
        #expect(bars.layers.count == 1 + 7 + 7 + 5 && bars.layers[1].fill == RGBAColor(red: 0.75, green: 0.75, blue: 0.75))
    }

    @Test func selectionCommands() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        fx.commands.selectAll()
        #expect(fx.session.selectedClipIDs.count == 6)
        fx.commands.deselectAll()
        #expect(fx.session.selectedClipIDs.isEmpty)
        fx.session.program.seek(to: F.f(45))
        fx.commands.selectClipAtPlayhead()
        #expect(fx.session.selectedClipIDs == fx.timeline.linkedClipIDs(fx.timeline.videoTracks[0].clips[1].id))
        fx.session.isLinkedSelectionEnabled = false
        #expect(fx.commands.expandLinks([fx.timeline.videoTracks[0].clips[1].id]).count == 1)
    }

    @Test func sequenceSettingsAndNewSequenceFromClip() async throws {
        let fx = try await F.make(placed: false)
        defer { fx.cleanUp() }
        fx.commands.newSequence(from: fx.assets[0].id)
        #expect(fx.session.timeline?.settings.size == PixelSize(width: 320, height: 180))
        #expect(fx.session.timeline?.videoTracks[0].clips.count == 1)
        var settings = fx.timeline.settings
        settings.frameRate = .fps25
        fx.commands.updateSequenceSettings(fx.timeline.id, name: "Renamed", settings: settings)
        #expect(fx.timeline.name == "Renamed" && fx.timeline.frameRate == .fps25)
    }
}
