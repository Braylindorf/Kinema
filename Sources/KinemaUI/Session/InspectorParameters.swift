// OWNER: App workstream (W7). The generic inspector model: for any `ParameterSpec` (every effect any
// workstream ships, and the built-in Motion, Opacity and Audio values described the same way) it says
// which control to draw, how a value reads as text, how typed text and scrubbing become a value, and
// where the value is clamped. The SwiftUI rows are thin views over this.
import Foundation
import KinemaCore

/// One row of the inspector.
nonisolated public struct InspectorParameter: Hashable, Sendable, Identifiable {
    public var target: ParamTarget
    public var spec: ParameterSpec
    /// Display units per stored unit: 100 shows a 0…1 value as a percentage. Points use `pointScale`.
    public var displayFactor: Double
    /// For points: what (1, 1) means on screen (the frame's or the source's pixel size).
    public var pointScale: CurvePoint

    public var id: ParamTarget { target }

    public init(target: ParamTarget, spec: ParameterSpec, displayFactor: Double = 1, pointScale: CurvePoint = CurvePoint(x: 1, y: 1)) {
        self.target = target
        self.spec = spec
        self.displayFactor = displayFactor
        self.pointScale = pointScale
    }

    // MARK: Built-in parameters

    /// Motion: position and anchor in pixels, scale in percent (unit points stored as 1 = 100%).
    public static func motion(frame: PixelSize, source: PixelSize) -> [InspectorParameter] {
        let framePx = CurvePoint(x: Double(frame.width), y: Double(frame.height))
        let sourcePx = CurvePoint(x: Double(source.width), y: Double(source.height))
        return [
            InspectorParameter(target: .position, spec: ParameterSpec(id: "position", name: "Position", kind: .point, defaultValue: .point(0.5, 0.5)),
                               pointScale: framePx),
            InspectorParameter(target: .scale, spec: .slider("scale", "Scale", min: 0, max: 10, default: 1, unit: "%"), displayFactor: 100),
            InspectorParameter(target: .rotation, spec: ParameterSpec(id: "rotation", name: "Rotation", kind: .angle, defaultValue: .number(0))),
            InspectorParameter(target: .anchor, spec: ParameterSpec(id: "anchor", name: "Anchor Point", kind: .point, defaultValue: .point(0.5, 0.5)),
                               pointScale: sourcePx),
            InspectorParameter(target: .cropLeft, spec: .slider("cropLeft", "Crop Left", min: 0, max: 1, default: 0, unit: "%", group: "Crop"), displayFactor: 100),
            InspectorParameter(target: .cropTop, spec: .slider("cropTop", "Crop Top", min: 0, max: 1, default: 0, unit: "%", group: "Crop"), displayFactor: 100),
            InspectorParameter(target: .cropRight, spec: .slider("cropRight", "Crop Right", min: 0, max: 1, default: 0, unit: "%", group: "Crop"), displayFactor: 100),
            InspectorParameter(target: .cropBottom, spec: .slider("cropBottom", "Crop Bottom", min: 0, max: 1, default: 0, unit: "%", group: "Crop"), displayFactor: 100),
        ]
    }

    public static let opacity = InspectorParameter(target: .opacity, spec: .slider("opacity", "Opacity", min: 0, max: 1, default: 1, unit: "%"),
                                                   displayFactor: 100)
    public static let volume = InspectorParameter(target: .volume, spec: .slider("volume", "Volume", min: -60, max: 15, default: 0, unit: "dB"))
    public static let pan = InspectorParameter(target: .pan, spec: .slider("pan", "Pan", min: -1, max: 1, default: 0, unit: ""), displayFactor: 100)

    /// An effect's parameters, in the descriptor's order.
    public static func effect(_ instance: EffectInstance, descriptor: EffectDescriptor, frame: PixelSize) -> [InspectorParameter] {
        descriptor.parameters.map { spec in
            InspectorParameter(target: .effect(instance: instance.id, parameter: spec.id), spec: spec,
                               pointScale: CurvePoint(x: Double(frame.width), y: Double(frame.height)))
        }
    }

    // MARK: Controls

    public enum Control: Hashable, Sendable {
        case slider, angle, point, color, toggle, choice, text, curve, file
    }

    public var control: Control {
        switch spec.kind {
        case .slider: .slider
        case .angle: .angle
        case .point: .point
        case .color: .color
        case .toggle: .toggle
        case .choice: .choice
        case .text: .text
        case .curve: .curve
        case .file: .file
        }
    }

    /// Whether the stopwatch shows: animatable kinds the spec doesn't forbid.
    public var canAnimate: Bool {
        guard spec.isAnimatable else { return false }
        switch spec.kind {
        case .choice, .file, .text: return false
        default: return true
        }
    }

    public var unit: String {
        switch spec.kind {
        case .slider(_, _, let unit): unit
        case .angle: "°"
        default: ""
        }
    }

    /// The slider's ends in stored units.
    public var range: ClosedRange<Double>? {
        if case .slider(let lo, let hi, _) = spec.kind { return min(lo, hi)...max(lo, hi) }
        return nil
    }

    // MARK: Text

    /// A number as the field shows it (in display units, without the unit).
    public func format(number value: Double) -> String {
        let shown = value * displayFactor
        let span = range.map { ($0.upperBound - $0.lowerBound) * displayFactor } ?? 360
        let decimals = span >= 10 ? 1 : 2
        let text = String(format: "%.\(decimals)f", shown)
        return text == "-0.0" || text == "-0.00" ? String(text.dropFirst()) : text
    }

    /// The value as a line of text: what the field shows and what copy puts on the pasteboard.
    public func format(_ value: ParamValue) -> String {
        switch (spec.kind, value) {
        case (.slider, .number(let v)), (.angle, .number(let v)):
            return format(number: v)
        case (.point, .point(let x, let y)):
            return "\(Self.trim(x * pointScale.x)), \(Self.trim(y * pointScale.y))"
        case (.color, .color(let c)):
            return Self.hex(c)
        case (.toggle, .bool(let b)):
            return b ? "On" : "Off"
        case (.choice(let options), .choice(let index)):
            return options.indices.contains(index) ? options[index] : "—"
        case (.text, .text(let s)), (.file, .text(let s)):
            return s
        case (.curve, .curve(let points)):
            return "\(points.count) points"
        default:
            return "—"
        }
    }

    /// Typed text to a value for `component` (0 = x, 1 = y for points; ignored otherwise). Nil when the
    /// text doesn't say a value. Numbers are clamped to the slider's range.
    public func parse(_ text: String, current: ParamValue, component: Int = 0) -> ParamValue? {
        switch spec.kind {
        case .slider, .angle:
            guard let shown = Self.number(in: text) else { return nil }
            return clamp(.number(shown / displayFactor))
        case .point:
            guard case .point(let x, let y) = current else { return nil }
            let parts = text.split(separator: ",").map(String.init)
            if parts.count == 2, let a = Self.number(in: parts[0]), let b = Self.number(in: parts[1]) {
                return .point(a / pointScale.x, b / pointScale.y)
            }
            guard let shown = Self.number(in: text) else { return nil }
            return component == 0 ? .point(shown / pointScale.x, y) : .point(x, shown / pointScale.y)
        case .color:
            return Self.color(fromHex: text).map(ParamValue.color)
        case .toggle:
            switch text.lowercased().trimmingCharacters(in: .whitespaces) {
            case "on", "yes", "true", "1": return .bool(true)
            case "off", "no", "false", "0": return .bool(false)
            default: return nil
            }
        case .choice(let options):
            if let index = options.firstIndex(where: { $0.caseInsensitiveCompare(text.trimmingCharacters(in: .whitespaces)) == .orderedSame }) {
                return .choice(index)
            }
            return Int(text).flatMap { options.indices.contains($0) ? .choice($0) : nil }
        case .text, .file:
            return .text(text)
        case .curve:
            return nil
        }
    }

    /// Keeps numbers inside the slider's range (angles are unbounded).
    public func clamp(_ value: ParamValue) -> ParamValue {
        if case .number(let v) = value, let range { return .number(min(max(v, range.lowerBound), range.upperBound)) }
        if case .choice(let i) = value, case .choice(let options) = spec.kind, !options.isEmpty { return .choice(min(max(i, 0), options.count - 1)) }
        return value
    }

    // MARK: Scrubbing

    /// Stored units per point of horizontal drag: a slider crosses its range in about 200 points, an
    /// angle turns a degree per point, a point moves a pixel per point.
    public var scrubStep: Double {
        switch spec.kind {
        case .slider(let lo, let hi, _): return abs(hi - lo) / 200
        case .angle: return 1
        default: return 1
        }
    }

    /// `value` after a drag of `points` (⇧ ten times faster, ⌥ ten times finer).
    public func scrubbed(_ value: ParamValue, by points: Double, component: Int = 0, fast: Bool = false, fine: Bool = false) -> ParamValue {
        let multiplier = (fast ? 10.0 : 1) * (fine ? 0.1 : 1)
        switch (spec.kind, value) {
        case (.slider, .number(let v)), (.angle, .number(let v)):
            return clamp(.number(v + points * scrubStep * multiplier))
        case (.point, .point(let x, let y)):
            let dx = points * multiplier / max(pointScale.x, 1)
            let dy = points * multiplier / max(pointScale.y, 1)
            return component == 0 ? .point(x + dx, y) : .point(x, y + dy)
        default:
            return value
        }
    }

    // MARK: Helpers

    static func number(in text: String) -> Double? {
        let cleaned = text.replacingOccurrences(of: ",", with: ".")
            .filter { "0123456789.-+eE".contains($0) }
        return Double(cleaned).flatMap { $0.isFinite ? $0 : nil }
    }

    static func trim(_ v: Double) -> String {
        let text = String(format: "%.1f", v)
        return text == "-0.0" ? "0.0" : text
    }

    public static func hex(_ c: RGBAColor) -> String {
        func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        let rgb = String(format: "#%02X%02X%02X", byte(c.red), byte(c.green), byte(c.blue))
        return c.alpha < 1 ? rgb + String(format: "%02X", byte(c.alpha)) : rgb
    }

    public static func color(fromHex text: String) -> RGBAColor? {
        let hex = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else { return nil }
        let hasAlpha = hex.count == 8
        let r = Double((value >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let g = Double((value >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let b = Double((value >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let a = hasAlpha ? Double(value & 0xFF) / 255 : 1
        return RGBAColor(red: r, green: g, blue: b, alpha: a)
    }
}

/// Curve editing as the curve control does it: points kept sorted by x, inside 0…1, with the two ends
/// fixed in x.
nonisolated public enum CurveEditing {
    public static let identity = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]

    /// Adds a point at x (on the curve's current y there, unless `y` is given). Returns the new list and
    /// the index of the point. Reuse a nearby handle when the curve is full or x is taken.
    public static func adding(_ x: Double, y: Double? = nil, to points: [CurvePoint]) -> ([CurvePoint], Int) {
        let x = min(max(x, 0), 1)
        var result = points.isEmpty ? identity : points.sorted { $0.x < $1.x }
        if let closest = result.indices.min(by: { abs(result[$0].x - x) < abs(result[$1].x - x) }),
           result.count >= CurvePoint.maximumCount || abs(result[closest].x - x) < 0.001 {
            return (result, closest)
        }
        let point = CurvePoint(x: x, y: min(max(y ?? evaluate(result, at: x), 0), 1))
        let index = result.firstIndex { $0.x > x } ?? result.count
        result.insert(point, at: index)
        return (result, index)
    }

    /// Moves point `index`, keeping it between its neighbours (ends move only in y).
    public static func moving(_ index: Int, to point: CurvePoint, in points: [CurvePoint]) -> [CurvePoint] {
        guard points.indices.contains(index) else { return points }
        var result = points
        let lo = index > 0 ? points[index - 1].x + 0.001 : 0
        let hi = index < points.count - 1 ? points[index + 1].x - 0.001 : 1
        let isEnd = index == 0 || index == points.count - 1
        let x = isEnd ? points[index].x : min(max(point.x, lo), hi)
        result[index] = CurvePoint(x: x, y: min(max(point.y, 0), 1))
        return result
    }

    /// Removes a point; the two ends stay.
    public static func removing(_ index: Int, from points: [CurvePoint]) -> [CurvePoint] {
        guard points.indices.contains(index), index != 0, index != points.count - 1 else { return points }
        var result = points
        result.remove(at: index)
        return result
    }

    /// The curve's value at x, linear between points (the display only; the effect decides its spline).
    public static func evaluate(_ points: [CurvePoint], at x: Double) -> Double {
        guard let first = points.first, let last = points.last else { return x }
        if x <= first.x { return first.y }
        if x >= last.x { return last.y }
        for (a, b) in zip(points, points.dropFirst()) where x <= b.x {
            let t = b.x > a.x ? (x - a.x) / (b.x - a.x) : 0
            return a.y + (b.y - a.y) * t
        }
        return last.y
    }
}
