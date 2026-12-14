// OWNER: App workstream (W7). Tokens the workspace adds to the lead's Theme, in its style: sizes of the
// panel chrome, and the AppKit-drawn data colours the monitors use. Nothing here changes an existing token.
import AppKit
import SwiftUI

extension Theme {
    // MARK: Size
    /// A panel's title row (tabs, title, the panel's few controls).
    public static let panelHeaderHeight: CGFloat = 32
    /// A monitor's readout row and its scrub bar.
    public static let monitorInfoHeight: CGFloat = 28
    public static let scrubBarHeight: CGFloat = 24
    /// The inspector's narrowest: every parameter row (name, slider, value, keyframe buttons) fits.
    public static let inspectorMinWidth: CGFloat = 290
    /// The name column of the inspector's parameter rows.
    public static let inspectorLabelWidth: CGFloat = 104
    /// The project panel's icon-view tiles.
    public static let tileWidth: CGFloat = 148
    /// A keyframe lane under an animated parameter.
    public static let keyframeLaneHeight: CGFloat = 20
    /// Small icons inside dense rows.
    public static let iconSmall: CGFloat = 12
    public static let iconMedium: CGFloat = 14

    // MARK: Type
    /// Numbers people drag or type (the inspector's values, timecode fields).
    public static let textValue = Font.system(size: 12).monospacedDigit()
    public static let textValueBold = Font.system(size: 12, weight: .medium).monospacedDigit()
    /// The monitor's position readout (smaller than the transport's large readout, to fit two monitors).
    public static let textMonitorReadout = Font.system(size: 15, weight: .medium).monospacedDigit()

    // MARK: Color
    /// Values that can be scrubbed (Premiere's blue numbers): the accent, as it reads on both themes.
    public static let scrubValue = accent
    /// Field and well backgrounds inside a panel.
    public static let field = stage

    // MARK: AppKit
    public static let nsMonitorReadoutFont = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
    public static let nsSmallDataFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    public static let nsBodyFont = NSFont.systemFont(ofSize: 13)

    public enum MonitorNS {
        /// The In-to-Out span on a scrub bar.
        public static let markedRange = Theme.NS.dynamic(light: 0xC9D6F0, dark: 0x2A3A57)
        /// The bounding box and handles of the selected clip in the program monitor.
        public static let handle = Theme.NS.dynamic(light: 0x2F63C7, dark: 0x6EA2F2)
        public static let handleFill = Theme.NS.dynamic(light: 0xFFFFFF, dark: 0x101010)
        /// Safe margins over the picture: a light line that reads on any picture, with a dark halo.
        public static let safeMargin = NSColor(white: 1, alpha: 0.55)
        public static let safeMarginHalo = NSColor(white: 0, alpha: 0.35)
        /// The scrub bar's track.
        public static let track = Theme.NS.dynamic(light: 0xE2E2E2, dark: 0x2A2A2A)
    }
}
