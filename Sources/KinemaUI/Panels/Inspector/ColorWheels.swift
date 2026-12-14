// OWNER: App workstream (A1). Colour wheels for an effect's lift, gamma, gain and offset colours (the
// Color Wheels stage of the primary grade): a disc per range with a puck you drag toward a hue — the
// distance is how strong — and double-click to put back to neutral. The puck moves only the colour's
// chroma; its brightness stays (the "… Master" sliders below set that). Drags preview and record one undo
// step; animated values get a keyframe at the playhead, as every other inspector control.
import AppKit
import KinemaCore
import SwiftUI

/// The mapping between a puck position and a colour parameter (pure, for tests).
nonisolated public enum ColorWheelMath {
    /// How far the colour moves from neutral at the rim, per channel.
    public static let reach = 0.25
    /// Unit vectors spanning the plane perpendicular to grey (1, 1, 1): toward red, and toward green-minus-blue.
    static let u = (2 / 6.0.squareRoot(), -1 / 6.0.squareRoot(), -1 / 6.0.squareRoot())
    static let v = (0.0, 1 / 2.0.squareRoot(), -1 / 2.0.squareRoot())

    /// The puck for `color`: x right, y up, within the unit disc. Red is at 0°, green at 120°, blue at 240°.
    public static func puck(for color: RGBAColor) -> CGPoint {
        let mean = (color.red + color.green + color.blue) / 3
        let (r, g, b) = (color.red - mean, color.green - mean, color.blue - mean)
        let x = (r * u.0 + g * u.1 + b * u.2) / reach
        let y = (r * v.0 + g * v.1 + b * v.2) / reach
        let length = (x * x + y * y).squareRoot()
        return length > 1 ? CGPoint(x: x / length, y: y / length) : CGPoint(x: x, y: y)
    }

    /// `color` with its chroma set by `puck` (clamped to the disc) and its brightness and alpha kept.
    public static func color(_ color: RGBAColor, withPuck puck: CGPoint) -> RGBAColor {
        var p = puck
        let length = (p.x * p.x + p.y * p.y).squareRoot()
        if length > 1 { p = CGPoint(x: p.x / length, y: p.y / length) }
        let mean = (color.red + color.green + color.blue) / 3
        let x = p.x * reach, y = p.y * reach
        return RGBAColor(red: mean + x * u.0 + y * v.0, green: mean + x * u.1 + y * v.1, blue: mean + x * u.2 + y * v.2, alpha: color.alpha)
    }

    /// The parameters of `descriptor` the wheels draw (colour parameters named lift, gamma, gain, offset), in that order.
    public static func wheelParameters(_ descriptor: EffectDescriptor) -> [ParameterSpec] {
        ["lift", "gamma", "gain", "offset"].compactMap { id in descriptor.parameters.first { $0.id == id && $0.kind == .color } }
    }
}

/// A row of colour wheels for an effect's wheel parameters.
struct ColorWheelsRow: View {
    let specs: [ParameterSpec]
    let effect: EffectInstance
    let clip: Clip
    let time: MediaTime
    let editor: ParamEditor
    var observer: SessionObserver?

    var body: some View {
        HStack(alignment: .top, spacing: Theme.space2) {
            ForEach(specs, id: \.id) { spec in
                let target = ParamTarget.effect(instance: effect.id, parameter: spec.id)
                // Through the parameter's cell, so the wheels follow their values without re-rendering the inspector.
                let animated = observer.map { $0.inspector.cell(for: clip, target: target).animated } ?? clip.animatedValue(target)
                let timing = observer.map { $0.inspector.cell(for: clip, target: target).timing } ?? ClipTiming(clip)
                let value = animated?.value(at: timing.sourceTime(at: time)).color ?? spec.defaultValue.color ?? RGBAColor(red: 0.5, green: 0.5, blue: 0.5)
                ColorWheel(title: spec.name, color: value, neutral: spec.defaultValue.color ?? RGBAColor(red: 0.5, green: 0.5, blue: 0.5)) { color, phase in
                    let ids: Set<UUID> = [clip.id], at = editor.session.program.currentTime
                    switch phase {
                    case .begin: editor.begin("\(spec.name) Wheel")
                    case .change: editor.update { SessionCommands.apply(.color(color), for: target, clips: ids, at: at, in: &$0) }
                    case .end: editor.end()
                    case .set: editor.set("Reset \(spec.name)") { SessionCommands.apply(.color(color), for: target, clips: ids, at: at, in: &$0) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Theme.space2)
        .padding(.vertical, Theme.space2)
    }
}

/// One wheel: a hue disc, a puck, and its name under it.
struct ColorWheel: View {
    enum Phase { case begin, change, end, set }

    let title: String
    let color: RGBAColor
    let neutral: RGBAColor
    var onChange: (RGBAColor, Phase) -> Void
    @State private var dragging = false
    @State private var start: RGBAColor?

    private static let hues: [Color] = stride(from: 360.0, through: 0, by: -30).map { Color(hue: $0.truncatingRemainder(dividingBy: 360) / 360, saturation: 0.75, brightness: 0.85) }

    var body: some View {
        VStack(spacing: Theme.space1) {
            GeometryReader { proxy in
                let side = min(proxy.size.width, proxy.size.height)
                let radius = side / 2
                let puck = ColorWheelMath.puck(for: color)
                ZStack {
                    Circle().fill(AngularGradient(colors: Self.hues, center: .center))
                    Circle().fill(RadialGradient(colors: [Theme.surface, Theme.surface.opacity(0)], center: .center, startRadius: 0, endRadius: radius))
                    Circle().strokeBorder(Theme.line, lineWidth: 1)
                    Path { path in
                        path.move(to: CGPoint(x: radius - 4, y: radius)); path.addLine(to: CGPoint(x: radius + 4, y: radius))
                        path.move(to: CGPoint(x: radius, y: radius - 4)); path.addLine(to: CGPoint(x: radius, y: radius + 4))
                    }
                    .stroke(Theme.muted, lineWidth: 1)
                    Circle()
                        .strokeBorder(Theme.fg, lineWidth: 1.5)
                        .background(Circle().fill(Color(red: color.red, green: color.green, blue: color.blue)))
                        .frame(width: 11, height: 11)
                        .position(x: radius + puck.x * (radius - 6), y: radius - puck.y * (radius - 6))
                }
                .frame(width: side, height: side)
                .contentShape(Circle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    if !dragging { dragging = true; start = color; onChange(color, .begin) }
                    let p = CGPoint(x: (drag.location.x - radius) / (radius - 6), y: -(drag.location.y - radius) / (radius - 6))
                    onChange(ColorWheelMath.color(start ?? color, withPuck: p), .change)
                }.onEnded { _ in
                    dragging = false
                    start = nil
                    onChange(color, .end)
                })
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    onChange(ColorWheelMath.color(color, withPuck: ColorWheelMath.puck(for: neutral)), .set)
                })
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 76)
            Text(title).font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .help("\(title): drag toward a colour to tint that range; double-click to reset")
        .accessibilityElement()
        .accessibilityLabel("\(title) colour wheel")
        .accessibilityValue(String(format: "red %.2f, green %.2f, blue %.2f", color.red, color.green, color.blue))
        .accessibilityAdjustableAction { direction in
            // Keyboard: nudge toward warm (up) or cool (down) along the red axis.
            var puck = ColorWheelMath.puck(for: color)
            puck.x += direction == .increment ? 0.05 : -0.05
            onChange(ColorWheelMath.color(color, withPuck: puck), .set)
        }
    }
}
