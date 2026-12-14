// OWNER: lead (contract). Aurora design tokens for a native macOS pro tool, shared with Chroma and Spectra so
// the suite has one look. See AGENTS.md "Aurora on macOS". Views use these names, never literal values.
// Workstreams may add tokens (in this file's style) but don't change existing ones.
import AppKit
import KinemaCore
import SwiftUI

public enum Theme {
    // MARK: Color — neutral grays (no hue), one accent, status colors. Light and dark share names.
    /// Window background behind panels.
    public static let bg = Color(nsColor: NS.bg)
    /// Panel / card surface.
    public static let surface = Color(nsColor: NS.surface)
    /// Recessed area (wells, list backgrounds, the timeline).
    public static let stage = Color(nsColor: NS.stage)
    public static let line = Color(nsColor: NS.line)
    public static let lineStrong = Color(nsColor: NS.lineStrong)
    public static let fg = Color(nsColor: NS.fg)
    public static let muted = Color(nsColor: NS.muted)
    public static let accent = Color(nsColor: NS.accent)
    public static let onAccent = Color(nsColor: NS.onAccent)
    public static let danger = Color(nsColor: NS.danger)
    public static let ok = Color(nsColor: NS.ok)

    /// Hover / pressed tints derived from the foreground, so they follow both themes.
    public static let hoverTint = fg.opacity(0.06)
    public static let pressedTint = fg.opacity(0.12)
    public static let selectedTint = accent.opacity(0.18)

    // MARK: Type roles (macOS sizes; Aurora's 1.25 step ratio between roles).
    public static let textBody = Font.system(size: 13)
    public static let textLabel = Font.system(size: 11, weight: .medium)
    public static let textButton = Font.system(size: 12, weight: .medium)
    public static let textHeading = Font.system(size: 13, weight: .semibold)
    public static let textTitle = Font.system(size: 16, weight: .semibold)
    public static let textData = Font.system(size: 11, design: .monospaced)
    /// The transport's large position readout.
    public static let textReadout = Font.system(size: 20, weight: .medium).monospacedDigit()

    // MARK: Space (Aurora scale: 4 8 12 16 24 40 64)
    public static let space1: CGFloat = 4
    public static let space2: CGFloat = 8
    public static let space3: CGFloat = 12
    public static let space4: CGFloat = 16
    public static let space5: CGFloat = 24
    public static let space6: CGFloat = 40
    public static let space7: CGFloat = 64

    // MARK: Shape
    public static let radius: CGFloat = 8       // controls
    public static let radiusSmall: CGFloat = 4  // nested inside an 8pt container with 4pt padding
    public static let radiusBox: CGFloat = 12   // panels, sheets, popovers

    // MARK: Size
    /// Minimum pressable area. Aurora asks for 44; dense pro panels use macOS-standard 28pt rows
    /// with the hit area extended via `.contentShape` where neighbors allow (see AGENTS.md exception).
    public static let hitMin: CGFloat = 28
    public static let rowHeight: CGFloat = 28
    public static let sidebarWidth: CGFloat = 264
    /// Bars: panel headers and the transport.
    public static let barHeight: CGFloat = 40
    public static let statusHeight: CGFloat = 24

    // MARK: Motion (Aurora: ease-out cubic-bezier(0.2, 0, 0, 1); 120 / 200 / 300 ms)
    public static func ease(_ duration: Double = 0.2) -> Animation { .timingCurve(0.2, 0, 0, 1, duration: duration) }
    public static let dur1 = 0.12
    public static let dur2 = 0.2
    public static let dur3 = 0.3

    /// The same tokens as dynamic `NSColor`s, for AppKit views (rulers, meters, overview).
    public enum NS {
        public static let bg = dynamic(light: 0xF7F7F7, dark: 0x1B1B1B)
        public static let surface = dynamic(light: 0xFFFFFF, dark: 0x232323)
        public static let stage = dynamic(light: 0xF1F1F1, dark: 0x161616)
        public static let line = dynamic(light: 0xDFDFDF, dark: 0x2E2E2E)
        public static let lineStrong = dynamic(light: 0xC4C4C4, dark: 0x3D3D3D)
        public static let fg = dynamic(light: 0x1B1B1B, dark: 0xEEEEEE)
        public static let muted = dynamic(light: 0x636363, dark: 0x9E9E9E)
        public static let accent = dynamic(light: 0x2F63C7, dark: 0x6EA2F2)
        public static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x101010)
        public static let danger = dynamic(light: 0xC8302C, dark: 0xF2766B)
        public static let ok = dynamic(light: 0x1F7A4A, dark: 0x5FD08F)

        // Data colors (AGENTS.md: clips, waveforms and meters are data, not chrome).
        /// The stage behind the picture in a monitor.
        public static let viewerStage = dynamic(light: 0xDCDCDC, dark: 0x0E0E0E)
        /// The timeline's track area, and a track row on it.
        public static let timelineBackground = dynamic(light: 0xE9E9E9, dark: 0x141414)
        public static let trackLane = dynamic(light: 0xF4F4F4, dark: 0x1C1C1C)
        /// A video clip, an audio clip, and the waveform drawn inside an audio clip.
        public static let videoClip = dynamic(light: 0x5B7FD6, dark: 0x3F5FAE)
        public static let audioClip = dynamic(light: 0x3FA07A, dark: 0x2C7A5B)
        public static let clipText = dynamic(light: 0xFFFFFF, dark: 0xF2F2F2)
        public static let waveform = dynamic(light: 0x0F5C40, dark: 0x9BE5C3)
        public static let playhead = dynamic(light: 0x2F63C7, dark: 0x6EA2F2)
        /// Meter bars.
        public static let meter = dynamic(light: 0x13805A, dark: 0x4CCB93)
        public static let meterHot = dynamic(light: 0xC98A00, dark: 0xF0C24A)

        /// The sixteen clip, asset and marker label colors.
        public static func label(_ label: LabelColor) -> NSColor {
            switch label {
            case .violet: dynamic(light: 0x8A6BD6, dark: 0x7458B8)
            case .iris: dynamic(light: 0x5B7FD6, dark: 0x3F5FAE)
            case .caribbean: dynamic(light: 0x2FA6A0, dark: 0x23807B)
            case .lavender: dynamic(light: 0xB28BE0, dark: 0x8F6BBD)
            case .cerulean: dynamic(light: 0x3E9AD8, dark: 0x2C78AE)
            case .forest: dynamic(light: 0x3F8F5A, dark: 0x2F7046)
            case .rose: dynamic(light: 0xD86A8A, dark: 0xB04E6C)
            case .mango: dynamic(light: 0xE0913A, dark: 0xB8722A)
            case .purple: dynamic(light: 0x9A52C2, dark: 0x7A3E9E)
            case .blue: dynamic(light: 0x3F6FE0, dark: 0x2F55B5)
            case .teal: dynamic(light: 0x2E9E8A, dark: 0x237A6A)
            case .magenta: dynamic(light: 0xC850A8, dark: 0xA03C86)
            case .tan: dynamic(light: 0xB89868, dark: 0x94784E)
            case .green: dynamic(light: 0x3FA07A, dark: 0x2C7A5B)
            case .brown: dynamic(light: 0x9A6A48, dark: 0x7A5236)
            case .yellow: dynamic(light: 0xD8B030, dark: 0xB08C20)
            }
        }

        static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
            NSColor(name: nil) { appearance in
                let v = appearance.isDark ? dark : light
                return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                               blue: CGFloat(v & 0xFF) / 255, alpha: 1)
            }
        }
    }

    // MARK: Fonts for AppKit drawing
    public static let nsLabelFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    public static let nsDataFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    public static let nsReadoutFont = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .medium)
    public static let nsFieldFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
}

extension NSAppearance {
    var isDark: Bool {
        bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight]).map { [.darkAqua, .vibrantDark].contains($0) } ?? false
    }
}

extension NSColor {
    /// The color resolved for `appearance` as a CGColor (layers don't resolve dynamic colors themselves).
    func cgColor(in appearance: NSAppearance) -> CGColor {
        var result = cgColor
        appearance.performAsCurrentDrawingAppearance { result = self.cgColor }
        return result
    }
}

// MARK: - Button styles (ported from Chroma)

/// Labelled button: darkens and shrinks to 97% when pressed (Aurora "always" rule). Reduced motion drops the scale.
public struct KinemaButtonStyle: ButtonStyle {
    public enum Kind { case primary, secondary, ghost, destructive }
    var kind: Kind
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init(_ kind: Kind = .secondary) { self.kind = kind }

    public func makeBody(configuration: Configuration) -> some View {
        let fill: Color = switch kind {
        case .primary: Theme.accent
        case .destructive: Theme.danger
        case .secondary: Theme.surface
        case .ghost: .clear
        }
        let fg: Color = (kind == .primary || kind == .destructive) ? Theme.onAccent : Theme.fg
        return configuration.label
            .font(Theme.textButton)
            .foregroundStyle(isEnabled ? fg : Theme.muted)
            .padding(.horizontal, Theme.space3)
            .frame(minHeight: Theme.hitMin)
            .background(
                RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(isEnabled ? fill : Theme.stage)
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius).fill(Color.black.opacity(configuration.isPressed ? 0.14 : 0)))
            )
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(kind == .secondary ? Theme.lineStrong : .clear, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            .scaleEffect(configuration.isPressed && !reduceMotion && isEnabled ? 0.97 : 1)
            .animation(Theme.ease(Theme.dur1), value: configuration.isPressed)
    }
}

/// Icon-only button: shrinks to 90% when pressed; tints on hover/selection.
public struct KinemaIconButtonStyle: ButtonStyle {
    var isSelected: Bool
    var size: CGFloat
    var selectedColor: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    public init(isSelected: Bool = false, size: CGFloat = Theme.hitMin, selectedColor: Color = Theme.accent) {
        self.isSelected = isSelected
        self.size = size
        self.selectedColor = selectedColor
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? (isSelected ? selectedColor : Theme.fg) : Theme.muted.opacity(0.6))
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(isSelected ? Theme.selectedTint : (configuration.isPressed ? Theme.pressedTint : (hovering && isEnabled ? Theme.hoverTint : .clear)))
            )
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduceMotion && isEnabled ? 0.9 : 1)
            .animation(Theme.ease(Theme.dur1), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

/// Rows and tiles: tint on hover/press, never change size.
struct RowButtonStyle: ButtonStyle {
    var isSelected = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .fill(isSelected ? Theme.selectedTint
                          : configuration.isPressed && isEnabled ? Theme.pressedTint
                          : hovering && isEnabled ? Theme.hoverTint : .clear)
            )
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.6)
            .onHover { hovering = $0 }
    }
}

extension View {
    /// Disables the control and says why in its help tag (Aurora: disabled controls say why).
    func disabled(because reason: String?) -> some View {
        self.disabled(reason != nil).help(reason ?? "")
    }
}

/// A one-point separator line in the theme's line color.
struct HLine: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1) }
}

struct VLine: View {
    var body: some View { Rectangle().fill(Theme.line).frame(width: 1) }
}
