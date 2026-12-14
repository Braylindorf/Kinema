// OWNER: lead (contract)
import CoreGraphics
import CoreVideo
import Foundation

/// Making and reading the pixel buffers frames travel in.
public enum PixelBuffers {
    /// A new IOSurface-backed, Metal-compatible buffer. For frames made one at a time (stills, tests);
    /// hot paths recycle buffers through a `CVPixelBufferPool` instead.
    public static func make(size: PixelSize, format: OSType = PixelFormats.bgra8) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, max(size.width, 1), max(size.height, 1), format,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw KinemaError("Couldn't allocate a \(size.width)×\(size.height) picture buffer.")
        }
        return buffer
    }

    /// Runs `body` with a Core Graphics context that draws straight into a `bgra8` buffer
    /// (origin bottom-left, as Core Graphics has it; premultiplied alpha, sRGB).
    public static func draw(into buffer: CVPixelBuffer, _ body: (CGContext) -> Void) {
        precondition(CVPixelBufferGetPixelFormatType(buffer) == PixelFormats.bgra8, "draw(into:) needs a BGRA buffer")
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: CVPixelBufferGetWidth(buffer),
                                      height: CVPixelBufferGetHeight(buffer), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        body(context)
    }

    /// A `bgra8` buffer holding `image`, scaled to `size` (default: the image's own size).
    public static func make(from image: CGImage, size: PixelSize? = nil) throws -> CVPixelBuffer {
        let size = size ?? PixelSize(width: image.width, height: image.height)
        let buffer = try make(size: size)
        draw(into: buffer) { context in
            context.clear(CGRect(x: 0, y: 0, width: size.width, height: size.height))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        return buffer
    }

    /// A copy of a `bgra8` buffer as an image (tests, thumbnails, snapshots). Nil for other formats.
    public static func cgImage(from buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == PixelFormats.bgra8 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let data = Data(bytes: base, count: bytesPerRow * height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: CVPixelBufferGetWidth(buffer), height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The straight 8-bit (red, green, blue, alpha) at a pixel of a `bgra8` buffer; x right, y down from
    /// the top-left. For tests.
    public static func pixel(in buffer: CVPixelBuffer, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        guard CVPixelBufferGetPixelFormatType(buffer) == PixelFormats.bgra8,
              x >= 0, y >= 0, x < CVPixelBufferGetWidth(buffer), y < CVPixelBufferGetHeight(buffer) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let p = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer) + x * 4).assumingMemoryBound(to: UInt8.self)
        return (p[2], p[1], p[0], p[3])
    }
}
