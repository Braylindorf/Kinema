// OWNER: lead (contract)
import Foundation

public enum BlendMode: String, Codable, CaseIterable, Sendable {
    case normal, darken, multiply, colorBurn, linearBurn, lighten, screen, colorDodge, add,
         overlay, softLight, hardLight, difference, exclusion, hue, saturation, color, luminosity
}

/// Where a clip's picture sits in the frame. Every value can be keyframed.
///
/// Geometry is resolution independent: positions are normalized to the timeline frame, so the same
/// project renders identically at full, half or quarter resolution.
public struct ClipTransform: Hashable, Codable, Sendable {
    /// `.point`: where the anchor point lands in the frame. (0.5, 0.5) is the centre; x grows right, y down.
    public var position: AnimatedValue
    /// `.point`: horizontal and vertical scale, 1.0 = the source's own pixel size on the timeline's pixel grid
    /// (a 1920×1080 clip at scale 1 fills a 1920×1080 timeline and covers a quarter of a 3840×2160 one).
    public var scale: AnimatedValue
    /// `.number`: degrees, clockwise.
    public var rotation: AnimatedValue
    /// `.point`: the point of the source the picture is positioned, scaled and rotated about,
    /// normalized to the source: (0.5, 0.5) is its centre.
    public var anchor: AnimatedValue
    /// `.number`: 0…1.
    public var opacity: AnimatedValue
    /// `.number` each: the fraction of the source cut away from that edge, 0…1.
    public var cropLeft: AnimatedValue
    public var cropTop: AnimatedValue
    public var cropRight: AnimatedValue
    public var cropBottom: AnimatedValue

    public init() {
        position = .point(0.5, 0.5)
        scale = .point(1, 1)
        rotation = .number(0)
        anchor = .point(0.5, 0.5)
        opacity = .number(1)
        cropLeft = .number(0)
        cropTop = .number(0)
        cropRight = .number(0)
        cropBottom = .number(0)
    }

    public static let identity = ClipTransform()
}

/// What a clip shows or plays.
public enum ClipContent: Hashable, Codable, Sendable {
    /// A file in the project: its picture on a video track, its sound on an audio track.
    case media(assetID: UUID)
    case title(TitleDocument)
    case solid(RGBAColor)
    /// Draws nothing itself: its effects apply to everything beneath it on lower tracks.
    case adjustment
    /// Another timeline in this project, played as one clip.
    case nested(timelineID: UUID)
}

/// One piece on a track.
public struct Clip: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var content: ClipContent

    // MARK: Time
    /// Where the clip begins on the timeline.
    public var start: MediaTime
    /// How long it lasts on the timeline. Always positive.
    public var duration: MediaTime
    /// The source time shown at the clip's first frame. For a reversed clip this is the *latest* source
    /// time the clip shows, and playback runs backward from it.
    public var sourceStart: MediaTime
    /// Source seconds per timeline second: 2 plays twice as fast, 0.5 is half speed. Always positive.
    public var speed: Double
    public var isReversed: Bool
    /// The part of the source that exists, so trims can't run past the media. Nil = unlimited
    /// (titles, solids, still images, adjustment layers).
    public var sourceLimit: TimeRange?

    // MARK: State
    public var isEnabled: Bool
    /// Clips with the same link id select, move and trim together (a video clip and its sound).
    public var linkID: UUID?
    public var label: LabelColor?

    // MARK: Picture (video tracks)
    public var transform: ClipTransform
    public var blendMode: BlendMode

    // MARK: Sound (audio tracks)
    /// `.number`: gain in dB. 0 = unchanged.
    public var volume: AnimatedValue
    /// `.number`: −1 (left) … 1 (right).
    public var pan: AnimatedValue
    /// Fade handles at the clip's edges (audio). Zero = none.
    public var fadeIn: MediaTime
    public var fadeOut: MediaTime

    /// Video effects on a video track, audio effects on an audio track, applied in order.
    public var effects: [EffectInstance]

    // MARK: Editing state (Core workstream additions)
    /// Clips with the same group id select and move together (Clip > Group). Nil = not grouped.
    public var groupID: UUID?
    /// When set, the clip shows this one source time for its whole length (a frame hold, or freeze
    /// frame). Picture only: audio clips never carry one. Trims are then unlimited, as for a still.
    public var frameHold: MediaTime?

    public init(id: UUID = UUID(), name: String, content: ClipContent, start: MediaTime, duration: MediaTime,
                sourceStart: MediaTime = .zero, sourceLimit: TimeRange? = nil) {
        self.id = id
        self.name = name
        self.content = content
        self.start = start
        self.duration = duration
        self.sourceStart = sourceStart
        self.speed = 1
        self.isReversed = false
        self.sourceLimit = sourceLimit
        self.isEnabled = true
        self.linkID = nil
        self.label = nil
        self.transform = .identity
        self.blendMode = .normal
        self.volume = .number(0)
        self.pan = .number(0)
        self.fadeIn = .zero
        self.fadeOut = .zero
        self.effects = []
    }

    public var end: MediaTime { start + duration }
    public var range: TimeRange { TimeRange(start: start, duration: duration) }

    /// The source time shown at timeline time `time`. Defined outside the clip's range too
    /// (transitions use the handles before the first frame and after the last).
    public func sourceTime(at time: MediaTime) -> MediaTime {
        if let frameHold { return frameHold }
        let offset = (time - start).scaled(by: speed)
        return isReversed ? sourceStart - offset : sourceStart + offset
    }

    /// The span of source the clip uses, earliest first (also for reversed clips).
    public var sourceRange: TimeRange {
        if let frameHold { return TimeRange(start: frameHold, duration: .zero) }
        let length = duration.scaled(by: speed)
        return isReversed ? TimeRange(start: sourceStart - length, duration: length)
                          : TimeRange(start: sourceStart, duration: length)
    }

    public var assetID: UUID? {
        if case .media(let id) = content { id } else { nil }
    }
}

/// A transition at a cut on a track: a cross dissolve between two clips, or a fade at a clip's free edge.
/// SwiftUI owns the name `Transition`, hence `ClipTransition`.
public struct ClipTransition: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    /// A `TransitionDescriptor.id`.
    public var typeID: String
    /// The edit point this transition belongs to: the outgoing clip ends here and/or the incoming clip starts here.
    public var cut: MediaTime
    /// The time it covers on the track. `range.start <= cut <= range.end`.
    public var range: TimeRange
    public var params: [String: ParamValue]

    public init(id: UUID = UUID(), typeID: String, cut: MediaTime, range: TimeRange, params: [String: ParamValue] = [:]) {
        self.id = id
        self.typeID = typeID
        self.cut = cut
        self.range = range
        self.params = params
    }
}

// MARK: - Titles

public enum TextAlignment: String, Codable, CaseIterable, Sendable {
    case left, center, right
}

/// One layer of a title: a block of text or a shape.
public struct TitleLayer: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: Hashable, Codable, Sendable {
        case text(String)
        case rectangle(cornerRadius: Double)
        case ellipse
    }

    public var id: UUID
    public var kind: Kind
    /// The layer's centre, normalized to the frame.
    public var position: CurvePoint
    /// Shapes: width and height as fractions of the frame. Text: the width text wraps at (height ignored;
    /// 0 width = no wrapping).
    public var size: CurvePoint
    public var rotation: Double
    public var opacity: Double

    public var fill: RGBAColor
    public var strokeColor: RGBAColor
    /// As a fraction of the frame height, so it scales with resolution. 0 = no stroke.
    public var strokeWidth: Double
    public var shadowColor: RGBAColor
    /// Offset and blur as fractions of the frame height. A clear `shadowColor` = no shadow.
    public var shadowOffset: CurvePoint
    public var shadowBlur: Double

    // Text only.
    /// A PostScript or family name the system can resolve. Empty = the system font.
    public var fontName: String
    /// As a fraction of the frame height (0.1 = 108 px on a 1080p timeline).
    public var fontSize: Double
    public var isBold: Bool
    public var isItalic: Bool
    public var alignment: TextAlignment
    /// Extra space between letters, in thousandths of the font size.
    public var tracking: Double
    /// Line height as a multiple of the font's natural line height.
    public var lineSpacing: Double
    /// A filled box behind the text. Clear = none.
    public var backgroundColor: RGBAColor
    public var backgroundPadding: Double

    public init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
        position = CurvePoint(x: 0.5, y: 0.5)
        size = CurvePoint(x: 0, y: 0)
        rotation = 0
        opacity = 1
        fill = .white
        strokeColor = .black
        strokeWidth = 0
        shadowColor = .clear
        shadowOffset = CurvePoint(x: 0.004, y: 0.004)
        shadowBlur = 0.006
        fontName = ""
        fontSize = 0.1
        isBold = false
        isItalic = false
        alignment = .center
        tracking = 0
        lineSpacing = 1
        backgroundColor = .clear
        backgroundPadding = 0.02
    }

    public static func text(_ string: String) -> TitleLayer { TitleLayer(kind: .text(string)) }
}

/// Text and shapes drawn over the picture. Layers draw in order, first at the back.
public struct TitleDocument: Hashable, Codable, Sendable {
    public var layers: [TitleLayer]
    public init(layers: [TitleLayer] = []) { self.layers = layers }
}

// MARK: - Forward-compatible decoding (Core workstream; see LenientDecoding.swift)

extension ClipTransform {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ClipTransform.identity
        position = try c.value(.position, or: d.position)
        scale = try c.value(.scale, or: d.scale)
        rotation = try c.value(.rotation, or: d.rotation)
        anchor = try c.value(.anchor, or: d.anchor)
        opacity = try c.value(.opacity, or: d.opacity)
        cropLeft = try c.value(.cropLeft, or: d.cropLeft)
        cropTop = try c.value(.cropTop, or: d.cropTop)
        cropRight = try c.value(.cropRight, or: d.cropRight)
        cropBottom = try c.value(.cropBottom, or: d.cropBottom)
    }
}

extension Clip {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        name = try c.value(.name, or: "")
        content = try c.decode(ClipContent.self, forKey: .content)
        start = try c.value(.start, or: .zero)
        duration = try c.value(.duration, or: .zero)
        sourceStart = try c.value(.sourceStart, or: .zero)
        let decodedSpeed = try c.value(.speed, or: 1.0)
        speed = decodedSpeed.isFinite && decodedSpeed > 0 ? decodedSpeed : 1
        isReversed = try c.value(.isReversed, or: false)
        sourceLimit = try c.decodeIfPresent(TimeRange.self, forKey: .sourceLimit)
        isEnabled = try c.value(.isEnabled, or: true)
        linkID = try c.decodeIfPresent(UUID.self, forKey: .linkID)
        label = c.lenientOptional(.label)
        transform = try c.value(.transform, or: .identity)
        blendMode = c.lenient(.blendMode, or: .normal)
        volume = try c.value(.volume, or: .number(0))
        pan = try c.value(.pan, or: .number(0))
        fadeIn = try c.value(.fadeIn, or: .zero)
        fadeOut = try c.value(.fadeOut, or: .zero)
        effects = try c.lenientArray(.effects)
        groupID = try c.decodeIfPresent(UUID.self, forKey: .groupID)
        frameHold = try c.decodeIfPresent(MediaTime.self, forKey: .frameHold)
    }
}

extension ClipTransition {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        typeID = try c.value(.typeID, or: BuiltIn.crossDissolve)
        cut = try c.value(.cut, or: .zero)
        range = try c.value(.range, or: TimeRange(start: cut, duration: .zero))
        params = c.lenientDictionary(.params)
    }
}

extension TitleLayer {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.value(.kind, or: Kind.text(""))
        let d = TitleLayer(id: UUID(), kind: kind)
        self = d
        id = try c.value(.id, or: d.id)
        position = try c.value(.position, or: d.position)
        size = try c.value(.size, or: d.size)
        rotation = try c.value(.rotation, or: d.rotation)
        opacity = try c.value(.opacity, or: d.opacity)
        fill = try c.value(.fill, or: d.fill)
        strokeColor = try c.value(.strokeColor, or: d.strokeColor)
        strokeWidth = try c.value(.strokeWidth, or: d.strokeWidth)
        shadowColor = try c.value(.shadowColor, or: d.shadowColor)
        shadowOffset = try c.value(.shadowOffset, or: d.shadowOffset)
        shadowBlur = try c.value(.shadowBlur, or: d.shadowBlur)
        fontName = try c.value(.fontName, or: d.fontName)
        fontSize = try c.value(.fontSize, or: d.fontSize)
        isBold = try c.value(.isBold, or: d.isBold)
        isItalic = try c.value(.isItalic, or: d.isItalic)
        alignment = c.lenient(.alignment, or: d.alignment)
        tracking = try c.value(.tracking, or: d.tracking)
        lineSpacing = try c.value(.lineSpacing, or: d.lineSpacing)
        backgroundColor = try c.value(.backgroundColor, or: d.backgroundColor)
        backgroundPadding = try c.value(.backgroundPadding, or: d.backgroundPadding)
    }
}

extension TitleDocument {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layers = try c.lenientArray(.layers)
    }
}
