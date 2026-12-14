// OWNER: Timeline workstream. Clip names, badges and symbols rasterized once with Core Text into one
// alpha-only texture (shelf packing), so a frame draws text as tinted quads and lays out nothing.
import AppKit
import CoreText
import Metal

@MainActor
final class LabelAtlas {
    enum Style: UInt8 { case name, badge, symbol, readout }

    struct Key: Hashable {
        var text: String
        var style: Style
        /// Device pixels per point, ×100 (so the key is exact).
        var scale: Int
    }

    struct Entry {
        /// Texture coordinates.
        var uv: SIMD4<Float>
        /// Size in device pixels.
        var width: Float
        var height: Float
        /// Distance from the top of the entry to the text baseline, device pixels.
        var baseline: Float
    }

    static let width = 2048
    static let height = 2048
    let texture: (any MTLTexture)?
    private var entries: [Key: Entry] = [:]
    private var cursorX = 0
    private var cursorY = 0
    private var rowHeight = 0
    /// Bumps when the atlas is cleared (entries handed out earlier are invalid).
    private(set) var generation = 0
    private(set) var rasterizedCount = 0

    init(device: any MTLDevice) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: Self.width, height: Self.height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        texture = device.makeTexture(descriptor: descriptor)
    }

    static func font(_ style: Style, scale: CGFloat) -> NSFont {
        switch style {
        case .name: NSFont.systemFont(ofSize: 11 * scale, weight: .medium)
        case .badge: NSFont.monospacedDigitSystemFont(ofSize: 9 * scale, weight: .semibold)
        case .symbol: NSFont.systemFont(ofSize: 9 * scale, weight: .semibold)
        // The drag readout's characters, one entry each (its text changes on every mouse move).
        case .readout: NSFont.monospacedDigitSystemFont(ofSize: 10 * scale, weight: .regular)
        }
    }

    /// The entry for `text`, rasterizing it on first use. Nil when it can't fit even in an empty atlas.
    func entry(_ text: String, style: Style, scale: CGFloat) -> Entry? {
        let key = Key(text: text, style: style, scale: Int((scale * 100).rounded()))
        if let entry = entries[key] { return entry }
        return rasterize(key, scale: scale)
    }

    func reset() {
        entries.removeAll(keepingCapacity: true)
        cursorX = 0
        cursorY = 0
        rowHeight = 0
        generation += 1
    }

    private func rasterize(_ key: Key, scale: CGFloat) -> Entry? {
        guard let texture else { return nil }
        let image: (bytes: [UInt8], width: Int, height: Int, baseline: Int)?
        if key.style == .symbol { image = Self.renderSymbol(key.text, scale: scale) }
        else { image = Self.renderText(key.text, font: Self.font(key.style, scale: scale), maxWidth: Int(900 * scale)) }
        guard let image, image.width > 0, image.height > 0, image.width <= Self.width else { return nil }
        if cursorX + image.width > Self.width {
            cursorX = 0
            cursorY += rowHeight + 1
            rowHeight = 0
        }
        if cursorY + image.height > Self.height {
            // Full: start over. Entries this frame already placed stay valid until the next frame
            // (the generation tells the scene builder to rebuild).
            reset()
        }
        let x = cursorX
        let y = cursorY
        image.bytes.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(x, y, image.width, image.height), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: image.width)
        }
        cursorX += image.width + 1
        rowHeight = max(rowHeight, image.height)
        let w = Float(Self.width)
        let h = Float(Self.height)
        let entry = Entry(uv: SIMD4(Float(x) / w, Float(y) / h, Float(x + image.width) / w, Float(y + image.height) / h),
                          width: Float(image.width), height: Float(image.height), baseline: Float(image.baseline))
        entries[key] = entry
        rasterizedCount += 1
        return entry
    }

    private static func renderText(_ text: String, font: NSFont, maxWidth: Int) -> (bytes: [UInt8], width: Int, height: Int, baseline: Int)? {
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let measured = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let width = min(Int(ceil(measured)) + 2, maxWidth)
        let height = Int(ceil(ascent + descent)) + 2
        guard width > 2, height > 2 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            context.setShouldSmoothFonts(false)
            context.textPosition = CGPoint(x: 1, y: ceil(descent) + 1)
            CTLineDraw(line, context)
            return true
        }
        guard ok else { return nil }
        return (bytes, width, height, Int(ceil(ascent)) + 1)
    }

    private static func renderSymbol(_ name: String, scale: CGFloat) -> (bytes: [UInt8], width: Int, height: Int, baseline: Int)? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 9 * scale, weight: .semibold)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { return nil }
        let width = Int(ceil(image.size.width)) + 2
        let height = Int(ceil(image.size.height)) + 2
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: NSRect(x: 1, y: 1, width: image.size.width, height: image.size.height))
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard drawn else { return nil }
        var alpha = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) { alpha[index] = rgba[index * 4 + 3] }
        return (alpha, width, height, height - 1)
    }
}
