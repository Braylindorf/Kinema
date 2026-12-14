import CoreGraphics
import CoreVideo
import Foundation
import KinemaCore
import Metal

/// Keeps the finished title artwork, keyed by its content and exact raster size.
final class TitleTextures: @unchecked Sendable {
    private struct Key: Hashable {
        var document: TitleDocument
        var size: PixelSize
    }

    struct Artwork {
        let texture: any MTLTexture
        let coverage: MTLScissorRect?
    }

    private struct Entry {
        var artwork: Artwork
        var bytes: Int
        var use: UInt64
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var bytes = 0
    private var serial: UInt64 = 0
    private let budget = min(Int(ProcessInfo.processInfo.physicalMemory / 128), 96 << 20)
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))

    init() {
        pressure.setEventHandler { [weak self] in self?.purge() }
        pressure.resume()
    }

    func texture(for document: TitleDocument, size: PixelSize, device: RenderDevice) throws -> any MTLTexture {
        try artwork(for: document, size: size, device: device).texture
    }

    func artwork(for document: TitleDocument, size: PixelSize, device: RenderDevice) throws -> Artwork {
        let key = Key(document: document, size: size)
        if let cached = lock.withLock({ touch(key) }) { return cached }
        // Rasterization may be expensive. Leave the lock available for cached titles on other threads.
        let buffer = try PixelBuffers.make(size: size)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.itur_709),
              let graphics = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size.width, height: size.height,
                                       bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                       space: colorSpace,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            throw KinemaError("Couldn't rasterize the title.")
        }
        graphics.clear(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        graphics.translateBy(x: 0, y: CGFloat(size.height))
        graphics.scaleBy(x: 1, y: -1)
        TitleLayout.draw(document, in: graphics, size: size)
        graphics.flush()
        let texture = try device.makeTexture(from: VideoFrame(pixelBuffer: buffer, time: .zero))
        let artwork = Artwork(texture: texture, coverage: Self.coverage(buffer, size: size))
        let cost = CVPixelBufferGetBytesPerRow(buffer) * size.height
        return lock.withLock {
            if let cached = touch(key) { return cached }
            guard cost <= budget else { return artwork }
            while bytes + cost > budget, let oldest = entries.min(by: { $0.value.use < $1.value.use }) {
                bytes -= oldest.value.bytes
                entries.removeValue(forKey: oldest.key)
            }
            entries[key] = Entry(artwork: artwork, bytes: cost, use: serial)
            bytes += cost
            return artwork
        }
    }

    private func touch(_ key: Key) -> Artwork? {
        serial &+= 1
        guard let artwork = entries[key]?.artwork else { return nil }
        entries[key]?.use = serial
        return artwork
    }

    /// The raster starts on the CPU. Scan its alpha once while it is locked and cached.
    private static func coverage(_ buffer: CVPixelBuffer, size: PixelSize) -> MTLScissorRect? {
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var minX = size.width, minY = size.height, maxX = -1, maxY = -1
        for y in 0..<size.height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<size.width where row[x] & 0xff00_0000 != 0 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else { return nil }
        // Include the adjacent texel touched by linear sampling.
        let x = max(0, minX - 1), y = max(0, minY - 1)
        return MTLScissorRect(x: x, y: y, width: min(size.width, maxX + 2) - x,
                              height: min(size.height, maxY + 2) - y)
    }

    private func purge() {
        lock.withLock {
            entries.removeAll()
            bytes = 0
        }
    }
}
