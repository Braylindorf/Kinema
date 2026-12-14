// OWNER: lead (contract)
import Foundation
import KinemaCore
import Metal

/// One video effect: what it is (`descriptor`) and how the GPU draws it.
///
/// Effects run on a clip's own picture, before the clip is positioned in the frame: `input` is the
/// clip's source at the current render scale (for an adjustment layer, the composite beneath it).
/// They are stateless values: everything an effect needs arrives in `params` and `context`.
public protocol VideoEffect: Sendable {
    var descriptor: EffectDescriptor { get }

    /// True when these parameter values leave the picture unchanged, so the compositor can skip the
    /// effect entirely. The default says no.
    func isIdentity(_ params: [String: ParamValue]) -> Bool

    /// Draws the effect and returns the result: a texture from `context` (same size as `input` unless
    /// the effect is one that resizes), premultiplied, in the working format. Never draws into `input`.
    func render(_ input: any MTLTexture, params: [String: ParamValue], in context: EffectContext) throws -> any MTLTexture
}

extension VideoEffect {
    public func isIdentity(_ params: [String: ParamValue]) -> Bool { false }

    /// A number parameter's value, or the descriptor's default when it is missing.
    public func number(_ id: String, in params: [String: ParamValue]) -> Float {
        Float(params[id]?.number ?? descriptor.parameters.first { $0.id == id }?.defaultValue.number ?? 0)
    }
}

/// One video transition. `from` and `to` are whole frames (the two clips already composited at frame
/// size, premultiplied; a missing side arrives as a transparent texture).
public protocol VideoTransition: Sendable {
    var descriptor: TransitionDescriptor { get }

    /// Draws the picture `progress` (0…1) of the way from `from` to `to`.
    func render(from: any MTLTexture, to: any MTLTexture, progress: Double, params: [String: ParamValue],
                in context: EffectContext) throws -> any MTLTexture
}

/// Every video effect Kinema has. The Effects browser lists `descriptors`; the compositor looks
/// implementations up by id.
public enum VideoEffects {
    /// `StandardEffects` belongs to the Render workstream, `ColorEffects` to the Color workstream.
    public static let all: [any VideoEffect] = StandardEffects.all + ColorEffects.all

    public static let descriptors: [EffectDescriptor] = all.map(\.descriptor)

    private static let byID: [String: any VideoEffect] = Dictionary(all.map { ($0.descriptor.id, $0) }, uniquingKeysWith: { first, _ in first })

    public static func effect(for typeID: String) -> (any VideoEffect)? { byID[typeID] }
    public static func descriptor(for typeID: String) -> EffectDescriptor? { byID[typeID]?.descriptor }
}

/// Every video transition Kinema has.
public enum VideoTransitions {
    public static let all: [any VideoTransition] = StandardTransitions.all

    public static let descriptors: [TransitionDescriptor] = all.map(\.descriptor)

    private static let byID: [String: any VideoTransition] = Dictionary(all.map { ($0.descriptor.id, $0) }, uniquingKeysWith: { first, _ in first })

    public static func transition(for typeID: String) -> (any VideoTransition)? { byID[typeID] }
    public static func descriptor(for typeID: String) -> TransitionDescriptor? { byID[typeID]?.descriptor }
}
