import CoreGraphics
import CoreText
import Foundation
import KinemaCore

/// Where a title's layers sit, and drawing them. The title editor uses `bounds` for selection handles;
/// the compositor uses `draw` (the Render workstream may cache the result as a texture).
public enum TitleLayout {
    /// The layer's box in the frame, normalized (0…1 on each axis, origin top-left), before rotation.
    public static func bounds(of layer: TitleLayer, frameSize: PixelSize) -> CGRect {
        guard !frameSize.isEmpty, let plan = layout(layer, size: frameSize) else { return .zero }
        let width = Double(frameSize.width), height = Double(frameSize.height)
        return CGRect(x: layer.position.x + plan.bounds.minX / width,
                      y: layer.position.y + plan.bounds.minY / height,
                      width: plan.bounds.width / width, height: plan.bounds.height / height)
    }

    /// Draws the title into a y-down context covering `size` pixels.
    public static func draw(_ document: TitleDocument, in context: CGContext, size: PixelSize) {
        guard !size.isEmpty else { return }
        let width = Double(size.width), height = Double(size.height)
        for layer in document.layers {
            guard layer.opacity > 0, let plan = layout(layer, size: size) else { continue }
            context.saveGState()
            context.translateBy(x: layer.position.x * width, y: layer.position.y * height)
            context.rotate(by: layer.rotation * .pi / 180)
            context.setAlpha(min(layer.opacity, 1))
            if layer.shadowColor.alpha > 0 {
                context.setShadow(offset: CGSize(width: layer.shadowOffset.x * height, height: -layer.shadowOffset.y * height),
                                  blur: max(0, layer.shadowBlur * height), color: cgColor(layer.shadowColor))
            }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            if let path = plan.path {
                context.addPath(path)
                context.setFillColor(cgColor(layer.fill))
                let stroke = max(0, layer.strokeWidth * height)
                if stroke > 0 {
                    context.setStrokeColor(cgColor(layer.strokeColor))
                    context.setLineWidth(stroke)
                    context.drawPath(using: .fillStroke)
                } else {
                    context.fillPath()
                }
            } else {
                if layer.backgroundColor.alpha > 0 {
                    context.setFillColor(cgColor(layer.backgroundColor))
                    context.fill(plan.box.insetBy(dx: -plan.padding, dy: -plan.padding))
                }
                context.textMatrix = .identity
                context.scaleBy(x: 1, y: -1)
                for (line, point) in plan.lines {
                    context.textPosition = CGPoint(x: point.x, y: -point.y)
                    CTLineDraw(line, context)
                }
            }
            context.endTransparencyLayer()
            context.restoreGState()
        }
    }

    private struct Layout {
        let box: CGRect
        let bounds: CGRect
        var lines: [(CTLine, CGPoint)] = []
        var padding: CGFloat = 0
        var path: CGPath? = nil
    }

    private static func layout(_ layer: TitleLayer, size: PixelSize) -> Layout? {
        let height = Double(size.height)
        let stroke = max(0, layer.strokeWidth * height) / 2
        switch layer.kind {
        case .text(let text):
            guard !text.isEmpty else { return nil }
            let framesetter = CTFramesetterCreateWithAttributedString(attributedString(text, layer: layer, frameHeight: height))
            let wrap = layer.size.x * Double(size.width)
            let all = CFRange(location: 0, length: 0)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter, all, nil,
                CGSize(width: wrap > 0 ? wrap : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude), nil
            )
            let lineWidth = wrap > 0 ? wrap : max(1, ceil(suggested.width) + 0.01)
            let frameHeight = ceil(suggested.height + max(layer.fontSize * height, 1) * 4)
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: lineWidth, height: frameHeight), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, all, path, nil)
            guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return nil }
            var origins = Array(repeating: CGPoint.zero, count: lines.count)
            origins.withUnsafeMutableBufferPointer {
                if let address = $0.baseAddress { CTFrameGetLineOrigins(frame, all, address) }
            }
            var box = CGRect.null
            var ink = CGRect.null
            for (line, origin) in zip(lines, origins) {
                var ascent: CGFloat = 0, descent: CGFloat = 0
                let advance = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                box = box.union(CGRect(x: origin.x, y: frameHeight - origin.y - ascent, width: advance, height: ascent + descent))
                let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                ink = ink.union(CGRect(x: origin.x + glyphs.minX, y: frameHeight - origin.y - glyphs.maxY,
                                       width: glyphs.width, height: glyphs.height))
            }
            if wrap > 0 { box = CGRect(x: 0, y: box.minY, width: lineWidth, height: box.height) }
            let padding = layer.backgroundColor.alpha > 0 ? max(0, layer.backgroundPadding * height) : 0
            let extent = box.insetBy(dx: -padding, dy: -padding).union(ink.insetBy(dx: -stroke, dy: -stroke))
            let x = -box.midX, y = -box.midY
            return Layout(box: box.offsetBy(dx: x, dy: y), bounds: extent.offsetBy(dx: x, dy: y),
                          lines: zip(lines, origins).map { line, origin in
                              (line, CGPoint(x: origin.x + x, y: frameHeight - origin.y + y))
                          }, padding: padding)
        case .rectangle, .ellipse:
            let width = layer.size.x * Double(size.width), shapeHeight = layer.size.y * height
            guard width > 0, shapeHeight > 0 else { return nil }
            let rect = CGRect(x: -width / 2, y: -shapeHeight / 2, width: width, height: shapeHeight)
            let path: CGPath
            if case .rectangle(let radius) = layer.kind {
                path = CGPath(roundedRect: rect, cornerWidth: min(max(0, radius * height), rect.width / 2),
                              cornerHeight: min(max(0, radius * height), rect.height / 2), transform: nil)
            } else {
                path = CGPath(ellipseIn: rect, transform: nil)
            }
            return Layout(box: rect, bounds: rect.insetBy(dx: -stroke, dy: -stroke), path: path)
        }
    }

    private static func attributedString(_ string: String, layer: TitleLayer, frameHeight: Double) -> NSAttributedString {
        let pointSize = max(layer.fontSize * frameHeight, 1)
        var font = layer.fontName.isEmpty ? (CTFontCreateUIFontForLanguage(.system, pointSize, nil) ?? CTFontCreateWithName("Helvetica" as CFString, pointSize, nil))
                                          : CTFontCreateWithName(layer.fontName as CFString, pointSize, nil)
        var traits: CTFontSymbolicTraits = []
        if layer.isBold { traits.insert(.traitBold) }
        if layer.isItalic { traits.insert(.traitItalic) }
        if !traits.isEmpty, let styled = CTFontCreateCopyWithSymbolicTraits(font, pointSize, nil, traits, traits) { font = styled }
        var alignment: CTTextAlignment = switch layer.alignment {
        case .left: .left
        case .center: .center
        case .right: .right
        }
        var lineHeight = CGFloat(max(0.1, layer.lineSpacing))
        let paragraph = withUnsafeBytes(of: &alignment) { alignmentBytes in
            withUnsafeBytes(of: &lineHeight) { lineBytes in
                CTParagraphStyleCreate([
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignmentBytes.baseAddress!),
                    CTParagraphStyleSetting(spec: .lineHeightMultiple, valueSize: MemoryLayout<CGFloat>.size, value: lineBytes.baseAddress!),
                ], 2)
            }
        }
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): cgColor(layer.fill),
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
            NSAttributedString.Key(kCTKernAttributeName as String): layer.tracking / 1000 * pointSize,
        ]
        if layer.strokeWidth > 0 {
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = cgColor(layer.strokeColor)
            // Negative = stroke and fill. The value is a percentage of the font size.
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -layer.strokeWidth * frameHeight / pointSize * 100
        }
        return NSAttributedString(string: string, attributes: attributes)
    }

    private static let workingSpace = CGColorSpace(name: CGColorSpace.itur_709)

    private static func cgColor(_ color: RGBAColor) -> CGColor {
        workingSpace.flatMap { CGColor(colorSpace: $0, components: [color.red, color.green, color.blue, color.alpha]) }
            ?? CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }
}
