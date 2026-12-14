import PrismColorCore
import PrismColorVideo
import CoreVideo
import Foundation
import KinemaCore

/// Core Video recycles output surfaces when the last viewer/export consumer releases its frame.
final class OutputPools: @unchecked Sendable {
    private struct Key: Equatable {
        var size: PixelSize
        var format: OSType
    }

    private let lock = NSLock()
    private var pools: [(Key, CVPixelBufferPool)] = []
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))

    init() {
        pressure.setEventHandler { [weak self] in self?.flush() }
        pressure.resume()
    }

    func make(size: PixelSize, highPrecision: Bool) throws -> CVPixelBuffer {
        try make(size: size, format: highPrecision ? PixelFormats.rgba16Float : PixelFormats.bgra8)
    }

    func make(size: PixelSize, format: OSType) throws -> CVPixelBuffer {
        let key = Key(size: size, format: format)
        let pool = try lock.withLock {
            if let index = pools.firstIndex(where: { $0.0 == key }) {
                let entry = pools.remove(at: index)
                pools.append(entry)
                return entry.1
            }
            var pool: CVPixelBufferPool?
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: size.width, kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferPixelFormatTypeKey: key.format,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            let settings = [kCVPixelBufferPoolMaximumBufferAgeKey: 1.0] as CFDictionary
            guard CVPixelBufferPoolCreate(nil, settings, attributes as CFDictionary, &pool) == kCVReturnSuccess,
                  let pool else { throw KinemaError("Couldn't create the output picture pool.") }
            if pools.count == 4 { pools.removeFirst() }
            pools.append((key, pool))
            return pool
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
            throw KinemaError("Couldn't allocate the output picture.")
        }
        let planar = CVPixelBufferIsPlanar(buffer)
        var signal = try Rec709ExportTagging.bt709.export(
            range: planar ? .narrow : .full, chromaLocation: planar ? .center : nil).signal
        if !planar { signal.matrix = .identity }
        // The pool can recycle a surface after the encoder has added its own attachments.
        try VideoColorBridge.setMetadata(VideoColorMetadata(signal: signal), on: buffer)
        return buffer
    }

    private func flush() {
        lock.withLock {
            for (_, pool) in pools { CVPixelBufferPoolFlush(pool, .excessBuffers) }
        }
    }
}
