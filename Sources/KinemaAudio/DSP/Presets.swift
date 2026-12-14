import KinemaCore

/// A factory setting for the inspector. Apply the values to a fresh descriptor instance.
public struct AudioEffectPreset: Sendable, Hashable {
    public let name: String
    public let parameters: [String: ParamValue]
}

extension AudioEffects {
    /// Named parameter overrides for the given stable effect ID.
    public static func presets(for typeID: String) -> [AudioEffectPreset] {
        func preset(_ name: String, _ values: [String: ParamValue]) -> AudioEffectPreset {
            AudioEffectPreset(name: name, parameters: values)
        }
        switch typeID {
        case "audio.eq": return [preset("Dialogue Presence", ["band3.gain": .number(-3), "band6.gain": .number(3)])]
        case "audio.highpass": return [preset("Remove Rumble", ["frequency": .number(75)])]
        case "audio.lowpass": return [preset("Distant Voice", ["frequency": .number(3200)])]
        case "audio.compressor": return [preset("Gentle Dialogue", ["ratio": .number(2), "threshold": .number(-20)])]
        case "audio.limiter": return [preset("Streaming Ceiling", ["ceiling": .number(-1.5), "release": .number(100)])]
        case "audio.gate": return [preset("Quiet Room", ["threshold": .number(-50), "range": .number(18)])]
        case "audio.deesser": return [preset("Soft Sibilants", ["frequency": .number(7200), "threshold": .number(-27)])]
        case "audio.multiband": return [preset("Control Low End", ["band1.threshold": .number(-24), "band1.ratio": .number(3)])]
        case "audio.reverb": return [preset("Small Booth", ["size": .number(15), "decay": .number(0.4), "wet": .number(12)])]
        case "audio.delay": return [preset("Slapback", ["delay": .number(92), "mix": .number(15), "feedback": .number(0)])]
        case "audio.chorus": return [preset("Subtle Doubler", ["mix": .number(16), "rate": .number(0.28), "voices": .choice(1), "depth": .number(35)])]
        case "audio.flanger": return [preset("Slow Sweep", ["rate": .number(0.12), "feedback": .number(45)])]
        case "audio.gain": return [preset("Lift 3 dB", ["gain": .number(3)])]
        case "audio.channels": return [preset("Dual Mono Left", ["mode": .choice(2)]), preset("Dual Mono Right", ["mode": .choice(3)])]
        case "audio.width": return [preset("Narrow Stereo", ["width": .number(60)])]
        case "audio.noisereduction": return [preset("Light Reduction", ["threshold": .number(-55), "reduction": .number(8)])]
        case "audio.dehum": return [preset("50 Hz Mains", ["fundamental": .choice(0)]), preset("60 Hz Mains", ["fundamental": .choice(1)])]
        default: return []
        }
    }
}
