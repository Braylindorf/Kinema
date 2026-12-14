// OWNER: Timeline workstream. Timeline tokens, in the style of `Theme.swift` (which is a lead contract, so
// they live here). Sizes are points; colors are dynamic and resolve per appearance.
import AppKit
import KinemaCore

extension Theme {
    /// Sizes of the timeline panel's parts.
    public enum Timeline {
        /// The vertical tools palette at the panel's left edge.
        public static let toolsWidth: CGFloat = 36
        /// Track headers (name and switches).
        public static let headerWidth: CGFloat = 188
        /// The time ruler above the tracks.
        public static let rulerHeight: CGFloat = 32
        /// The zoom and scroll bar under the tracks.
        public static let zoomBarHeight: CGFloat = 16
        /// The audio meters at the right edge.
        public static let metersWidth: CGFloat = 44
        /// The bar between the video and the audio tracks.
        public static let dividerHeight: CGFloat = 6
        /// The strip at the top of a clip that holds its name.
        public static let clipNameHeight: CGFloat = 16
        /// How near (points) the pointer must be to an edge, a handle or a snap point.
        public static let edgeTolerance: CGFloat = 6
        public static let snapDistance: CGFloat = 8
        public static let dragThreshold: CGFloat = 3
        /// Track height presets (small, medium, large) and limits.
        public static let trackHeightSmall: CGFloat = 32
        public static let trackHeightMedium: CGFloat = 56
        public static let trackHeightLarge: CGFloat = 104
        public static let trackHeightMin: CGFloat = 24
        public static let trackHeightMax: CGFloat = 240
        /// Clip corner radius and the fade / keyframe handle size.
        public static let clipRadius: CGFloat = 3
        public static let handleSize: CGFloat = 7
        /// A rasterized thumbnail cell (pixels). Filmstrip tiles are drawn at this aspect.
        public static let thumbnailCell = (width: 192, height: 108)
    }
}

extension Theme.NS {
    // Timeline data colors (AGENTS.md: clips, waveforms and meters are data, not chrome).
    /// The video group's lanes are a shade apart from the audio group's, so the two read as groups.
    static let laneVideo = dynamic(light: 0xF4F4F4, dark: 0x1C1C1C)
    static let laneAudio = dynamic(light: 0xEFEFEF, dark: 0x191919)
    /// Selected clips are outlined in this.
    static let clipSelected = dynamic(light: 0x111111, dark: 0xFFFFFF)
    /// Media offline.
    static let clipOffline = dynamic(light: 0xC8302C, dark: 0xA3302B)
    /// Volume / opacity rubber band and keyframes.
    static let rubberBand = dynamic(light: 0xA67C00, dark: 0xF4D35E)
    /// The snap line and the razor preview.
    static let snapLine = dynamic(light: 0x2F63C7, dark: 0x8FB8FF)
    /// In–Out range shading in the ruler and over the tracks.
    static let inOutShade = dynamic(light: 0x2F63C7, dark: 0x6EA2F2)
    /// Transitions on a cut.
    static let transitionFill = dynamic(light: 0xC9D3E6, dark: 0x5A6478)
    /// The selection marquee.
    static let marquee = dynamic(light: 0x2F63C7, dark: 0x6EA2F2)
    /// Meter clip indicator.
    static let meterClip = dynamic(light: 0xC8302C, dark: 0xF2766B)
}
