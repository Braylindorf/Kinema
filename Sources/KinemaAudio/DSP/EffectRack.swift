import Foundation
import KinemaCore

/// All allocation and parameter lookup happens during graph construction.
protocol AudioEffect: AnyObject, SendableMetatype {
    static var descriptor: EffectDescriptor { get }
    init()
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int)
    func setParameter(_ id: String, value: Double)
    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int)
    func reset()
    var latencyFrames: Int { get }
}

extension AudioEffect {
    var latencyFrames: Int { 0 }
}

extension ParamValue {
    var scalar: Double? {
        if let number { return number }
        if let bool { return bool ? 1 : 0 }
        if let choice { return Double(choice) }
        return nil
    }
}

extension ParameterSpec {
    var scalarDefault: Double { defaultValue.scalar ?? 0 }
    func bounded(_ v: Double) -> Double {
        guard v.isFinite else { return scalarDefault }
        switch kind {
        case let .slider(minimum, maximum, _): return min(max(v, minimum), maximum)
        case let .choice(options): return min(max(v.rounded(), 0), Double(options.count - 1))
        case .toggle: return v >= 0.5 ? 1 : 0
        default: return v
        }
    }

    init(id: String, name: String, unit: String = "", range: ClosedRange<Double>, defaultValue: Double, group: String? = nil) {
        self.init(id: id, name: name, kind: .slider(min: range.lowerBound, max: range.upperBound, unit: unit),
                  defaultValue: .number(defaultValue), group: group, isAnimatable: false)
    }
    static func hz(_ id: String, _ name: String, _ range: ClosedRange<Double>, _ value: Double, group: String? = nil) -> Self {
        Self(id: id, name: name, unit: "Hz", range: range, defaultValue: value, group: group)
    }
    static func db(_ id: String, _ name: String, _ range: ClosedRange<Double>, _ value: Double, group: String? = nil) -> Self {
        Self(id: id, name: name, unit: "dB", range: range, defaultValue: value, group: group)
    }
    static func ms(_ id: String, _ name: String, _ range: ClosedRange<Double>, _ value: Double, group: String? = nil) -> Self {
        Self(id: id, name: name, unit: "ms", range: range, defaultValue: value, group: group)
    }
    static func choice(id: String, name: String, options: [String], group: String? = nil) -> Self {
        Self(id: id, name: name, kind: .choice(options), defaultValue: .choice(0), group: group, isAnimatable: false)
    }
    static func toggle(id: String, name: String, defaultValue: Bool = false, group: String? = nil) -> Self {
        Self(id: id, name: name, kind: .toggle, defaultValue: .bool(defaultValue), group: group, isAnimatable: false)
    }
}

struct EffectRack {
    static let types: [any AudioEffect.Type] = [
        ParametricEQ.self, HighPass.self, LowPass.self, Compressor.self, HardLimiter.self,
        ExpanderGate.self, DeEsser.self, MultibandCompressor.self, RoomReverbEffect.self,
        Echo.self, ChorusEffect.self, FlangerEffect.self, GainEffect.self, ChannelTools.self,
        WidthEffect.self, SpectralGate.self, DeHummer.self
    ]
    let effects: [any AudioEffect]
    let latency: Int

    init(_ instances: [EffectInstance], rate: Double, channels: Int) {
        effects = instances.compactMap { instance in
            guard instance.isEnabled, let type = Self.types.first(where: { $0.descriptor.id == instance.typeID }) else { return nil }
            let effect = type.init()
            effect.prepare(sampleRate: rate, channelCount: channels, maxFrames: Planes.quantum)
            for param in type.descriptor.parameters {
                let scalar = instance.params[param.id]?.base.scalar ?? param.scalarDefault
                effect.setParameter(param.id, value: param.bounded(scalar))
            }
            effect.reset()
            return effect
        }
        latency = effects.reduce(0) { $0 + $1.latencyFrames }
    }

    func reset() { for effect in effects { effect.reset() } }
    func process(_ planes: Planes, _ count: Int) {
        for effect in effects { effect.process(UnsafePointer(planes.pointers), frameCount: count) }
    }
}
