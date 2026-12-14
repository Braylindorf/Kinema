// OWNER: App workstream (P2). A hosting view that names its panel for the bench: the time AppKit spends in
// its layout pass (where SwiftUI re-evaluates the bodies that changed, then lays them out) and its display
// pass is added to the bench's per-panel breakdown. One Bool check when the bench isn't running.
import AppKit
import SwiftUI

final class ProbedHostingView<Content: View>: NSHostingView<Content> {
    /// The panel's name in the bench's breakdown ("inspector", "project panel").
    var probeName = "hosting view"

    private var isMeasuring = false

    /// Measures `body` once, however the passes nest.
    private func probe(_ body: () -> Void) {
        guard BenchProbe.isEnabled, !isMeasuring else { return body() }
        isMeasuring = true
        defer { isMeasuring = false }
        BenchProbe.measure(probeName + " (SwiftUI)", body)
    }

    override func layout() {
        probe { super.layout() }
    }

    override func updateConstraints() {
        probe { super.updateConstraints() }
    }

    override func viewWillDraw() {
        probe { super.viewWillDraw() }
    }

    override func display() {
        probe { super.display() }
    }
}

extension ProbedHostingView {
    convenience init(rootView: Content, probe: String) {
        self.init(rootView: rootView)
        probeName = probe
    }
}
