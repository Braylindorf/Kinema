import Foundation
import Testing
@testable import KinemaCore

/// SplitMix64: a small seeded generator, so a failing sequence can be replayed from its seed.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Random editing, as a person might do it: every operation on a random target with random amounts.
struct RandomEditor {
    var rng: SeededGenerator
    var log: [String] = []

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &rng) }
    mutating func bool() -> Bool { Bool.random(using: &rng) }
    mutating func frames(_ range: ClosedRange<Int>) -> MediaTime { F.t(int(range)) }

    mutating func randomClip(_ timeline: Timeline) -> Clip? { timeline.allClips.randomElement(using: &rng) }

    mutating func newClips(_ timeline: Timeline) -> [PlacedClip] {
        let start = int(0...600)
        let length = int(1...90)
        let limit = bool() ? int(length...length + 200) : nil
        let source = limit.map { int(0...($0 - length)) } ?? int(0...100)
        if bool() { return F.linkedPair("N\(int(0...999))", start, length, source: source, limit: limit, track: int(0...1)) }
        return [PlacedClip(F.clip("N\(int(0...999))", start, length, source: source, limit: limit),
                           on: bool() ? .video(int(0...2)) : .audio(int(0...2)))]
    }

    mutating func step(_ timeline: inout Timeline) {
        let choice = int(0...27)
        let clip = randomClip(timeline)
        let linked = bool()
        switch choice {
        case 0, 1:
            let mode: PlaceMode = bool() ? .insert : .overwrite
            log.append("place \(mode)")
            timeline.place(newClips(timeline), mode: mode)
        case 2:
            guard let clip else { return }
            log.append("remove")
            timeline.remove([clip.id], ripple: bool(), linked: linked)
        case 3:
            let start = int(0...500)
            log.append("removeRange")
            timeline.removeRange(TimeRange(start: F.t(start), duration: frames(1...60)), on: [.video(int(0...2)), .audio(int(0...2))], ripple: bool())
        case 4:
            log.append("split")
            if let clip, bool() { timeline.split(at: clip.start + MediaTime(ticks: clip.duration.ticks / 2), clipIDs: [clip.id], linked: linked) }
            else { timeline.split(at: frames(0...700)) }
        case 5, 6, 7:
            guard let clip else { return }
            let mode: TrimMode = [.normal, .ripple, .roll][int(0...2)]
            let edge: TrimEdge = bool() ? .head : .tail
            log.append("trim \(mode) \(edge)")
            timeline.trim(clip.id, edge: edge, to: (edge == .head ? clip.start : clip.end) + frames(-60...60), mode: mode, linked: linked)
        case 8:
            let points = (0..<int(2...4)).compactMap { _ in randomClip(timeline).map { EditPoint($0.id, bool() ? .head : .tail) } }
            let mode: TrimMode = [.normal, .ripple, .roll][int(0...2)]
            log.append("multi-trim \(mode)")
            timeline.trim(points, by: frames(-40...40), mode: mode, linked: linked)
        case 9:
            guard let clip else { return }
            log.append("slip")
            timeline.slip([clip.id], by: frames(-50...50), linked: linked)
        case 10:
            guard let clip else { return }
            log.append("slide")
            timeline.slide([clip.id], by: frames(-50...50), linked: linked)
        case 11, 12:
            guard let clip else { return }
            log.append("move")
            timeline.move([clip.id], by: frames(-100...100), videoTrackDelta: int(-1...1), audioTrackDelta: int(-1...1),
                          mode: bool() ? .insert : .overwrite, linked: linked)
        case 13:
            guard let clip else { return }
            log.append("rearrange")
            timeline.rearrange(timeline.selectionExpanded([clip.id]), to: frames(0...600))
        case 14, 15:
            guard let clip, let address = timeline.locate(clip.id)?.address else { return }
            log.append("transition")
            let alignment = TransitionAlignment.allCases[int(0...2)]
            timeline.addTransition(typeID: BuiltIn.crossDissolve, at: bool() ? clip.start : clip.end, on: address,
                                   duration: frames(1...40), alignment: alignment)
        case 16:
            guard let transition = timeline.videoTracks.flatMap(\.transitions).randomElement(using: &rng) else { return }
            log.append("transition edge")
            timeline.moveTransitionEdge(transition.id, edge: bool() ? .start : .end, to: transition.cut + frames(-30...30))
        case 17:
            guard let clip else { return }
            log.append("speed")
            timeline.setSpeed([clip.id], to: [0.5, 1.5, 2, 0.25][int(0...3)], reversed: bool() ? nil : bool(), ripple: bool(), linked: linked)
        case 18:
            guard let clip, timeline.locate(clip.id)?.address.kind == .video else { return }
            log.append("frame hold")
            if bool() { timeline.addFrameHold(clip.id, at: clip.start + MediaTime(ticks: clip.duration.ticks / 3)) }
            else { timeline.insertFrameHoldSegment(clip.id, at: clip.start, duration: frames(1...30)) }
        case 19:
            guard let clip, let board = timeline.copy(timeline.selectionExpanded([clip.id])) else { return }
            log.append("paste")
            timeline.paste(board, at: frames(0...600), mode: bool() ? .insert : .overwrite, addsMissingTracks: false)
        case 20:
            log.append("close gap")
            timeline.closeGap(at: frames(0...600), on: .video(int(0...2)))
        case 21:
            log.append("join")
            timeline.joinThroughEdits()
        case 22:
            guard let clip else { return }
            log.append("nudge")
            timeline.nudge([clip.id], frames: int(-5...5), videoTrackDelta: int(-1...1), linked: linked)
        case 23:
            guard let clip else { return }
            log.append("duplicate")
            timeline.duplicate([clip.id], to: frames(0...600), mode: bool() ? .insert : .overwrite)
        case 24:
            log.append("add edit")
            timeline.addEditToAllTracks(at: frames(0...600))
        case 25:
            let a = int(0...500)
            timeline.inPoint = F.t(a)
            timeline.outPoint = F.t(a + int(1...80))
            log.append("extract")
            timeline.extractInOut()
        case 26:
            guard let clip else { return }
            log.append("group/lock")
            if bool() { timeline.group(Set([clip.id, randomClip(timeline)!.id])) }
            else { timeline.mutateTrack(timeline.locate(clip.id)!.address) { $0.isLocked.toggle() } }
        default:
            guard let clip else { return }
            log.append("slip linked")
            timeline.slip([clip.id], by: frames(-10...10), linked: true)
        }
    }
}

@Suite struct PropertyTests {
    @Test(arguments: 0..<32)
    func randomEditsKeepTheTimelineValidAndUndoRestoresIt(seed: Int) {
        var editor = RandomEditor(rng: SeededGenerator(seed: UInt64(seed) &* 7919 &+ 17))
        var timeline = F.timeline()
        var history = History(timeline, limit: 1000)
        var states = [timeline]
        for step in 0..<300 {
            editor.step(&timeline)
            let issues = timeline.validate()
            if !issues.isEmpty {
                Issue.record("seed \(seed) step \(step) after \(editor.log.suffix(3)): \(issues.map(\.description))")
                return
            }
            history.commit(editor.log.last ?? "edit", timeline)
            states.append(timeline)
        }
        // The sequence really edited: most steps changed the timeline, and it still holds clips.
        let distinct = Set(states).count
        #expect(distinct > 60 && !timeline.allClips.isEmpty, "only \(distinct) distinct states, \(timeline.allClips.count) clips")
        // Undo walks back through every state exactly; redo walks forward again.
        for expected in states.reversed().dropFirst() {
            history.undo()
            #expect(history.current == expected)
        }
        #expect(!history.canUndo)
        while history.redo() {}
        #expect(history.current == timeline)
    }

    @Test func linkedEditsKeepPairsInSync() {
        // Only operations that act on linked partners together: every pair stays aligned.
        var rng = SeededGenerator(seed: 42)
        var timeline = F.timeline()
        var cursor = 0
        for index in 0..<30 {
            let length = Int.random(in: 10...60, using: &rng)
            timeline.place(F.linkedPair("P\(index)", cursor, length, source: 50, limit: 400), mode: .overwrite)
            cursor += length
        }
        for _ in 0..<400 {
            guard let video = timeline.videoTracks[0].clips.randomElement(using: &rng) else { break }
            let delta = F.t(Int.random(in: -20...20, using: &rng))
            let operation = Int.random(in: 0...6, using: &rng)
            switch operation {
            case 0: timeline.trim(video.id, edge: .tail, to: video.end + delta, mode: .ripple, linked: true)
            case 1: timeline.trim(video.id, edge: .head, to: video.start + delta, mode: .roll, linked: true)
            case 2: timeline.slip([video.id], by: delta, linked: true)
            case 3: timeline.slide([video.id], by: delta, linked: true)
            case 4: timeline.split(at: video.start + MediaTime(ticks: video.duration.ticks / 2), clipIDs: [video.id], linked: true)
            case 5: timeline.remove([video.id], ripple: true, linked: true)
            default: timeline.setSpeed([video.id], to: 1.5, ripple: true, linked: true)
            }
            expectValid(timeline)
            for clip in timeline.videoTracks[0].clips {
                let partners = timeline.audioTracks[0].clips.filter { $0.linkID == clip.linkID && clip.linkID != nil }
                guard let partner = partners.first, partners.count == 1 else {
                    Issue.record("clip \(clip.name) lost its sound")
                    return
                }
                guard partner.range == clip.range && partner.sourceStart == clip.sourceStart && partner.speed == clip.speed else {
                    Issue.record("operation \(operation) put \(clip.name) out of sync: \(clip.range) \(clip.sourceStart) vs \(partner.range) \(partner.sourceStart)")
                    return
                }
            }
        }
    }
}
