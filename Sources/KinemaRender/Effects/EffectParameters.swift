import KinemaCore

struct EffectParameters {
    var specs: [ParameterSpec]
    var values: [String: ParamValue]

    private func value(_ id: String) -> ParamValue? {
        values[id] ?? specs.first { $0.id == id }?.defaultValue
    }

    func number(_ id: String) -> Float {
        let value = value(id)?.number ?? 0
        guard value.isFinite else { return 0 }
        if case .slider(let min, let max, _) = specs.first(where: { $0.id == id })?.kind {
            return Float(Swift.min(Swift.max(value, min), max))
        }
        return Float(value)
    }

    func point(_ id: String) -> SIMD2<Float> {
        let point = value(id)?.point ?? (0.5, 0.5)
        return SIMD2(point.0.isFinite ? Float(point.0) : 0.5, point.1.isFinite ? Float(point.1) : 0.5)
    }

    func color(_ id: String) -> SIMD4<Float> { (value(id)?.color ?? .white).renderVector }
    func toggle(_ id: String) -> Bool { value(id)?.bool ?? false }
    func choice(_ id: String) -> Int {
        guard case .choice(let options) = specs.first(where: { $0.id == id })?.kind else { return 0 }
        return min(max(value(id)?.choice ?? 0, 0), max(0, options.count - 1))
    }
}

extension ParameterSpec {
    static func renderPercent(_ id: String, _ name: String, _ value: Double, group: String? = nil) -> Self {
        .slider(id, name, min: 0, max: 100, default: value, unit: "%", group: group)
    }

    static func renderChoice(_ id: String, _ name: String, _ labels: [String], _ index: Int = 0) -> Self {
        .init(id: id, name: name, kind: .choice(labels), defaultValue: .choice(index), isAnimatable: false)
    }

    static func renderToggle(_ id: String, _ name: String, _ value: Bool) -> Self {
        .init(id: id, name: name, kind: .toggle, defaultValue: .bool(value))
    }

    static func renderPoint(_ id: String, _ name: String, _ x: Double = 0.5, _ y: Double = 0.5) -> Self {
        .init(id: id, name: name, kind: .point, defaultValue: .point(x, y))
    }

    static func renderColor(_ id: String, _ name: String, _ value: RGBAColor, group: String? = nil) -> Self {
        .init(id: id, name: name, kind: .color, defaultValue: .color(value), group: group)
    }

    static func renderAngle(_ id: String = "angle", _ name: String = "Angle", _ value: Double = 0) -> Self {
        .init(id: id, name: name, kind: .angle, defaultValue: .number(value))
    }
}
