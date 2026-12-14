// OWNER: App workstream (W7). Keyframe editing as the inspector does it: stopwatch, add/remove at the
// playhead, navigation, moving, interpolation, copy/paste, and drags as one undo step. Keyframe times are
// clip source time, so they survive trims.
import Foundation
import Testing
import KinemaCore
import KinemaEngine
@testable import KinemaUI

@MainActor @Suite(.serialized) struct KeyframeEditingTests {
    typealias F = Fixture

    @Test func stopwatchAddsAKeyframeAndClearsThemAll() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clip = fx.timeline.videoTracks[0].clips[1]   // starts at 30, source 0
        fx.session.program.seek(to: F.f(40))
        fx.commands.toggleAnimation(.opacity, clips: [clip.id])
        var value = try #require(fx.timeline.clip(clip.id)?.transform.opacity)
        #expect(value.keyframes.map(\.time) == [F.f(10)], "a keyframe at the playhead, in source time")
        #expect(fx.session.undoName == "Animate")
        // Setting the value at another time adds a keyframe there.
        fx.commands.setValue(.number(0.2), for: .opacity, clips: [clip.id], at: F.f(50))
        value = try #require(fx.timeline.clip(clip.id)?.transform.opacity)
        #expect(value.keyframes.count == 2 && value.value(at: F.f(20)) == .number(0.2))
        // Halfway between the two keyframes the value is halfway (linear).
        #expect(fx.commands.value(.opacity, of: clip.id, at: F.f(45)) == .number(0.6))
        // Off: keyframes go, the value at the playhead stays.
        fx.session.program.seek(to: F.f(45))
        fx.commands.toggleAnimation(.opacity, clips: [clip.id])
        value = try #require(fx.timeline.clip(clip.id)?.transform.opacity)
        #expect(!value.isAnimated && value.base == .number(0.6))
    }

    @Test func diamondTogglesAndNavigationFindsNeighbours() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clip = fx.timeline.videoTracks[0].clips[0]
        fx.session.program.seek(to: F.f(5))
        fx.commands.toggleAnimation(.position, clips: [clip.id])
        fx.session.program.seek(to: F.f(20))
        fx.commands.toggleKeyframe(.position, clips: [clip.id])
        #expect(fx.timeline.clip(clip.id)?.transform.position.keyframes.count == 2)
        #expect(fx.commands.hasKeyframeAtPlayhead(.position, of: clip.id))
        fx.session.program.seek(to: F.f(12))
        #expect(fx.commands.adjacentKeyframe(.position, of: clip.id, next: true) == F.f(20))
        #expect(fx.commands.adjacentKeyframe(.position, of: clip.id, next: false) == F.f(5))
        fx.commands.goToKeyframe(.position, of: clip.id, next: true)
        #expect(fx.session.program.currentTime == F.f(20))
        #expect(fx.commands.adjacentKeyframe(.position, of: clip.id, next: true) == nil)
        fx.commands.toggleKeyframe(.position, clips: [clip.id])
        #expect(fx.timeline.clip(clip.id)?.transform.position.keyframes.count == 1 && fx.session.undoName == "Remove Keyframe")
    }

    @Test func keyframesFollowThePictureThroughATrim() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clip = fx.timeline.videoTracks[0].clips[1]
        fx.session.program.seek(to: F.f(45))
        fx.commands.toggleAnimation(.rotation, clips: [clip.id])
        fx.session.editTimeline("Trim") { _ = $0.trim(clip.id, edge: .head, to: F.f(35), mode: .normal) }
        let trimmed = try #require(fx.timeline.clip(clip.id))
        // Still at source 15, which is still at timeline 45.
        #expect(trimmed.timelineTime(ofSourceTime: trimmed.transform.rotation.keyframes[0].time) == F.f(45))
    }

    @Test func movingInterpolationDeletingAndPasting() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clip = fx.timeline.videoTracks[0].clips[0]
        fx.session.editTimeline("Keys") { timeline in
            timeline.updateClip(clip.id) {
                $0.transform.opacity = AnimatedValue(.number(1), keyframes: [Keyframe(time: F.f(0), value: .number(0)), Keyframe(time: F.f(10), value: .number(1)),
                                                                            Keyframe(time: F.f(20), value: .number(0.5))])
            }
        }
        // Move the middle one 5 frames later: one undo step through an interactive change.
        let change = try #require(InteractiveChange(fx.session))
        change.update { SessionCommands.moveKeyframes([F.f(10)], of: .opacity, clip: clip.id, by: F.f(3), in: &$0) }
        change.update { SessionCommands.moveKeyframes([F.f(10)], of: .opacity, clip: clip.id, by: F.f(5), in: &$0) }
        change.commit("Move Keyframe")
        #expect(fx.timeline.clip(clip.id)?.transform.opacity.keyframes.map(\.time) == [F.f(0), F.f(15), F.f(20)])
        #expect(fx.session.undoName == "Move Keyframe")
        // Landing on another keyframe replaces it; nothing goes past the source's end.
        var timeline = fx.timeline
        SessionCommands.moveKeyframes([F.f(15)], of: .opacity, clip: clip.id, by: F.f(5), in: &timeline)
        #expect(timeline.clip(clip.id)?.transform.opacity.keyframes.map(\.time) == [F.f(0), F.f(20)])
        SessionCommands.moveKeyframes([F.f(20)], of: .opacity, clip: clip.id, by: F.f(500), in: &timeline)
        #expect(timeline.clip(clip.id)?.transform.opacity.keyframes.last?.time == F.f(30))
        // Interpolation.
        fx.commands.setInterpolation(.hold, keyframes: [F.f(0)], of: .opacity, clip: clip.id)
        #expect(fx.commands.value(.opacity, of: clip.id, at: F.f(7)) == .number(0))
        // Copy two, paste at the playhead (keeping their spacing).
        let clipboard = KinemaClipboard()
        fx.commands.copyKeyframes([F.f(15), F.f(20)], of: .opacity, clip: clip.id, to: clipboard)
        #expect(clipboard.keyframes?.map(\.time) == [.zero, F.f(5)])
        fx.session.program.seek(to: F.f(2))
        fx.commands.pasteKeyframes(on: .opacity, clip: clip.id, from: clipboard)
        #expect(fx.timeline.clip(clip.id)?.transform.opacity.keyframes.map(\.time) == [F.f(0), F.f(2), F.f(7), F.f(15), F.f(20)])
        fx.commands.deleteKeyframes([F.f(2), F.f(7)], of: .opacity, clip: clip.id)
        #expect(fx.timeline.clip(clip.id)?.transform.opacity.keyframes.count == 3 && fx.session.undoName == "Delete Keyframes")
    }

    @Test func interactiveChangeIsOneStepAndCancelRestores() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let clip = fx.timeline.videoTracks[0].clips[0]
        let before = fx.session.undoName
        let change = try #require(InteractiveChange(fx.session))
        for step in 1...20 {
            change.update { SessionCommands.apply(.number(Double(step) / 40), for: .opacity, clips: [clip.id], at: .zero, in: &$0) }
        }
        #expect(fx.timeline.clip(clip.id)?.transform.opacity.base == .number(0.5), "the preview shows")
        #expect(fx.session.undoName == before, "a drag in progress records nothing")
        change.commit("Opacity")
        #expect(fx.session.undoName == "Opacity")
        fx.session.undo()
        #expect(fx.timeline.clip(clip.id)?.transform.opacity.base == .number(1))
        let cancelled = try #require(InteractiveChange(fx.session))
        cancelled.update { SessionCommands.apply(.number(0), for: .opacity, clips: [clip.id], at: .zero, in: &$0) }
        cancelled.cancel()
        #expect(fx.timeline.clip(clip.id)?.transform.opacity.base == .number(1))
        // A drag that never moved records nothing.
        let still = try #require(InteractiveChange(fx.session))
        still.commit("Nothing")
        #expect(fx.session.undoName != "Nothing")
    }

    @Test func effectParametersAndEffectCommands() async throws {
        let fx = try await F.make()
        defer { fx.cleanUp() }
        let invert = try #require(EffectCatalog.descriptor(for: "stylize.invert"))
        let video = fx.timeline.videoTracks[0].clips[0]
        let audio = fx.timeline.audioTracks[0].clips[0]
        fx.session.selectedClipIDs = [video.id, audio.id]
        // A video effect goes on video clips only.
        #expect(fx.commands.applyEffect(invert) == 1)
        let instance = try #require(fx.timeline.clip(video.id)?.effects.first)
        #expect(fx.timeline.clip(audio.id)?.effects.isEmpty == true)
        let target = ParamTarget.effect(instance: instance.id, parameter: "amount")
        #expect(fx.commands.value(target, of: video.id) == .number(100))
        fx.commands.setValue(.number(25), for: target, clips: [video.id])
        #expect(fx.commands.value(target, of: video.id) == .number(25))
        fx.commands.setEffectEnabled(instance.id, on: video.id, false)
        #expect(fx.timeline.clip(video.id)?.effects.first?.isEnabled == false)
        fx.commands.resetEffect(instance.id, on: video.id)
        #expect(fx.commands.value(target, of: video.id) == .number(100))
        fx.commands.applyEffect(invert, to: [video.id])
        let second = try #require(fx.timeline.clip(video.id)?.effects.last)
        fx.commands.moveEffect(second.id, on: video.id, to: 0)
        #expect(fx.timeline.clip(video.id)?.effects.first?.id == second.id)
        fx.commands.removeEffect(second.id, from: video.id)
        #expect(fx.timeline.clip(video.id)?.effects.map(\.id) == [instance.id])
        // Presets keep values and apply as new instances.
        let library = EffectLibrary(defaults: UserDefaults(suiteName: "kinema.tests.\(UUID().uuidString)")!)
        var tuned = instance
        tuned.params["amount"] = .number(40)
        let preset = library.savePreset(named: "Soft", from: tuned)
        #expect(library.presets.count == 1 && preset.effect.id != tuned.id)
        let other = fx.timeline.videoTracks[0].clips[1]
        #expect(fx.commands.applyPreset(preset, to: [other.id]) == 1)
        #expect(fx.timeline.clip(other.id)?.effects.first?.params["amount"] == .number(40))
        library.toggleFavorite(invert.id)
        #expect(library.isFavorite(invert.id))
        // Reset Motion puts every motion value back.
        fx.session.editTimeline("Move") { $0.updateClip(video.id) { $0.transform.position = .point(0.1, 0.1) } }
        fx.commands.resetBuiltIn(ParamTarget.motion, on: [video.id])
        #expect(fx.timeline.clip(video.id)?.transform.position == .point(0.5, 0.5))
        // An effect missing from the catalog reads its stored value; a missing parameter reads the default.
        #expect(fx.timeline.clip(video.id)?.animatedValue(.effect(instance: UUID(), parameter: "x")) == nil)
    }

    @Test func groupedCatalogSearch() {
        struct Item { var name: String; var category: String }
        let items = [Item(name: "Gaussian Blur", category: "Blur"), Item(name: "Sharpen", category: "Blur"), Item(name: "Lumetri", category: "Color")]
        let all = EffectCatalog.grouped(items, search: "", name: \.name, category: \.category)
        #expect(all.map(\.0) == ["Blur", "Color"] && all[0].1.map(\.name) == ["Gaussian Blur", "Sharpen"])
        let found = EffectCatalog.grouped(items, search: "blur", name: \.name, category: \.category)
        #expect(found.count == 1 && found[0].1.count == 2, "matches the category too")
        #expect(EffectCatalog.grouped(items, search: "lumé", name: \.name, category: \.category).first?.1.first?.name == "Lumetri")
        #expect(EffectCatalog.grouped(items, search: "zzz", name: \.name, category: \.category).isEmpty)
    }
}
