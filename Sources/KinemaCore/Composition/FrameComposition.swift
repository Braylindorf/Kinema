// OWNER: lead (contract). The types are the contract between the model, the engine and the compositor.
// The resolver's body (`FrameComposition.init(timeline:project:time:)`) belongs to the Core workstream.
import Foundation

/// One decoded picture the compositor needs: which file, and which source time.
public struct MediaFrameRequest: Hashable, Sendable {
    public var assetID: UUID
    public var time: MediaTime

    public init(assetID: UUID, time: MediaTime) {
        self.assetID = assetID
        self.time = time
    }
}

/// A clip's geometry at one moment, with every keyframe already evaluated. Same units as `ClipTransform`.
public struct LayerGeometry: Hashable, Sendable {
    public var positionX = 0.5
    public var positionY = 0.5
    public var scaleX = 1.0
    public var scaleY = 1.0
    /// Degrees, clockwise.
    public var rotation = 0.0
    public var anchorX = 0.5
    public var anchorY = 0.5
    public var cropLeft = 0.0
    public var cropTop = 0.0
    public var cropRight = 0.0
    public var cropBottom = 0.0

    public init() {}

    public static let identity = LayerGeometry()
}

public struct ResolvedEffect: Hashable, Sendable {
    public var instanceID: UUID
    public var typeID: String
    public var params: [String: ParamValue]

    public init(instanceID: UUID, typeID: String, params: [String: ParamValue]) {
        self.instanceID = instanceID
        self.typeID = typeID
        self.params = params
    }
}

public enum LayerSource: Hashable, Sendable {
    /// A decoded frame of a file. Still images use time zero.
    case media(MediaFrameRequest)
    case title(TitleDocument)
    case solid(RGBAColor)
    /// No picture: `effects` apply to the composite of everything beneath.
    case adjustment
    /// Another timeline's frame, composited first and then treated as this layer's picture.
    indirect case nested(FrameComposition)
}

/// One clip's contribution to a frame.
public struct CompositionLayer: Hashable, Sendable {
    public var clipID: UUID
    public var source: LayerSource
    /// The picture's display size in timeline pixels at scale 1 (the asset's display size; the timeline's
    /// size for titles, solids and adjustment layers; the nested timeline's size for nested ones).
    public var sourceSize: PixelSize
    public var geometry: LayerGeometry
    /// 0…1.
    public var opacity: Double
    public var blendMode: BlendMode
    /// Enabled effects only, in the order they apply.
    public var effects: [ResolvedEffect]

    public init(clipID: UUID, source: LayerSource, sourceSize: PixelSize, geometry: LayerGeometry = .identity,
                opacity: Double = 1, blendMode: BlendMode = .normal, effects: [ResolvedEffect] = []) {
        self.clipID = clipID
        self.source = source
        self.sourceSize = sourceSize
        self.geometry = geometry
        self.opacity = opacity
        self.blendMode = blendMode
        self.effects = effects
    }
}

/// Two clips mid-transition on one track. Each side is rendered as a full layer first; the transition
/// then combines the two pictures.
public struct CompositionTransition: Hashable, Sendable {
    public var transitionID: UUID
    public var typeID: String
    /// 0 at the transition's start (all `from`), 1 at its end (all `to`).
    public var progress: Double
    public var params: [String: ParamValue]
    /// Nil = transparent (a fade at a clip's free edge).
    public var from: CompositionLayer?
    public var to: CompositionLayer?

    public init(transitionID: UUID, typeID: String, progress: Double, params: [String: ParamValue] = [:],
                from: CompositionLayer?, to: CompositionLayer?) {
        self.transitionID = transitionID
        self.typeID = typeID
        self.progress = progress
        self.params = params
        self.from = from
        self.to = to
    }
}

public enum CompositionItem: Hashable, Sendable {
    case layer(CompositionLayer)
    case transition(CompositionTransition)
}

/// Everything needed to draw one frame of a timeline: a flat, fully evaluated description with no
/// reference back to the model. The engine builds one per frame; the compositor draws it.
public struct FrameComposition: Hashable, Sendable {
    public var time: MediaTime
    /// The timeline's frame size. The compositor may render at a fraction of it (`RenderOptions.scale`).
    public var size: PixelSize
    public var background: RGBAColor
    /// Bottom first: each item draws over the ones before it.
    public var items: [CompositionItem]

    public init(time: MediaTime, size: PixelSize, background: RGBAColor = .black, items: [CompositionItem] = []) {
        self.time = time
        self.size = size
        self.background = background
        self.items = items
    }

    /// Every decoded frame this composition needs, including those inside transitions and nested timelines.
    public var mediaRequests: Set<MediaFrameRequest> {
        var result = Set<MediaFrameRequest>()
        collectRequests(into: &result)
        return result
    }

    private func collectRequests(into result: inout Set<MediaFrameRequest>) {
        func visit(_ layer: CompositionLayer?) {
            guard let layer else { return }
            switch layer.source {
            case .media(let request): result.insert(request)
            case .nested(let inner): inner.collectRequests(into: &result)
            case .title, .solid, .adjustment: break
            }
        }
        for item in items {
            switch item {
            case .layer(let layer): visit(layer)
            case .transition(let transition):
                visit(transition.from)
                visit(transition.to)
            }
        }
    }
}

// MARK: - Resolver (internals: Core workstream; see FrameResolver.swift)

extension FrameComposition {
    /// What `timeline` shows at `time`. Pure and cheap: called for every frame played or exported.
    ///
    /// - Hidden tracks, disabled clips and clips whose asset is missing or has no picture are left out.
    /// - Inside a transition's range the track contributes a `.transition` whose sides use the clips'
    ///   handles (source time beyond their edges, held at the source's limits).
    /// - Nested timelines resolve recursively, up to `maxNesting` deep.
    ///
    /// For many frames of one project, `FrameResolver` does the same with its lookups built once.
    public init(timeline: Timeline, project: Project, time: MediaTime, maxNesting: Int = 8) {
        self = FrameResolver.Lookup.linear(project).composition(timeline: timeline, time: time, maxNesting: maxNesting)
    }
}
