// OWNER: App workstream (P2). The round 3 interface pass: the Audio workspace's mixer, factory presets for
// audio effects, proxies in playback, the inspector's live AppKit controls (which follow their parameter
// without SwiftUI), and the inspector's selected-clip lookup.
import AppKit
import Foundation
import KinemaAudio
import KinemaCore
import KinemaEngine
import Observation
import Testing
@testable import KinemaUI

@MainActor @Suite(.serialized) struct MixerTests {
    @Test func stripsFollowTheAudioTracksAndEachDragIsOneUndoStep() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let observer = SessionObserver(session: fx.session)
        let mixer = MixerView(session: fx.session, observer: observer)
        mixer.frame = NSRect(x: 0, y: 0, width: 320, height: 360)
        mixer.layoutSubtreeIfNeeded()
        #expect(mixer.orderedStrips.count == fx.timeline.audioTracks.count)

        // A fader drag: one "Track Volume" step, undone in one.
        let strip = try #require(mixer.orderedStrips.first)
        strip.fader.onBegin()
        for value in [-2.0, -4.0, -6.0] {
            strip.fader.doubleValue = value
            strip.fader.sendAction(strip.fader.action, to: strip.fader.target)
        }
        strip.fader.onEnd()
        #expect(fx.timeline.audioTracks[0].volume == -6)
        #expect(fx.session.undoName == "Track Volume")
        fx.session.undo()
        #expect(fx.timeline.audioTracks[0].volume == 0)

        // Scrubbing the value and typing it.
        strip.value.onBegin()
        strip.value.onScrub(.number(0), -35, false, false)
        strip.value.onEnd()
        #expect(abs(fx.timeline.audioTracks[0].volume - -3.5) < 1e-9)
        strip.value.onType("-12 dB", .number(0))
        #expect(fx.timeline.audioTracks[0].volume == -12)

        // Pan, mute and solo.
        strip.pan.onType("L 25", .number(0))
        #expect(fx.timeline.audioTracks[0].pan == -0.25)
        strip.mute.performClick(nil)
        #expect(!fx.timeline.audioTracks[0].isEnabled && fx.session.undoName == "Mute Track")
        strip.solo.performClick(nil)
        #expect(fx.timeline.audioTracks[0].isSolo)

        // The strip shows what the model says after an undo (through the observer's listener).
        fx.session.undo()
        await SessionObserverTests.hop()
        #expect(!strip.solo.isOn && strip.mute.isOn)
    }

    @Test func panReadsAndWritesLikeAMixingDesk() {
        #expect(MixerStrip.panText(0) == "C" && MixerStrip.panText(-0.25) == "L 25" && MixerStrip.panText(0.4) == "R 40")
        #expect(MixerStrip.pan(from: "c") == 0 && MixerStrip.pan(from: "r40") == 0.4 && MixerStrip.pan(from: "-50") == -0.5)
        #expect(MixerStrip.pan(from: "L 250") == -1 && MixerStrip.pan(from: "left") == nil)
    }
}

@MainActor @Suite(.serialized) struct InterfacePassTests {
    @Test func factoryPresetsApplyAsOneStep() async throws {
        let fx = try await Fixture.make(movies: 1)
        defer { fx.cleanUp() }
        let clip = try #require(fx.timeline.audioTracks[0].clips.first)
        let descriptor = try #require(EffectCatalog.descriptor(for: "audio.compressor"))
        let instance = descriptor.makeInstance()
        fx.session.editTimeline("Add") { $0.updateClip(clip.id) { $0.effects.append(instance) } }
        let preset = try #require(AudioEffects.presets(for: "audio.compressor").first)
        fx.commands.applyFactoryPreset(preset, to: instance.id, on: clip.id)
        let params = try #require(fx.timeline.clip(clip.id)?.effects.first?.params)
        #expect(params["ratio"]?.base == .number(2) && params["threshold"]?.base == .number(-20))
        #expect(fx.session.undoName == "Apply “\(preset.name)”")
    }

    @Test func proxiesAreUsedInPlaybackUnlessTurnedOff() async throws {
        let defaults = try #require(UserDefaults(suiteName: "kinema.tests.\(UUID())"))
        let settings = AppSettings(defaults: defaults)
        #expect(settings.usesProxies)
        let services = try EngineServices()
        settings.applyCaches(to: services.media)
        #expect(services.media.useProxies)
        settings.usesProxies = false
        settings.applyCaches(to: services.media)
        #expect(!services.media.useProxies)
        #expect(!AppSettings(defaults: defaults).usesProxies, "remembered")
    }

    /// The live controls follow their cell from AppKit: a change reaches them on the next turn, and they
    /// are never read inside a SwiftUI update.
    @Test func cellFollowerHearsEveryChange() async throws {
        let cell = ParamCell(animated: AnimatedValue(.number(1)), timing: ClipTiming(Clip(name: "c", content: .adjustment, start: .zero,
                                                                                             duration: MediaTime(seconds: 1))))
        let follower = CellFollower()
        var heard = 0
        follower.changed = { heard += 1 }
        follower.follow(cell)
        await SessionObserverTests.hop()
        let armed = heard
        cell.animated = AnimatedValue(.number(0.5))
        await SessionObserverTests.hop()
        #expect(heard == armed + 1)
        cell.animated = AnimatedValue(.number(0.25))
        await SessionObserverTests.hop()
        #expect(heard == armed + 2)
        // Keyframes are what the row's structure follows; the value alone doesn't change them.
        #expect(!cell.isAnimated && cell.keyframeTimes.isEmpty)
        cell.animated = AnimatedValue(.number(0.25), keyframes: [Keyframe(time: .zero, value: .number(0.25))])
        #expect(cell.isAnimated && cell.keyframeTimes == [.zero])
    }

    @Test func scrubNumberDragsClicksAndTypes() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
        let view = ScrubNumberView(frame: NSRect(x: 10, y: 10, width: 80, height: 20))
        window.contentView?.addSubview(view)
        view.text = "50.0"
        view.value = .number(50)
        var events: [String] = []
        view.onBegin = { events.append("begin") }
        view.onScrub = { base, distance, _, _ in events.append("scrub \(base.number ?? 0) \(Int(distance))") }
        view.onEnd = { events.append("end") }
        view.onType = { text, _ in events.append("type \(text)") }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: x, y: 10), to: nil), modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        view.mouseDown(with: mouse(.leftMouseDown, 20))
        view.mouseDragged(with: mouse(.leftMouseDragged, 21))   // under the threshold: nothing yet
        view.mouseDragged(with: mouse(.leftMouseDragged, 30))
        view.mouseDragged(with: mouse(.leftMouseDragged, 40))
        view.mouseUp(with: mouse(.leftMouseUp, 40))
        #expect(events == ["begin", "scrub 50.0 10", "scrub 50.0 20", "end"])
        #expect(view.intrinsicContentSize.height == 20)

        // A click without a drag opens the field for typing; Return commits.
        events = []
        view.mouseDown(with: mouse(.leftMouseDown, 20))
        view.mouseUp(with: mouse(.leftMouseUp, 20))
        let field = try #require(view.subviews.compactMap { $0 as? NSTextField }.first)
        field.stringValue = "75"
        if let editor = field.currentEditor() as? NSTextView {
            _ = view.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        } else {
            view.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        }
        #expect(events == ["type 75"])
        #expect(view.subviews.isEmpty)
    }

    /// The inspector finds its clips where it last saw them, and still finds them after they move.
    @Test func inspectorFollowsSelectedClipsThroughMoves() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let observer = SessionObserver(session: fx.session)
        let clip = fx.timeline.videoTracks[0].clips[0]
        fx.session.selectedClipIDs = fx.timeline.linkedClipIDs(clip.id)
        observer.refreshInspector()
        #expect(observer.inspector.videoClip?.id == clip.id && observer.inspector.audioClip != nil)
        // Past the other two clips: a different place in the track.
        fx.session.editTimeline("Move") { $0.move(fx.timeline.linkedClipIDs(clip.id), by: Fixture.f(120), mode: .overwrite) }
        observer.refreshInspector()
        // A clip that only moved in time catches up once the moves settle (a timeline drag shouldn't refresh it).
        let deadline = Date().addingTimeInterval(5)
        while observer.inspector.videoClip?.start != Fixture.f(120), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(observer.inspector.videoClip?.id == clip.id && observer.inspector.videoClip?.start == Fixture.f(120))
        #expect(fx.timeline.videoTracks[0].clips.last?.id == clip.id)
    }
}
