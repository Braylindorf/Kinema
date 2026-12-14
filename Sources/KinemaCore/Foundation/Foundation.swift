// OWNER: lead (contract)
import Foundation

/// An error shown to people: one plain sentence saying what happened.
public struct KinemaError: Error, CustomStringConvertible, LocalizedError, Sendable, Hashable {
    public let description: String
    public init(_ description: String) { self.description = description }
    public var errorDescription: String? { description }
}

/// What a long-running job (import, conform, export, analysis) can report and ask.
public struct WorkContext: Sendable {
    /// Called with 0…1 as work proceeds, from any thread.
    public var progress: @Sendable (Double) -> Void
    public var isCancelled: @Sendable () -> Bool

    public init(progress: @escaping @Sendable (Double) -> Void = { _ in },
                isCancelled: @escaping @Sendable () -> Bool = { false }) {
        self.progress = progress
        self.isCancelled = isCancelled
    }

    /// Throws `CancellationError` when the person (or the enclosing task) cancelled. Call between blocks of work.
    public func checkCancelled() throws {
        if isCancelled() || Task.isCancelled { throw CancellationError() }
    }
}

/// Width and height in whole pixels.
public struct PixelSize: Hashable, Codable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public static let hd1080 = PixelSize(width: 1920, height: 1080)
    public static let uhd4K = PixelSize(width: 3840, height: 2160)

    public var aspectRatio: Double { height > 0 ? Double(width) / Double(height) : 1 }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    /// This size multiplied by `factor`, rounded to even numbers (video encoders and 4:2:0 need even sizes).
    public func scaled(by factor: Double) -> PixelSize {
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        return PixelSize(width: even(Double(width) * factor), height: even(Double(height) * factor))
    }
}

/// A straight-alpha (not premultiplied) color with components in 0…1, in the timeline's working space
/// (Rec. 709 primaries, gamma-encoded). See AGENTS.md "Picture conventions".
public struct RGBAColor: Hashable, Codable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public static let black = RGBAColor(red: 0, green: 0, blue: 0)
    public static let white = RGBAColor(red: 1, green: 1, blue: 1)
    public static let clear = RGBAColor(red: 0, green: 0, blue: 0, alpha: 0)
}

/// The label colors a clip, an asset or a marker can carry. The UI maps each to a theme color.
public enum LabelColor: String, Codable, CaseIterable, Sendable {
    case violet, iris, caribbean, lavender, cerulean, forest, rose, mango, purple, blue, teal, magenta, tan, green, brown, yellow
}

/// Undo and redo over a value type. The model is made of copy-on-write values, so keeping a whole earlier
/// state costs only what changed.
public struct History<State: Sendable>: Sendable {
    public struct Entry: Sendable {
        public var name: String
        public var state: State
    }

    public private(set) var current: State
    /// Earlier states, oldest first. Each entry's name is the action that was performed *on* that state.
    public private(set) var undoStack: [Entry] = []
    public private(set) var redoStack: [Entry] = []
    /// How many undo steps are kept. A step shares every track it didn't change with its neighbours,
    /// but an edit that shifts every track of a very large sequence keeps a whole copy of it (about
    /// 2 MB for 2,000 clips), so the default is bounded for that worst case (about 400 MB).
    public var limit: Int

    public init(_ initial: State, limit: Int = 200) {
        current = initial
        self.limit = limit
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    /// The name of the action Undo would revert ("Ripple Delete"), for the Edit menu.
    public var undoName: String? { undoStack.last?.name }
    public var redoName: String? { redoStack.last?.name }

    /// Records `newState` as the result of the action `name`. Clears redo.
    public mutating func commit(_ name: String, _ newState: State) {
        undoStack.append(Entry(name: name, state: current))
        if undoStack.count > limit { undoStack.removeFirst(undoStack.count - limit) }
        redoStack.removeAll()
        current = newState
    }

    /// Replaces the current state without an undo step (loading, or state that isn't an edit).
    public mutating func replaceCurrent(_ state: State) { current = state }

    @discardableResult
    public mutating func undo() -> Bool {
        guard let entry = undoStack.popLast() else { return false }
        redoStack.append(Entry(name: entry.name, state: current))
        current = entry.state
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        guard let entry = redoStack.popLast() else { return false }
        undoStack.append(Entry(name: entry.name, state: current))
        current = entry.state
        return true
    }
}

// MARK: - Forward-compatible decoding (Core workstream; see LenientDecoding.swift)

extension RGBAColor {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(red: try c.value(.red, or: 0), green: try c.value(.green, or: 0), blue: try c.value(.blue, or: 0),
                  alpha: try c.value(.alpha, or: 1))
    }
}
