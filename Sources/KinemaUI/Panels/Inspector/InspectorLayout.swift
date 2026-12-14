// OWNER: App workstream (A1). The inspector's name column narrows with the panel, so rows keep their
// layout down to the panel's minimum width: names truncate, numbers never wrap.
import SwiftUI

extension EnvironmentValues {
    /// The width of the inspector's name column (set by the inspector from its own width).
    @Entry var inspectorLabelWidth: CGFloat = Theme.inspectorLabelWidth
}

extension Theme {
    /// The name column for an inspector `width` points wide: a third of it, between 64 and the full width.
    static func inspectorLabelWidth(forPanelWidth width: CGFloat) -> CGFloat {
        min(max((width * 0.31).rounded(), 64), inspectorLabelWidth)
    }
}
