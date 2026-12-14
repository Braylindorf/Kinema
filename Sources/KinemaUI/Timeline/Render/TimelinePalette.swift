// OWNER: Timeline workstream. The timeline's colors resolved for one appearance, as premultiplied-ready
// sRGB vectors the scene builder writes straight into instances.
import AppKit
import KinemaCore
import simd

struct TimelinePalette: Equatable {
    var background: SIMD4<Float>
    var laneVideo: SIMD4<Float>
    var laneAudio: SIMD4<Float>
    var line: SIMD4<Float>
    var lineStrong: SIMD4<Float>
    var surface: SIMD4<Float>
    var fg: SIMD4<Float>
    var muted: SIMD4<Float>
    var clipText: SIMD4<Float>
    var selected: SIMD4<Float>
    var offline: SIMD4<Float>
    var rubberBand: SIMD4<Float>
    var snap: SIMD4<Float>
    var inOut: SIMD4<Float>
    var transition: SIMD4<Float>
    var marquee: SIMD4<Float>
    var accent: SIMD4<Float>
    var danger: SIMD4<Float>
    var videoClip: SIMD4<Float>
    var audioClip: SIMD4<Float>
    var labels: [SIMD4<Float>]
    var isDark: Bool

    init(appearance: NSAppearance) {
        func c(_ color: NSColor) -> SIMD4<Float> { Self.vector(color, appearance) }
        background = c(Theme.NS.timelineBackground)
        laneVideo = c(Theme.NS.laneVideo)
        laneAudio = c(Theme.NS.laneAudio)
        line = c(Theme.NS.line)
        lineStrong = c(Theme.NS.lineStrong)
        surface = c(Theme.NS.surface)
        fg = c(Theme.NS.fg)
        muted = c(Theme.NS.muted)
        clipText = c(Theme.NS.clipText)
        selected = c(Theme.NS.clipSelected)
        offline = c(Theme.NS.clipOffline)
        rubberBand = c(Theme.NS.rubberBand)
        snap = c(Theme.NS.snapLine)
        inOut = c(Theme.NS.inOutShade)
        transition = c(Theme.NS.transitionFill)
        marquee = c(Theme.NS.marquee)
        accent = c(Theme.NS.accent)
        danger = c(Theme.NS.danger)
        videoClip = c(Theme.NS.videoClip)
        audioClip = c(Theme.NS.audioClip)
        labels = LabelColor.allCases.map { c(Theme.NS.label($0)) }
        isDark = appearance.isDark
    }

    func label(_ label: LabelColor?, kind: TrackKind) -> SIMD4<Float> {
        guard let label, let index = LabelColor.allCases.firstIndex(of: label) else { return kind == .video ? videoClip : audioClip }
        return labels[index]
    }

    static func vector(_ color: NSColor, _ appearance: NSAppearance) -> SIMD4<Float> {
        var resolved = SIMD4<Float>(0, 0, 0, 1)
        appearance.performAsCurrentDrawingAppearance {
            if let srgb = color.usingColorSpace(.sRGB) {
                resolved = SIMD4(Float(srgb.redComponent), Float(srgb.greenComponent), Float(srgb.blueComponent), Float(srgb.alphaComponent))
            }
        }
        return resolved
    }
}

extension SIMD4 where Scalar == Float {
    /// Premultiplied, with `alpha` applied.
    func premultiplied(_ alpha: Float = 1) -> SIMD4<Float> {
        let a = w * alpha
        return SIMD4(x * a, y * a, z * a, a)
    }

    /// Mixed toward `other` by `amount` (0 = self).
    func mixed(_ other: SIMD4<Float>, _ amount: Float) -> SIMD4<Float> { self + (other - self) * amount }
}
