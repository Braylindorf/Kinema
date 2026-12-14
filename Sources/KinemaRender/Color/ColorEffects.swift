import Foundation
import KinemaCore
import Metal
import PrismColorCore
import PrismColorMetal

/// Colour and keying effects available to the inspector and compositor.
public enum ColorEffects {
    public static let all: [any VideoEffect] = [
        GradeEffect(
            "color.lumetri", "Color",
            [
                .balanceWhite, .exposure, .contrast, .tone, .saturation, .vibrance,
                .creative, .curves, .hueCurves, .wheels, .secondary, .vignette, .lut,
            ]),
        GradeEffect("color.brightness-contrast", "Brightness & Contrast", [.brightness, .contrast]),
        GradeEffect("color.exposure", "Exposure", [.exposure]),
        GradeEffect("color.levels", "Levels", [.levels]),
        GradeEffect("color.curves", "Curves", [.curves, .hueCurves]),
        GradeEffect("color.hsl", "Hue, Saturation & Lightness", [.hsl]),
        GradeEffect("color.balance", "Color Balance", [.balance]),
        GradeEffect("color.vibrance", "Vibrance", [.vibrance]),
        GradeEffect("color.white-balance", "White Balance", [.balanceWhite]),
        GradeEffect("color.tint", "Tint", [.tint]),
        GradeEffect("color.black-white", "Black & White", [.monochrome]),
        GradeEffect("color.channel-mixer", "Channel Mixer", [.mixer]),
        GradeEffect("color.gamma", "Gamma", [.gamma]),
        GradeEffect("color.three-way", "Three-Way Color Corrector", [.wheels]),
        GradeEffect("color.change-to-color", "Change to Color", [.replace]),
        GradeEffect("color.lut", "Apply LUT", [.lut]),
        GradeEffect("color.look", "Film Look", [.look]),
        GradeEffect("color.broadcast-safe", "Broadcast Safe", [.limiter]),
        GradeEffect("color.false-color", "False Color", [.falseColor]),
        GradeEffect("color.zebra", "Zebra", [.zebra]),
        GradeEffect("key.chroma", "Chroma Key", [.chroma]),
        GradeEffect("key.luma", "Luma Key", [.lumaKey]),
    ]
}

struct GradeStage {
    let parameters: [ParameterSpec]
    enum Operation {
        case parametersOnly, exposure, contrast, saturation, wheels, curves, gamma, levels, secondary, lut, key, legalize, falseColor
        case effect(String)
    }
    let operation: Operation

    init(_ group: String, _ parameters: [ParameterSpec], _ code: String) {
        self.init(group, parameters, .effect(code))
    }

    init(_ group: String, _ parameters: [ParameterSpec], _ operation: Operation) {
        self.parameters = parameters.map {
            var spec = $0
            spec.group = group
            return spec
        }
        self.operation = operation
    }

    static func slider(
        _ id: String, _ label: String, _ range: ClosedRange<Double> = -1...1,
        _ value: Double = 0, _ unit: String = ""
    ) -> ParameterSpec {
        .slider(id, label, min: range.lowerBound, max: range.upperBound, default: value, unit: unit)
    }
    static func color(_ id: String, _ label: String, _ value: RGBAColor) -> ParameterSpec {
        .init(id: id, name: label, kind: .color, defaultValue: .color(value))
    }
    static func toggle(_ id: String, _ label: String) -> ParameterSpec {
        .init(id: id, name: label, kind: .toggle, defaultValue: .bool(false))
    }
    static let neutral = RGBAColor(red: 0.5, green: 0.5, blue: 0.5)
}

private struct GradeEffect: VideoEffect {
    let descriptor: EffectDescriptor
    let stages: [GradeStage]

    init(_ id: String, _ name: String, _ stages: [GradeStage]) {
        descriptor = .init(id: id, name: name, category: id.hasPrefix("key.") ? "Keying" : "Color",
                           kind: .video, parameters: stages.flatMap(\.parameters))
        self.stages = stages
    }

    /// Grades do nothing at their defaults. A key applied fresh must key (its Amount defaults to 1),
    /// so a key is the identity only with Amount at 0 and everything else untouched.
    func isIdentity(_ params: [String: ParamValue]) -> Bool {
        let isKey = descriptor.id.hasPrefix("key.")
        return descriptor.parameters.allSatisfy { spec in
            let value = params[spec.id] ?? spec.defaultValue
            return value == (isKey && spec.id == "amount" ? .number(0) : spec.defaultValue)
        }
    }

    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext)
        throws -> any MTLTexture
    {
        if isIdentity(params) { return input }
        let grade = PrismGrade(params, specs: descriptor.parameters)
        let program = try GradeCache.shared.program(descriptor: descriptor, stages: stages, grade: grade, device: context.device)
        return try program.render(input, in: context)
    }
}
