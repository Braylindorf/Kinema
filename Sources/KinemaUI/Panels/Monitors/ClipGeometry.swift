// OWNER: App workstream (W7). Where a clip's picture lands in the frame, and the direct-manipulation maths
// of the program monitor's handles. Pure: frame pixels in, frame pixels out (x right, y down, AGENTS.md
// "Picture conventions"); the overlay maps them to the view.
import CoreGraphics
import Foundation
import KinemaCore

/// A clip's motion values at one moment.
nonisolated public struct ClipPose: Hashable, Sendable {
    public var position: CGPoint
    public var scale: CGPoint
    /// Degrees, clockwise.
    public var rotation: Double
    public var anchor: CGPoint
    public var crop: (left: Double, top: Double, right: Double, bottom: Double)

    public init(position: CGPoint = CGPoint(x: 0.5, y: 0.5), scale: CGPoint = CGPoint(x: 1, y: 1), rotation: Double = 0,
                anchor: CGPoint = CGPoint(x: 0.5, y: 0.5), crop: (Double, Double, Double, Double) = (0, 0, 0, 0)) {
        self.position = position
        self.scale = scale
        self.rotation = rotation
        self.anchor = anchor
        self.crop = crop
    }

    public static func == (a: ClipPose, b: ClipPose) -> Bool {
        a.position == b.position && a.scale == b.scale && a.rotation == b.rotation && a.anchor == b.anchor
            && a.crop.left == b.crop.left && a.crop.top == b.crop.top && a.crop.right == b.crop.right && a.crop.bottom == b.crop.bottom
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(position.x); hasher.combine(position.y); hasher.combine(scale.x); hasher.combine(scale.y)
        hasher.combine(rotation); hasher.combine(anchor.x); hasher.combine(anchor.y)
    }

    /// The clip's values at its source time `time`.
    public init(_ clip: Clip, sourceTime time: MediaTime) {
        func point(_ value: AnimatedValue, _ fallback: CGPoint) -> CGPoint {
            value.value(at: time).point.map { CGPoint(x: $0.x, y: $0.y) } ?? fallback
        }
        func number(_ value: AnimatedValue, _ fallback: Double) -> Double { value.value(at: time).number ?? fallback }
        let t = clip.transform
        self.init(position: point(t.position, CGPoint(x: 0.5, y: 0.5)), scale: point(t.scale, CGPoint(x: 1, y: 1)),
                  rotation: number(t.rotation, 0), anchor: point(t.anchor, CGPoint(x: 0.5, y: 0.5)),
                  crop: (number(t.cropLeft, 0), number(t.cropTop, 0), number(t.cropRight, 0), number(t.cropBottom, 0)))
    }
}

nonisolated public enum ClipGeometry {
    /// Where source point `uv` (normalized to the source, 0…1) lands in the frame, in frame pixels.
    public static func framePoint(_ uv: CGPoint, pose: ClipPose, source: PixelSize, frame: PixelSize) -> CGPoint {
        let local = CGPoint(x: (uv.x - pose.anchor.x) * Double(source.width) * pose.scale.x,
                            y: (uv.y - pose.anchor.y) * Double(source.height) * pose.scale.y)
        let r = pose.rotation * .pi / 180
        // Clockwise with y down: the standard rotation matrix.
        let rotated = CGPoint(x: local.x * cos(r) - local.y * sin(r), y: local.x * sin(r) + local.y * cos(r))
        return CGPoint(x: pose.position.x * Double(frame.width) + rotated.x, y: pose.position.y * Double(frame.height) + rotated.y)
    }

    /// The inverse: the source point under frame pixel `p`. Nil when the scale is zero.
    public static func sourcePoint(_ p: CGPoint, pose: ClipPose, source: PixelSize, frame: PixelSize) -> CGPoint? {
        let sx = Double(source.width) * pose.scale.x
        let sy = Double(source.height) * pose.scale.y
        guard abs(sx) > 1e-9, abs(sy) > 1e-9 else { return nil }
        let d = CGPoint(x: p.x - pose.position.x * Double(frame.width), y: p.y - pose.position.y * Double(frame.height))
        let r = -pose.rotation * .pi / 180
        let local = CGPoint(x: d.x * cos(r) - d.y * sin(r), y: d.x * sin(r) + d.y * cos(r))
        return CGPoint(x: local.x / sx + pose.anchor.x, y: local.y / sy + pose.anchor.y)
    }

    /// The visible (cropped) picture's corners in frame pixels: top-left, top-right, bottom-right, bottom-left.
    public static func corners(pose: ClipPose, source: PixelSize, frame: PixelSize) -> [CGPoint] {
        let l = pose.crop.left, t = pose.crop.top, r = 1 - pose.crop.right, b = 1 - pose.crop.bottom
        return [CGPoint(x: l, y: t), CGPoint(x: r, y: t), CGPoint(x: r, y: b), CGPoint(x: l, y: b)].map {
            framePoint($0, pose: pose, source: source, frame: frame)
        }
    }

    /// The anchor's place in the frame (where `position` puts it).
    public static func anchorPoint(pose: ClipPose, frame: PixelSize) -> CGPoint {
        CGPoint(x: pose.position.x * Double(frame.width), y: pose.position.y * Double(frame.height))
    }

    // MARK: Handles

    /// What a press on the overlay grabs.
    public enum Handle: Hashable, Sendable {
        /// A corner (0 TL, 1 TR, 2 BR, 3 BL): scales both axes.
        case corner(Int)
        /// An edge midpoint (0 top, 1 right, 2 bottom, 3 left): scales one axis.
        case edge(Int)
        case rotate
        case anchor
        case body
    }

    /// The source point (normalized) of each handle, in the cropped picture.
    public static func handleUV(_ handle: Handle, pose: ClipPose) -> CGPoint? {
        let l = pose.crop.left, t = pose.crop.top, r = 1 - pose.crop.right, b = 1 - pose.crop.bottom
        switch handle {
        case .corner(let i): return [CGPoint(x: l, y: t), CGPoint(x: r, y: t), CGPoint(x: r, y: b), CGPoint(x: l, y: b)][i & 3]
        case .edge(let i): return [CGPoint(x: (l + r) / 2, y: t), CGPoint(x: r, y: (t + b) / 2),
                                   CGPoint(x: (l + r) / 2, y: b), CGPoint(x: l, y: (t + b) / 2)][i & 3]
        default: return nil
        }
    }

    /// The handle under frame pixel `p`, with `tolerance` in frame pixels.
    public static func hit(_ p: CGPoint, pose: ClipPose, source: PixelSize, frame: PixelSize, tolerance: Double) -> Handle? {
        func near(_ a: CGPoint) -> Bool { hypot(a.x - p.x, a.y - p.y) <= tolerance }
        if near(anchorPoint(pose: pose, frame: frame)) { return .anchor }
        for i in 0..<4 {
            if let uv = handleUV(.corner(i), pose: pose), near(framePoint(uv, pose: pose, source: source, frame: frame)) { return .corner(i) }
        }
        for i in 0..<4 {
            if let uv = handleUV(.edge(i), pose: pose), near(framePoint(uv, pose: pose, source: source, frame: frame)) { return .edge(i) }
        }
        if let uv = sourcePoint(p, pose: pose, source: source, frame: frame) {
            let inside = uv.x >= pose.crop.left && uv.x <= 1 - pose.crop.right && uv.y >= pose.crop.top && uv.y <= 1 - pose.crop.bottom
            if inside { return .body }
            // Just outside a corner: rotate.
            let corners = corners(pose: pose, source: source, frame: frame)
            if corners.contains(where: { hypot($0.x - p.x, $0.y - p.y) <= tolerance * 3 }) { return .rotate }
        }
        return nil
    }

    /// The pose after dragging `handle` from `start` to `current` (frame pixels). `proportional` (⇧)
    /// keeps the aspect for corner scaling and snaps rotation to 15°.
    public static func drag(_ handle: Handle, from start: CGPoint, to current: CGPoint, pose: ClipPose, source: PixelSize,
                            frame: PixelSize, proportional: Bool) -> ClipPose {
        var result = pose
        let fw = Double(frame.width), fh = Double(frame.height)
        switch handle {
        case .body:
            result.position = CGPoint(x: pose.position.x + (current.x - start.x) / fw, y: pose.position.y + (current.y - start.y) / fh)
        case .anchor:
            // Keep the picture where it is: the anchor moves to the pointer and the position follows it.
            guard let uv = sourcePoint(current, pose: pose, source: source, frame: frame) else { return pose }
            result.anchor = uv
            result.position = CGPoint(x: current.x / fw, y: current.y / fh)
        case .rotate:
            let a = anchorPoint(pose: pose, frame: frame)
            let from = atan2(start.y - a.y, start.x - a.x)
            let to = atan2(current.y - a.y, current.x - a.x)
            var degrees = pose.rotation + (to - from) * 180 / .pi
            if proportional { degrees = (degrees / 15).rounded() * 15 }
            result.rotation = degrees
        case .corner, .edge:
            guard let uv = handleUV(handle, pose: pose) else { return pose }
            // The pointer in the clip's unrotated pixels, relative to the anchor.
            let a = anchorPoint(pose: pose, frame: frame)
            let r = -pose.rotation * .pi / 180
            let d = CGPoint(x: current.x - a.x, y: current.y - a.y)
            let local = CGPoint(x: d.x * cos(r) - d.y * sin(r), y: d.x * sin(r) + d.y * cos(r))
            let ux = (uv.x - pose.anchor.x) * Double(source.width)
            let uy = (uv.y - pose.anchor.y) * Double(source.height)
            var sx = pose.scale.x, sy = pose.scale.y
            let scalesX: Bool
            let scalesY: Bool
            if case .edge(let i) = handle { scalesX = i == 1 || i == 3; scalesY = i == 0 || i == 2 } else { scalesX = true; scalesY = true }
            if scalesX, abs(ux) > 1e-6 { sx = local.x / ux }
            if scalesY, abs(uy) > 1e-6 { sy = local.y / uy }
            if proportional, case .corner = handle, abs(pose.scale.x) > 1e-9 {
                // Follow whichever axis moved further, keep the starting aspect.
                let aspect = pose.scale.y / pose.scale.x
                if abs(sx - pose.scale.x) >= abs(sy - pose.scale.y) { sy = sx * aspect } else { sx = sy / aspect }
            }
            result.scale = CGPoint(x: max(sx, 0.001), y: max(sy, 0.001))
        }
        return result
    }

    /// The traditional action-safe (90%) and title-safe (80%) areas, as rects in frame pixels.
    public static func safeAreas(frame: PixelSize) -> (action: CGRect, title: CGRect) {
        let full = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        return (full.insetBy(dx: full.width * 0.05, dy: full.height * 0.05), full.insetBy(dx: full.width * 0.1, dy: full.height * 0.1))
    }
}
