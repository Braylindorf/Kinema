import PrismColorCore
import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import KinemaCore
import Metal

struct ScopeLayout: @unchecked Sendable {
    struct Key: Equatable {
        let kind: ScopeKind
        let size: PixelSize
        let grid: ScopeOptions.Graticule
    }
    let key: Key
    let binsX, binsY: Int
    /// Plot origin in top-left pixel coordinates followed by its width and height.
    let area: SIMD4<Float>
    let counts: any MTLBuffer
    let rgb: (any MTLBuffer)?
    var bytes: Int { counts.length + (rgb?.length ?? 0) + grid.allocatedSize }
    let grid: any MTLTexture
    let pool: CVPixelBufferPool

    init(_ key: Key, gpu: RenderDevice) throws {
        self.key = key
        let w = key.size.width
        let h = key.size.height
        let labeled = key.grid == .full && w >= 144 && h >= 80
        let left = labeled && key.kind != .vectorscope ? 34 : 0
        let bottom = labeled && key.kind == .histogram ? 18 : 0
        let top = labeled ? 8 : 0
        var pw = w - left
        var ph = h - bottom - top
        var x = left
        var y = top
        if key.kind == .vectorscope {
            let side = min(pw, ph)
            x += (pw - side) / 2
            y += (ph - side) / 2
            pw = side
            ph = side
        }
        area = .init(Float(x), Float(y), Float(pw), Float(ph))
        binsX = key.kind == .histogram ? 256 : min(key.kind == .vectorscope ? 512 : 768, max(1, pw / (key.kind == .rgbParade ? 3 : 1)))
        binsY = key.kind == .histogram ? 1 : min(512, ph)
        let n = key.kind == .histogram ? 1025 : binsX * binsY
        if key.kind == .waveform || key.kind == .rgbParade {
            guard let lanes = gpu.device.makeBuffer(length: 3 * n * 4, options: .storageModePrivate) else {
                throw KinemaError("Couldn't allocate the RGB scope bins.")
            }
            rgb = lanes
        } else { rgb = nil }
        guard let counts = gpu.device.makeBuffer(length: n * 4, options: .storageModePrivate) else {
            throw KinemaError("Couldn't allocate the scope bins.")
        }
        self.counts = counts
        let bg = try PixelBuffers.make(size: key.size)
        PixelBuffers.draw(into: bg) { ctx in
            ctx.setFillColor(gray: 0.055, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            guard key.grid != .none else { return }
            let rect = CGRect(
                x: CGFloat(x) + 0.5, y: CGFloat(h - y - ph) + 0.5, width: CGFloat(max(0, pw - 1)),
                height: CGFloat(max(0, ph - 1)))
            ScopeGrid.draw(key.kind, in: ctx, rect: rect, labels: labeled)
        }
        grid = try gpu.texture(for: bg, format: .bgra8Unorm)
        let attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferPixelFormatTypeKey: PixelFormats.bgra8,
            kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var p: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p) == kCVReturnSuccess, let p
        else {
            throw KinemaError("Couldn't create the scope picture pool.")
        }
        pool = p
    }
}

private enum ScopeGrid {
    static func draw(_ kind: ScopeKind, in ctx: CGContext, rect r: CGRect, labels: Bool) {
        func point(_ x: Double, _ y: Double) -> CGPoint {
            .init(x: r.minX + x * r.width, y: r.minY + y * r.height)
        }
        func line(_ a: CGPoint, _ b: CGPoint) {
            ctx.move(to: a)
            ctx.addLine(to: b)
            ctx.strokePath()
        }
        func label(_ s: String, _ p: CGPoint) {
            let attr: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 9, nil),
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.68, alpha: 1),
            ]
            ctx.textPosition = p
            CTLineDraw(
                CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attr)), ctx)
        }
        ctx.setLineWidth(0.75)
        ctx.setStrokeColor(gray: 0.28, alpha: 1)
        if kind == .vectorscope {
            for radius in [0.25, 0.5] {
                ctx.strokeEllipse(
                    in: r.insetBy(dx: r.width * (0.5 - radius), dy: r.height * (0.5 - radius)))
            }
            line(point(0, 0.5), point(1, 0.5))
            line(point(0.5, 0), point(0.5, 1))
            guard let scope = try? VideoScopes.Vectorscope(size: 512, matrix: .bt709) else { return }
            let direction = scope.skinToneDirection()
            line(point(0.5, 0.5), point(0.5 + 0.46 * direction.x, 0.5 + 0.46 * direction.y))
            for target in scope.targets(level: .percent75) {
                let name = String(describing: target.bar).prefix(1).uppercased()
                let p = point(0.5 + target.center.x, 0.5 + target.center.y)
                ctx.stroke(CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
                if labels { label(name, .init(x: p.x + 5, y: p.y - 3)) }
            }
        } else if kind == .histogram {
            for code in [0, 64, 128, 192, 255] {
                let x = Double(code) / 255
                line(point(x, 0), point(x, 1))
                if labels {
                    label("\(code)", CGPoint(x: min(r.maxX - 18, point(x, 0).x - 2), y: r.minY - 13))
                }
            }
            if labels { label("Code", CGPoint(x: 1, y: r.minY - 13)) }
        } else {
            for level in [0, 25, 50, 75, 100] {
                let y = Double(level) / 100
                line(point(0, y), point(1, y))
                if labels { label("\(level)", CGPoint(x: 5, y: max(1, point(0, y).y - 3))) }
            }
            if labels && r.height > 120 { label("IRE", CGPoint(x: 5, y: r.maxY - 17)) }
            if kind == .rgbParade {
                for x in [1.0 / 3, 2.0 / 3] { line(point(x, 0), point(x, 1)) }
            }
        }
    }
}
