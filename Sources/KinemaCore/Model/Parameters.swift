// OWNER: lead (contract)
import Foundation

/// One point of a tone curve: input 0…1 to output 0…1.
public struct CurvePoint: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// The value of one effect, transform or title parameter at one moment.
public enum ParamValue: Hashable, Codable, Sendable {
    case number(Double)
    case point(Double, Double)
    case color(RGBAColor)
    case bool(Bool)
    /// The index of the chosen option in the parameter's `ParameterSpec.Kind.choice` list.
    case choice(Int)
    case text(String)
    case curve([CurvePoint])

    public var number: Double? { if case .number(let v) = self { v } else { nil } }
    public var point: (x: Double, y: Double)? { if case .point(let x, let y) = self { (x, y) } else { nil } }
    public var color: RGBAColor? { if case .color(let v) = self { v } else { nil } }
    public var bool: Bool? { if case .bool(let v) = self { v } else { nil } }
    public var choice: Int? { if case .choice(let v) = self { v } else { nil } }
    public var text: String? { if case .text(let v) = self { v } else { nil } }
    public var curve: [CurvePoint]? { if case .curve(let v) = self { v } else { nil } }
}

/// How a value travels from one keyframe to the next. Applies to the segment that *leaves* the keyframe.
public enum Interpolation: Hashable, Codable, Sendable {
    case linear
    /// Stays at this keyframe's value until the next keyframe.
    case hold
    case easeIn
    case easeOut
    case easeInOut
    /// A cubic Bézier timing curve from (0,0) to (1,1) with these two control points, as in CSS.
    case bezier(Double, Double, Double, Double)
}

public struct Keyframe: Hashable, Codable, Sendable {
    /// In the clip's **source time** (see `Clip.sourceTime(at:)`), so keyframes stay on the picture they
    /// were set on when the clip is trimmed, moved or slipped.
    public var time: MediaTime
    public var value: ParamValue
    public var interpolation: Interpolation
    /// Spatial (path) tangents for `.point` values, relative to this keyframe's value, in the same
    /// normalized units: the motion path arrives along `spatialIn` and leaves along `spatialOut`, as a
    /// cubic Bézier between keyframes. Nil = a straight path on that side. Ignored for other kinds.
    public var spatialIn: CurvePoint?
    public var spatialOut: CurvePoint?

    public init(time: MediaTime, value: ParamValue, interpolation: Interpolation = .linear) {
        self.time = time
        self.value = value
        self.interpolation = interpolation
    }
}

/// A parameter that is either constant (`base`, no keyframes) or animated by keyframes.
public struct AnimatedValue: Hashable, Codable, Sendable {
    /// The value when there are no keyframes.
    public var base: ParamValue
    /// Sorted by time, no two at the same time.
    public var keyframes: [Keyframe]

    public init(_ base: ParamValue, keyframes: [Keyframe] = []) {
        self.base = base
        self.keyframes = keyframes.sorted { $0.time < $1.time }
    }

    public static func number(_ value: Double) -> AnimatedValue { AnimatedValue(.number(value)) }
    public static func point(_ x: Double, _ y: Double) -> AnimatedValue { AnimatedValue(.point(x, y)) }

    public var isAnimated: Bool { !keyframes.isEmpty }

    /// The value at `time` (clip source time). Before the first keyframe it is the first keyframe's value,
    /// after the last it is the last one's. Numbers, points and colors interpolate; other kinds hold.
    public func value(at time: MediaTime) -> ParamValue {
        guard let first = keyframes.first else { return base }
        if time <= first.time { return first.value }
        guard let last = keyframes.last, time < last.time else { return keyframes[keyframes.count - 1].value }
        // Binary search for the keyframe at or before `time`.
        var low = 0
        var high = keyframes.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if keyframes[mid].time <= time { low = mid } else { high = mid }
        }
        let a = keyframes[low]
        let b = keyframes[high]
        let span = Double(b.time.ticks - a.time.ticks)
        let linear = span > 0 ? Double(time.ticks - a.time.ticks) / span : 0
        guard let t = a.interpolation.progress(linear) else { return a.value }
        if a.spatialOut != nil || b.spatialIn != nil, case .point(let ax, let ay) = a.value, case .point(let bx, let by) = b.value {
            return SpatialPath(from: CurvePoint(x: ax, y: ay), out: a.spatialOut, into: b.spatialIn, to: CurvePoint(x: bx, y: by))
                .point(atDistanceFraction: t)
        }
        return ParamValue.interpolate(a.value, b.value, t)
    }

    /// Sets the value at `time`: adds or replaces a keyframe when animated, otherwise changes `base`.
    public mutating func set(_ value: ParamValue, at time: MediaTime) {
        guard isAnimated else { base = value; return }
        setKeyframe(Keyframe(time: time, value: value, interpolation: keyframe(at: time)?.interpolation ?? .linear))
    }

    public func keyframe(at time: MediaTime) -> Keyframe? { keyframes.first { $0.time == time } }

    public mutating func setKeyframe(_ keyframe: Keyframe) {
        if let index = keyframes.firstIndex(where: { $0.time == keyframe.time }) {
            keyframes[index] = keyframe
        } else {
            let index = keyframes.firstIndex(where: { $0.time > keyframe.time }) ?? keyframes.count
            keyframes.insert(keyframe, at: index)
        }
    }

    public mutating func removeKeyframe(at time: MediaTime) {
        guard let index = keyframes.firstIndex(where: { $0.time == time }) else { return }
        // Removing the last keyframe leaves the parameter constant at that keyframe's value.
        if keyframes.count == 1 { base = keyframes[0].value }
        keyframes.remove(at: index)
    }
}

extension Interpolation {
    /// Eased progress for linear progress 0…1, or nil for `hold`.
    public func progress(_ t: Double) -> Double? {
        switch self {
        case .linear: return t
        case .hold: return nil
        case .easeIn: return Self.cubicBezier(0.42, 0, 1, 1, t)
        case .easeOut: return Self.cubicBezier(0, 0, 0.58, 1, t)
        case .easeInOut: return Self.cubicBezier(0.42, 0, 0.58, 1, t)
        case .bezier(let x1, let y1, let x2, let y2): return Self.cubicBezier(x1, y1, x2, y2, t)
        }
    }

    /// Solves the timing curve for `x`, returning `y`: the CSS / W3C "cubic-bezier" timing function
    /// (CSS Easing Functions Level 1, §2.2), a cubic Bézier from (0,0) to (1,1) with control points
    /// (x1, y1) and (x2, y2). x1 and x2 are clamped to 0…1 so x(t) is monotonic and has one solution.
    /// Newton–Raphson on x(t), falling back to bisection, to 1e-12 in x.
    static func cubicBezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        let x1 = min(max(x1, 0), 1)
        let x2 = min(max(x2, 0), 1)
        // B(t) = 3(1-t)²t·p1 + 3(1-t)t²·p2 + t³, written as a polynomial: ((a·t + b)·t + c)·t.
        let cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx
        let cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by
        func sampleX(_ t: Double) -> Double { ((ax * t + bx) * t + cx) * t }
        func sampleY(_ t: Double) -> Double { ((ay * t + by) * t + cy) * t }
        func slopeX(_ t: Double) -> Double { (3 * ax * t + 2 * bx) * t + cx }
        let epsilon = 1e-12
        var t = x
        for _ in 0..<8 {
            let error = sampleX(t) - x
            if abs(error) < epsilon { return sampleY(t) }
            let slope = slopeX(t)
            if abs(slope) < 1e-9 { break }
            t -= error / slope
        }
        var low = 0.0
        var high = 1.0
        t = x
        for _ in 0..<100 {
            let value = sampleX(t)
            if abs(value - x) < epsilon { break }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return sampleY(t)
    }
}

extension ParamValue {
    /// The value `t` (0…1) of the way from `a` to `b`. Kinds that can't blend stay at `a`.
    public static func interpolate(_ a: ParamValue, _ b: ParamValue, _ t: Double) -> ParamValue {
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
        switch (a, b) {
        case (.number(let x), .number(let y)):
            return .number(mix(x, y))
        case (.point(let ax, let ay), .point(let bx, let by)):
            return .point(mix(ax, bx), mix(ay, by))
        case (.color(let x), .color(let y)):
            return .color(RGBAColor(red: mix(x.red, y.red), green: mix(x.green, y.green),
                                    blue: mix(x.blue, y.blue), alpha: mix(x.alpha, y.alpha)))
        case (.curve(let x), .curve(let y)) where x.count == y.count:
            return .curve(zip(x, y).map { CurvePoint(x: mix($0.x, $1.x), y: mix($0.y, $1.y)) })
        default:
            return a
        }
    }
}

// MARK: - Effects

public enum EffectKind: String, Codable, Sendable {
    case video, audio
}

/// One parameter an effect, transition or generator exposes. The inspector builds its controls from these.
public struct ParameterSpec: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        /// A number with a slider. `unit` is shown after the value ("%", "°", "dB", "px").
        case slider(min: Double, max: Double, unit: String)
        /// An angle in degrees, unbounded (a dial).
        case angle
        /// A position, normalized to the frame: (0.5, 0.5) is the centre, y grows downward.
        case point
        case color
        case toggle
        case choice([String])
        case text
        /// A tone curve editor.
        case curve
        /// A file the effect reads (a LUT). The value is `.text` holding a path.
        case file(extensions: [String])
    }

    /// Stable once shipped: projects store it.
    public var id: String
    public var name: String
    public var kind: Kind
    public var defaultValue: ParamValue
    /// A heading the inspector groups consecutive parameters under ("Basic Correction", "Shadow").
    public var group: String?
    /// False for parameters that can't be keyframed (choices, files).
    public var isAnimatable: Bool

    public init(id: String, name: String, kind: Kind, defaultValue: ParamValue, group: String? = nil, isAnimatable: Bool = true) {
        self.id = id
        self.name = name
        self.kind = kind
        self.defaultValue = defaultValue
        self.group = group
        self.isAnimatable = isAnimatable
    }

    public static func slider(_ id: String, _ name: String, min: Double, max: Double, default value: Double,
                              unit: String = "", group: String? = nil) -> ParameterSpec {
        ParameterSpec(id: id, name: name, kind: .slider(min: min, max: max, unit: unit), defaultValue: .number(value), group: group)
    }
}

/// What an effect is: its stable id, its name, where it lives in the Effects browser, and its parameters.
/// `KinemaRender.VideoEffects` and `KinemaAudio.AudioEffects` publish the ones they implement.
public struct EffectDescriptor: Hashable, Sendable, Identifiable {
    /// Stable once shipped: projects store it. Dotted, lower case: "color.lumetri", "blur.gaussian", "audio.eq".
    public var id: String
    public var name: String
    /// The folder in the Effects browser: "Color", "Blur & Sharpen", "Keying", "Dynamics".
    public var category: String
    public var kind: EffectKind
    public var parameters: [ParameterSpec]

    public init(id: String, name: String, category: String, kind: EffectKind, parameters: [ParameterSpec]) {
        self.id = id
        self.name = name
        self.category = category
        self.kind = kind
        self.parameters = parameters
    }

    /// A new instance of this effect with every parameter at its default.
    public func makeInstance() -> EffectInstance {
        var params: [String: AnimatedValue] = [:]
        for spec in parameters { params[spec.id] = AnimatedValue(spec.defaultValue) }
        return EffectInstance(typeID: id, params: params)
    }
}

/// An effect applied to a clip or a track: which effect, and its parameter values.
public struct EffectInstance: Hashable, Codable, Sendable, Identifiable {
    public var id: UUID
    public var typeID: String
    public var isEnabled: Bool
    /// By `ParameterSpec.id`. A parameter missing here is at its default.
    public var params: [String: AnimatedValue]

    public init(id: UUID = UUID(), typeID: String, isEnabled: Bool = true, params: [String: AnimatedValue] = [:]) {
        self.id = id
        self.typeID = typeID
        self.isEnabled = isEnabled
        self.params = params
    }

    /// Every parameter's value at `time` (clip source time).
    public func resolved(at time: MediaTime) -> [String: ParamValue] {
        params.mapValues { $0.value(at: time) }
    }
}

/// What a transition is. `KinemaRender.Transitions` publishes the video ones, `KinemaAudio` the audio ones.
public struct TransitionDescriptor: Hashable, Sendable, Identifiable {
    /// Stable once shipped: "dissolve.cross", "wipe.linear", "audio.constantPower".
    public var id: String
    public var name: String
    public var category: String
    public var kind: EffectKind
    public var parameters: [ParameterSpec]
    public var defaultDuration: MediaTime

    public init(id: String, name: String, category: String, kind: EffectKind, parameters: [ParameterSpec] = [],
                defaultDuration: MediaTime = MediaTime(seconds: 1)) {
        self.id = id
        self.name = name
        self.category = category
        self.kind = kind
        self.parameters = parameters
        self.defaultDuration = defaultDuration
    }
}

/// Ids every module agrees on without importing each other.
public enum BuiltIn {
    /// The default video transition (⌘D).
    public static let crossDissolve = "dissolve.cross"
    /// The default audio transition (⇧⌘D).
    public static let constantPowerCrossfade = "audio.constantPower"
}

// MARK: - Forward-compatible decoding (Core workstream; see LenientDecoding.swift)

extension Keyframe {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = try c.value(.time, or: .zero)
        value = try c.decode(ParamValue.self, forKey: .value)
        interpolation = c.lenient(.interpolation, or: .linear)
        spatialIn = c.lenientOptional(.spatialIn)
        spatialOut = c.lenientOptional(.spatialOut)
    }
}

extension AnimatedValue {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = try c.decode(ParamValue.self, forKey: .base)
        var keyframes: [Keyframe] = try c.lenientArray(.keyframes)
        keyframes.sort { $0.time < $1.time }
        // "No two at the same time": a damaged file keeps the later one.
        var unique: [Keyframe] = []
        unique.reserveCapacity(keyframes.count)
        for keyframe in keyframes {
            if unique.last?.time == keyframe.time { unique[unique.count - 1] = keyframe } else { unique.append(keyframe) }
        }
        self.base = base
        self.keyframes = unique
    }
}

extension EffectInstance {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        typeID = try c.decode(String.self, forKey: .typeID)
        isEnabled = try c.value(.isEnabled, or: true)
        params = c.lenientDictionary(.params)
    }
}
