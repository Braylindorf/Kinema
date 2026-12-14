// OWNER: App workstream (W7). Parameters and keyframes as the inspector edits them. Every animatable value of
// a clip is addressed by a `ParamTarget`; keyframe times are clip source time (AGENTS.md "Time"), and these
// helpers convert from and to the timeline time the playhead and the keyframe lanes use.
import Foundation
import KinemaCore

/// One animatable value of a clip.
nonisolated public enum ParamTarget: Hashable, Sendable {
    case position, scale, rotation, anchor, opacity, cropLeft, cropTop, cropRight, cropBottom
    case volume, pan
    /// A parameter of one of the clip's effects.
    case effect(instance: UUID, parameter: String)

    /// The motion and opacity parameters, in the inspector's order.
    public static let motion: [ParamTarget] = [.position, .scale, .rotation, .anchor, .cropLeft, .cropTop, .cropRight, .cropBottom]
}

extension Clip {
    /// The value behind `target`, or nil when the clip doesn't have it (an effect it doesn't carry).
    public func animatedValue(_ target: ParamTarget) -> AnimatedValue? {
        switch target {
        case .position: transform.position
        case .scale: transform.scale
        case .rotation: transform.rotation
        case .anchor: transform.anchor
        case .opacity: transform.opacity
        case .cropLeft: transform.cropLeft
        case .cropTop: transform.cropTop
        case .cropRight: transform.cropRight
        case .cropBottom: transform.cropBottom
        case .volume: volume
        case .pan: pan
        case .effect(let instance, let parameter):
            effects.first { $0.id == instance }.flatMap { effect in
                effect.params[parameter] ?? descriptorDefault(effect.typeID, parameter).map { AnimatedValue($0) }
            }
        }
    }

    public mutating func setAnimatedValue(_ value: AnimatedValue, for target: ParamTarget) {
        switch target {
        case .position: transform.position = value
        case .scale: transform.scale = value
        case .rotation: transform.rotation = value
        case .anchor: transform.anchor = value
        case .opacity: transform.opacity = value
        case .cropLeft: transform.cropLeft = value
        case .cropTop: transform.cropTop = value
        case .cropRight: transform.cropRight = value
        case .cropBottom: transform.cropBottom = value
        case .volume: volume = value
        case .pan: pan = value
        case .effect(let instance, let parameter):
            guard let index = effects.firstIndex(where: { $0.id == instance }) else { return }
            effects[index].params[parameter] = value
        }
    }

    /// Changes the value behind `target` in place.
    public mutating func updateAnimatedValue(_ target: ParamTarget, _ body: (inout AnimatedValue) -> Void) {
        guard var value = animatedValue(target) else { return }
        body(&value)
        setAnimatedValue(value, for: target)
    }

    private func descriptorDefault(_ typeID: String, _ parameter: String) -> ParamValue? {
        EffectCatalog.descriptor(for: typeID)?.parameters.first { $0.id == parameter }?.defaultValue
    }
}

extension SessionCommands {
    /// The clip `id` on the active timeline.
    public func clip(_ id: UUID) -> Clip? { timeline?.clip(id) }

    /// The value of `target` on clip `id` at timeline time `time`.
    public func value(_ target: ParamTarget, of id: UUID, at time: MediaTime? = nil) -> ParamValue? {
        guard let clip = clip(id), let value = clip.animatedValue(target) else { return nil }
        return value.value(at: clip.sourceTime(at: time ?? playhead))
    }

    /// Sets `target` to `value` on each of `clipIDs` at timeline time `time`: a keyframe when the value is
    /// animated, otherwise the constant value. One undo step.
    public func setValue(_ value: ParamValue, for target: ParamTarget, clips clipIDs: Set<UUID>, at time: MediaTime? = nil, name: String = "Change Value") {
        let at = time ?? playhead
        session.editTimeline(name) { Self.apply(value, for: target, clips: clipIDs, at: at, in: &$0) }
    }

    /// The pure form of `setValue`, for drags that preview through interactive edits.
    public static func apply(_ value: ParamValue, for target: ParamTarget, clips clipIDs: Set<UUID>, at time: MediaTime, in timeline: inout Timeline) {
        for id in clipIDs {
            timeline.updateClip(id) { clip in
                let source = clip.sourceTime(at: time)
                clip.updateAnimatedValue(target) { $0.set(value, at: source) }
            }
        }
    }

    /// The stopwatch: animating adds a keyframe at the playhead holding the current value; turning it off
    /// removes every keyframe and keeps the value showing at the playhead.
    public func toggleAnimation(_ target: ParamTarget, clips clipIDs: Set<UUID>) {
        let time = playhead
        guard let first = clipIDs.first, let current = clip(first)?.animatedValue(target) else { return }
        let animate = !current.isAnimated
        session.editTimeline(animate ? "Animate" : "Stop Animating") { timeline in
            for id in clipIDs {
                timeline.updateClip(id) { clip in
                    let source = clip.sourceTime(at: time)
                    clip.updateAnimatedValue(target) { value in
                        let now = value.value(at: source)
                        if animate {
                            value.setKeyframe(Keyframe(time: source, value: now))
                        } else {
                            value.keyframes = []
                            value.base = now
                        }
                    }
                }
            }
        }
    }

    /// The diamond button: adds a keyframe at the playhead, or removes the one that is there.
    public func toggleKeyframe(_ target: ParamTarget, clips clipIDs: Set<UUID>) {
        let time = playhead
        guard let first = clipIDs.first, let clip = clip(first), let value = clip.animatedValue(target) else { return }
        let exists = value.keyframe(at: clip.sourceTime(at: time)) != nil
        session.editTimeline(exists ? "Remove Keyframe" : "Add Keyframe") { timeline in
            for id in clipIDs {
                timeline.updateClip(id) { clip in
                    let source = clip.sourceTime(at: time)
                    clip.updateAnimatedValue(target) { value in
                        if value.keyframe(at: source) != nil { value.removeKeyframe(at: source) }
                        else { value.setKeyframe(Keyframe(time: source, value: value.value(at: source))) }
                    }
                }
            }
        }
    }

    /// The timeline time of the keyframe before (or after) the playhead on `target` of clip `id`.
    public func adjacentKeyframe(_ target: ParamTarget, of id: UUID, next: Bool) -> MediaTime? {
        guard let clip = clip(id), let value = clip.animatedValue(target) else { return nil }
        let now = playhead
        let times = value.keyframes.map { clip.timelineTime(ofSourceTime: $0.time) }
        // A frame's worth of tolerance, so the keyframe the playhead sits on doesn't count.
        let rate = timeline?.frameRate ?? .fps30
        let frame = rate.frameIndex(at: now)
        return next ? times.filter { rate.frameIndex(at: $0) > frame }.min() : times.filter { rate.frameIndex(at: $0) < frame }.max()
    }

    public func goToKeyframe(_ target: ParamTarget, of id: UUID, next: Bool) {
        if let time = adjacentKeyframe(target, of: id, next: next) { session.program.seek(to: time) }
    }

    /// True when clip `id` has a keyframe on `target` at the playhead's frame.
    public func hasKeyframeAtPlayhead(_ target: ParamTarget, of id: UUID) -> Bool {
        guard let clip = clip(id), let value = clip.animatedValue(target) else { return false }
        return value.keyframe(at: clip.sourceTime(at: playhead)) != nil
    }

    /// Moves keyframes (by their source times) of one clip by a timeline-time `delta`, keeping them
    /// inside the source and never landing two on one time. Pure, for keyframe-lane drags.
    public static func moveKeyframes(_ times: Set<MediaTime>, of target: ParamTarget, clip id: UUID, by delta: MediaTime,
                                     in timeline: inout Timeline) {
        timeline.updateClip(id) { clip in
            let sourceDelta = delta.scaled(by: clip.isReversed ? -clip.speed : clip.speed)
            let range = clip.sourceLimit
            clip.updateAnimatedValue(target) { value in
                let moving = value.keyframes.filter { times.contains($0.time) }
                var staying = value.keyframes.filter { !times.contains($0.time) }
                for key in moving {
                    var moved = key
                    moved.time = key.time + sourceDelta
                    if let range { moved.time = min(max(moved.time, range.start), range.end) }
                    staying.removeAll { $0.time == moved.time }
                    staying.append(moved)
                }
                value.keyframes = staying.sorted { $0.time < $1.time }
            }
        }
    }

    public func setInterpolation(_ interpolation: Interpolation, keyframes times: Set<MediaTime>, of target: ParamTarget, clip id: UUID) {
        session.editTimeline("Keyframe Interpolation") { timeline in
            timeline.updateClip(id) { clip in
                clip.updateAnimatedValue(target) { value in
                    value.keyframes = value.keyframes.map { key in
                        var key = key
                        if times.contains(key.time) { key.interpolation = interpolation }
                        return key
                    }
                }
            }
        }
    }

    public func deleteKeyframes(_ times: Set<MediaTime>, of target: ParamTarget, clip id: UUID) {
        guard !times.isEmpty else { return }
        session.editTimeline(times.count == 1 ? "Delete Keyframe" : "Delete Keyframes") { timeline in
            timeline.updateClip(id) { clip in
                clip.updateAnimatedValue(target) { value in for time in times { value.removeKeyframe(at: time) } }
            }
        }
    }

    /// Copies keyframes, keeping their spacing, for pasting at another time or on another parameter.
    public func copyKeyframes(_ times: Set<MediaTime>, of target: ParamTarget, clip id: UUID, to clipboard: KinemaClipboard = .shared) {
        guard let value = clip(id)?.animatedValue(target) else { return }
        let picked = value.keyframes.filter { times.contains($0.time) }
        guard let first = picked.first?.time else { return }
        clipboard.keyframes = picked.map { Keyframe(time: $0.time - first, value: $0.value, interpolation: $0.interpolation) }
    }

    /// Pastes copied keyframes with the first at the playhead.
    public func pasteKeyframes(on target: ParamTarget, clip id: UUID, from clipboard: KinemaClipboard = .shared) {
        guard let keys = clipboard.keyframes, !keys.isEmpty else { return }
        let time = playhead
        session.editTimeline("Paste Keyframes") { timeline in
            timeline.updateClip(id) { clip in
                let base = clip.sourceTime(at: time)
                clip.updateAnimatedValue(target) { value in
                    for key in keys { value.setKeyframe(Keyframe(time: base + key.time, value: key.value, interpolation: key.interpolation)) }
                }
            }
        }
    }
}

/// A drag that changes a value continuously (a slider, a scrubby number, the viewer's handles): every
/// move previews through the session's interactive edit, and the drag records one undo step.
@MainActor
public final class InteractiveChange {
    private let session: EditorSession
    private let base: Timeline
    private var changed = false

    /// Starts the drag; nil when there's no timeline.
    public init?(_ session: EditorSession) {
        guard let base = session.beginInteractiveEdit() else { return nil }
        self.session = session
        self.base = base
    }

    /// Shows the result of applying `body` to the timeline as it was when the drag began.
    public func update(_ body: (inout Timeline) -> Void) {
        var timeline = base
        body(&timeline)
        changed = true
        session.previewInteractiveEdit(timeline)
    }

    public func commit(_ name: String) {
        if changed { session.commitInteractiveEdit(name) } else { session.cancelInteractiveEdit() }
    }

    public func cancel() { session.cancelInteractiveEdit() }
}
