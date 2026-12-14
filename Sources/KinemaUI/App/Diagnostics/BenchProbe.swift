// OWNER: App workstream (A1, P2). Where the main thread's time goes during the bench: named sections add their
// thread CPU time while the bench runs (one Bool check otherwise). Sections may nest; `outermost` counts
// only the time spent in sections that weren't inside another, so the rest of the main thread's time
// (AppKit's and SwiftUI's own display cycle outside any panel, run-loop hops) is what's left over.
import Darwin

@MainActor
enum BenchProbe {
    static var isEnabled = false
    private(set) static var totals: [String: Double] = [:]
    /// Time inside sections not nested in another section.
    private(set) static var outermost: Double = 0
    private static var depth = 0

    static func reset() {
        totals = [:]
        outermost = 0
        depth = 0
    }

    /// Adds `body`'s time under `name` without counting it as attributed: for passes that contain the
    /// probed sections (the window's layout and display passes, the Core Animation commit), so the
    /// breakdown can say how much of each pass the panels' own sections explain.
    static func measurePass<T>(_ name: String, _ body: () -> T) -> T {
        guard isEnabled else { return body() }
        let start = Bench.threadCPU()
        defer { totals["pass: " + name, default: 0] += Bench.threadCPU() - start }
        return body()
    }

    static func measure<T>(_ name: String, _ body: () -> T) -> T {
        guard isEnabled else { return body() }
        let start = Bench.threadCPU()
        depth += 1
        defer {
            depth -= 1
            let spent = Bench.threadCPU() - start
            totals[name, default: 0] += spent
            if depth == 0 { outermost += spent }
        }
        return body()
    }
}
