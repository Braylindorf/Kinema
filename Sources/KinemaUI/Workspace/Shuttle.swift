// OWNER: App workstream (W7). J/K/L shuttle as editors' hands expect it: each further L press doubles the
// forward speed (1×, 2×, 4×, 8×), J the same backwards, K stops; with K held, J and L step one frame.
import Foundation
import KinemaEngine

@MainActor
public final class Shuttle {
    public static let speeds: [Double] = [1, 2, 4, 8]
    /// True while K is held down (the key monitor sets it).
    public var isKHeld = false

    public init() {}

    /// The rate after pressing J (`forward` false) or L at `current` rate.
    public static func nextRate(after current: Double, forward: Bool) -> Double {
        let direction: Double = forward ? 1 : -1
        guard current != 0, (current > 0) == forward else { return direction }
        let magnitude = abs(current)
        let next = speeds.first { $0 > magnitude + 0.001 } ?? speeds.last!
        return direction * next
    }

    public func press(forward: Bool, on engine: PlaybackEngine) {
        if isKHeld {
            engine.step(frames: forward ? 1 : -1)
            return
        }
        engine.play(rate: Self.nextRate(after: engine.rate, forward: forward))
    }

    public func stop(_ engine: PlaybackEngine) { engine.pause() }
}
