import CoreGraphics
import CoreVideo
import Foundation
import KinemaCore
import Testing

enum RenderFixtures {
    static func yuv(size: PixelSize, tenBit: Bool, fullRange: Bool, y: Int, cb: Int, cr: Int,
                    horizontalRamp: Int = 0) throws -> CVPixelBuffer {
        let format = switch (tenBit, fullRange) {
        case (false, false): PixelFormats.yuv8
        case (true, false): PixelFormats.yuv10
        case (false, true): kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case (true, true): kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        }
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, size.width, size.height, format, attributes, &result)
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(result)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<2 {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let width = CVPixelBufferGetWidthOfPlane(buffer, plane)
            let height = CVPixelBufferGetHeightOfPlane(buffer, plane)
            for row in 0..<height {
                let line = base.advanced(by: row * stride)
                for x in 0..<width {
                    let yValue = y + horizontalRamp * x / width
                    if tenBit {
                        let words = line.assumingMemoryBound(to: UInt16.self)
                        if plane == 0 { words[x] = UInt16(yValue << 6) }
                        else {
                            words[2 * x] = UInt16(cb << 6)
                            words[2 * x + 1] = UInt16(cr << 6)
                        }
                    } else {
                        let bytes = line.assumingMemoryBound(to: UInt8.self)
                        if plane == 0 { bytes[x] = UInt8(yValue) }
                        else {
                            bytes[2 * x] = UInt8(cb)
                            bytes[2 * x + 1] = UInt8(cr)
                        }
                    }
                }
            }
        }
        return buffer
    }

    static func layer(_ color: RGBAColor, size: PixelSize, geometry: LayerGeometry = .identity,
                      opacity: Double = 1, blend: BlendMode = .normal, effects: [ResolvedEffect] = []) -> CompositionItem {
        .layer(CompositionLayer(clipID: UUID(), source: .solid(color), sourceSize: size, geometry: geometry,
                                opacity: opacity, blendMode: blend, effects: effects))
    }

    static func effect(_ id: String, _ params: [String: ParamValue] = [:]) -> ResolvedEffect {
        ResolvedEffect(instanceID: UUID(), typeID: id, params: params)
    }

    static func channels(_ frame: VideoFrame, x: Int, y: Int) throws -> [Int] {
        let pixel = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: x, y: y))
        return [Int(pixel.r), Int(pixel.g), Int(pixel.b), Int(pixel.a)]
    }

    // A deterministic asymmetric input with translucent regions, hard edges and gradients.
    static func pattern(size: PixelSize = .init(width: 96, height: 72)) throws -> VideoFrame {
        let buffer = try PixelBuffers.make(size: size)
        PixelBuffers.draw(into: buffer) { context in
            let w = Double(size.width), h = Double(size.height)
            context.clear(CGRect(x: 0, y: 0, width: w, height: h))
            for row in 0..<6 {
                for col in 0..<8 where (row + col) % 5 != 0 {
                    context.setFillColor(red: Double(col + 1) / 8, green: Double(6 - row) / 6,
                                         blue: Double((row + col) % 8) / 7, alpha: col % 3 == 0 ? 0.5 : 1)
                    context.fill(CGRect(x: Double(col) * w / 8, y: Double(row) * h / 6, width: w / 8, height: h / 6))
                }
            }
        }
        return VideoFrame(pixelBuffer: buffer, time: .zero)
    }

    static func bytes(_ frame: VideoFrame) throws -> Data {
        CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(frame.pixelBuffer))
        let stride = CVPixelBufferGetBytesPerRow(frame.pixelBuffer)
        var data = Data(capacity: frame.size.width * frame.size.height * 4)
        for y in 0..<frame.size.height {
            data.append(base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: frame.size.width * 4)
        }
        return data
    }
}
