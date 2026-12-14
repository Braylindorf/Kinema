// OWNER: Render workstream.
import Foundation
import KinemaCore
import Metal

public enum StandardTransitions {
    public static let all: [any VideoTransition] = [CrossDissolve()] + ShapedTransition.all

    static func warmUp(_ device: RenderDevice) throws {
        _ = try ShapedTransition.pipeline(device)
    }
}

struct CrossDissolve: VideoTransition {
    let descriptor = TransitionDescriptor(id: BuiltIn.crossDissolve, name: "Cross Dissolve", category: "Dissolve", kind: .video,
                                          parameters: [ShapedTransition.easing])

    func render(from: any MTLTexture, to: any MTLTexture, progress: Double, params: [String: ParamValue],
                in context: EffectContext) throws -> any MTLTexture {
        try ShapedTransition.draw(.cross, from: from, to: to, progress: progress,
                                  settings: EffectParameters(specs: descriptor.parameters, values: params), in: context)
    }
}

struct ShapedTransition: VideoTransition {
    enum Kind: UInt32 {
        case cross, dipBlack, dipWhite, additive, film
        case linear, radial, clock, irisRound, irisBox, irisDiamond, doors, blinds, checker, band
        case push, slide, split, zoom, crossZoom, spin, whip, peel, blur
    }

    let kind: Kind
    let descriptor: TransitionDescriptor

    init(_ kind: Kind, _ id: String, _ name: String, _ category: String, _ parameters: [ParameterSpec] = []) {
        self.kind = kind
        descriptor = TransitionDescriptor(id: id, name: name, category: category, kind: .video,
                                          parameters: parameters + [Self.easing])
    }

    static let easing = ParameterSpec.renderChoice("easing", "Easing", ["Linear", "Ease In", "Ease Out", "Ease In & Out"])
    private static let edge: [ParameterSpec] = [
        .renderPercent("feather", "Feather", 2, group: "Edge"),
        .renderPercent("borderWidth", "Border Width", 0, group: "Edge"),
        .renderColor("borderColor", "Border Color", .white, group: "Edge"),
    ]
    private static let angle = ParameterSpec.renderAngle("angle", "Direction")
    private static let direction = ParameterSpec.renderChoice("direction", "Incoming From", ["Right", "Left", "Bottom", "Top"])
    private static let count = ParameterSpec.slider("count", "Count", min: 2, max: 32, default: 8)

    static let all = [
        Self(.dipBlack, "dissolve.black", "Dip to Black", "Dissolve"),
        Self(.dipWhite, "dissolve.white", "Dip to White", "Dissolve"),
        Self(.additive, "dissolve.additive", "Additive Dissolve", "Dissolve"),
        Self(.film, "dissolve.film", "Film Dissolve", "Dissolve"),
        Self(.blur, "dissolve.blur", "Blur Dissolve", "Dissolve", [.renderPercent("amount", "Blur", 40)]),
        Self(.linear, "wipe.linear", "Linear Wipe", "Wipe", [angle] + edge),
        Self(.radial, "wipe.radial", "Radial Wipe", "Wipe", [angle, .renderToggle("reverse", "Reverse", false)] + edge),
        Self(.clock, "wipe.clock", "Clock Wipe", "Wipe", [angle, .renderToggle("reverse", "Counterclockwise", false)] + edge),
        Self(.irisRound, "wipe.irisround", "Round Iris", "Iris", [.renderPoint("center", "Center")] + edge),
        Self(.irisBox, "wipe.irisbox", "Box Iris", "Iris", [.renderPoint("center", "Center")] + edge),
        Self(.irisDiamond, "wipe.irisdiamond", "Diamond Iris", "Iris", [.renderPoint("center", "Center")] + edge),
        Self(.doors, "wipe.barndoors", "Barn Doors", "Wipe", [angle] + edge),
        Self(.blinds, "wipe.blinds", "Venetian Blinds", "Wipe", [angle, count] + edge),
        Self(.checker, "wipe.checker", "Checker Wipe", "Wipe", [count] + edge),
        Self(.band, "wipe.band", "Band Wipe", "Wipe", [angle, .renderPercent("width", "Band Width", 28)] + edge),
        Self(.push, "motion.push", "Push", "Motion", [direction]),
        Self(.slide, "motion.slide", "Slide", "Motion", [direction]),
        Self(.split, "motion.split", "Split", "Motion", [direction]),
        Self(.zoom, "motion.zoom", "Zoom", "Motion", [.renderPoint("center", "Center")]),
        Self(.crossZoom, "motion.crosszoom", "Cross Zoom", "Motion", [.renderPoint("center", "Center"), .renderPercent("amount", "Blur", 65)]),
        Self(.spin, "motion.spin", "Spin", "Motion", [
            .renderPoint("center", "Center"), .renderAngle("angle", "Spin Angle", 110),
        ]),
        Self(.whip, "motion.whip", "Whip Pan", "Motion", [direction, .renderPercent("amount", "Motion Blur", 65)]),
        Self(.peel, "motion.pagepeel", "Page Peel", "Motion", [direction, .renderPercent("width", "Curl Width", 16)]),
    ]

    func render(from: any MTLTexture, to: any MTLTexture, progress: Double, params: [String: ParamValue],
                in context: EffectContext) throws -> any MTLTexture {
        try Self.draw(kind, from: from, to: to, progress: progress,
                      settings: EffectParameters(specs: descriptor.parameters, values: params), in: context)
    }

    private struct Uniforms {
        var border: SIMD4<Float>
        var center: SIMD2<Float>
        var direction: SIMD2<Float>
        var progress: Float
        var feather: Float
        var borderWidth: Float
        var amount: Float
        var angle: Float
        var count: Float
        var width: Float
        var kind: UInt32
        var reverse: UInt32
    }

    static func draw(_ kind: Kind, from: any MTLTexture, to: any MTLTexture, progress: Double,
                     settings p: EffectParameters, in context: EffectContext) throws -> any MTLTexture {
        if !progress.isFinite || progress <= 0 { return from }
        if progress >= 1 { return to }
        let easing: Interpolation = switch p.choice("easing") {
        case 1: .easeIn
        case 2: .easeOut
        case 3: .easeInOut
        default: .linear
        }
        let angle = p.number("angle") * .pi / 180
        let direction: SIMD2<Float>
        switch kind {
        case .push, .slide, .split, .whip, .peel:
            direction = switch p.choice("direction") {
            case 1: SIMD2(-1, 0)
            case 2: SIMD2(0, 1)
            case 3: SIMD2(0, -1)
            default: SIMD2(1, 0)
            }
        default: direction = SIMD2(cos(angle), sin(angle))
        }
        let u = Uniforms(border: p.color("borderColor"), center: p.point("center"), direction: direction,
                         progress: Float(easing.progress(progress) ?? progress), feather: p.number("feather") / 100,
                         borderWidth: p.number("borderWidth") / 100, amount: p.number("amount") / 100,
                         angle: angle, count: max(2, p.number("count").rounded()), width: p.number("width") / 100,
                         kind: kind.rawValue, reverse: p.toggle("reverse") ? 1 : 0)
        return try context.run(pipeline(context.device), inputs: [from, to], uniforms: u)
    }

    static func pipeline(_ device: RenderDevice) throws -> any MTLRenderPipelineState {
        try device.pipeline(fragment: "kinema_transition", source: TransitionShader.source)
    }
}
