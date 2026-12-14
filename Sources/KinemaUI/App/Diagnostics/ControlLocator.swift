// OWNER: App workstream (A1). Where the inspector's value controls are in the window, so the self-test can
// press and drag them with real mouse events (SwiftUI controls have no AppKit view to aim at). Records only
// while the self-test runs; otherwise it does nothing.
import AppKit
import SwiftUI

@MainActor
final class ControlLocator {
    static let shared = ControlLocator()
    /// True while the self-test runs.
    static let isEnabled = ProcessInfo.processInfo.environment["KINEMA_SELFTEST"] != nil
    private var recorded: [String: CGRect] = [:]
    private var views: [String: WeakView] = [:]
    private struct WeakView { weak var view: NSView? }

    /// Each control's frame in its window's content view (top-left origin), by accessibility name: as last
    /// recorded for SwiftUI controls, and where it is now for AppKit ones.
    var frames: [String: CGRect] {
        var all = recorded
        for (name, entry) in views {
            guard let view = entry.view, let content = view.window?.contentView else { continue }
            let rect = view.convert(view.bounds, to: nil)
            all[name] = CGRect(x: rect.minX, y: content.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        }
        return all
    }

    func record(_ name: String, _ frame: CGRect) { recorded[name] = frame }

    /// Follows an AppKit control (no effect unless the self-test runs).
    func register(_ name: String, view: NSView) {
        guard Self.isEnabled, !name.isEmpty else { return }
        views[name] = WeakView(view: view)
    }
}

extension View {
    /// Records this control's frame for the self-test (no effect otherwise).
    @ViewBuilder func locatable(_ name: String) -> some View {
        if ControlLocator.isEnabled {
            onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { ControlLocator.shared.record(name, $0) }
        } else {
            self
        }
    }
}
