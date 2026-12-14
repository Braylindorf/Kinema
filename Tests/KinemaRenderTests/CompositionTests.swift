import CoreGraphics
import CoreVideo
import Foundation
import KinemaCore
import Testing
@testable import KinemaRender

@Suite struct CompositionTests {
    private let size = PixelSize(width: 96, height: 64)

    @Test func yuvMatricesAndRangesWithinOneCodeValue() async throws {
        let compositor = try Compositor()
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let layer = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size)
        let composition = FrameComposition(time: .zero, size: size, items: [.layer(layer)])
        let coefficients: [(YCbCrMatrix, Double, Double)] = [(.rec601, 0.299, 0.114), (.rec709, 0.2126, 0.0722), (.rec2020, 0.2627, 0.0593)]
        for tenBit in [false, true] {
            let q = tenBit ? 4 : 1
            for full in [false, true] {
                let codes = (129 * q + (tenBit ? 1 : 0), 94 * q, 163 * q)
                let yuv = try RenderFixtures.yuv(size: size, tenBit: tenBit, fullRange: full, y: codes.0, cb: codes.1, cr: codes.2)
                let maxCode = tenBit ? 1023.0 : 255.0
                let y = Double(codes.0 - (full ? 0 : 16 * q)) / (full ? maxCode : Double(219 * q))
                let cb = Double(codes.1 - 128 * q) / (full ? maxCode : Double(224 * q))
                let cr = Double(codes.2 - 128 * q) / (full ? maxCode : Double(224 * q))
                for (matrix, kr, kb) in coefficients {
                    let source = VideoFrame(pixelBuffer: yuv, time: .zero, color: ColorInfo(matrix: matrix, isFullRange: full))
                    let frame = try await compositor.render(composition, sources: .init([request: source]))
                    let r = y + 2 * (1 - kr) * cr
                    let b = y + 2 * (1 - kb) * cb
                    let g = (y - kr * r - kb * b) / (1 - kr - kb)
                    let expected = [r, g, b, 1].map { Int(($0 * 255).rounded()) }
                    for xy in [(12, 12), (13, 14), (14, 11), (15, 12)] {
                        let actual = try RenderFixtures.channels(frame, x: xy.0, y: xy.1)
                        #expect(zip(actual, expected).allSatisfy { abs($0 - $1) <= 1 }, "\(matrix) \(tenBit) \(full) \(actual) \(expected)")
                    }
                }
            }
        }
    }

    @Test func clockwiseSourceRotationMapsCorners() async throws {
        let source = try RenderFixtures.pattern(size: .init(width: 48, height: 32))
        let compositor = try Compositor()
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let x = 9, y = 12
        let original = try RenderFixtures.channels(source, x: x, y: y)
        for (degrees, targetX, targetY) in [(90, 31 - y, x), (180, 47 - x, 31 - y), (270, y, 47 - x)] {
            let frame = VideoFrame(pixelBuffer: source.pixelBuffer, time: .zero, rotationDegrees: degrees)
            let size = degrees == 180 ? source.size : PixelSize(width: 32, height: 48)
            let layer = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size)
            let result = try await compositor.render(.init(time: .zero, size: size, items: [.layer(layer)]),
                                                     sources: .init([request: frame]))
            let actual = try RenderFixtures.channels(result, x: targetX, y: targetY)
            #expect(zip(actual, original).allSatisfy { abs($0 - $1) <= 1 })
        }
    }

    @Test func cropAnchorAndRotationAgreeAtHalfScale() async throws {
        let compositor = try Compositor()
        let color = RGBAColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        var g = LayerGeometry()
        g.positionX = 0.75
        g.positionY = 0.25
        g.anchorX = 0
        g.anchorY = 0
        g.rotation = 90
        g.scaleX = 0.5
        g.scaleY = 0.5
        g.cropLeft = 0.25
        let composition = FrameComposition(time: .zero, size: size, background: .clear,
                                           items: [RenderFixtures.layer(color, size: size, geometry: g)])
        for scale in [1.0, 0.5] {
            let frame = try await compositor.render(composition, sources: .init(), options: .init(scale: scale))
            let inside = try RenderFixtures.channels(frame, x: Int(62 * scale), y: Int(38 * scale))
            let cropped = try RenderFixtures.channels(frame, x: Int(62 * scale), y: Int(20 * scale))
            let right = try RenderFixtures.channels(frame, x: Int(78 * scale), y: Int(38 * scale))
            #expect(inside[0] == inside[3] && abs(inside[0] - 128) <= 1)
            #expect(cropped == [0, 0, 0, 0])
            #expect(right == [0, 0, 0, 0])
        }
    }

    @Test func nestedAdjustmentAndMissingSource() async throws {
        let compositor = try Compositor()
        let red = RGBAColor(red: 1, green: 0, blue: 0)
        let inner = FrameComposition(time: .zero, size: size, items: [RenderFixtures.layer(red, size: size)])
        let nested = CompositionLayer(clipID: UUID(), source: .nested(inner), sourceSize: size)
        let missing = CompositionLayer(clipID: UUID(), source: .media(.init(assetID: UUID(), time: .zero)), sourceSize: size)
        let adjustment = CompositionLayer(clipID: UUID(), source: .adjustment, sourceSize: size, opacity: 0.25,
                                          effects: [RenderFixtures.effect("stylize.invert")])
        let composition = FrameComposition(time: .zero, size: size, items: [.layer(nested), .layer(missing), .layer(adjustment)])
        let frame = try await compositor.render(composition, sources: .init())
        let pixel = try RenderFixtures.channels(frame, x: 20, y: 20)
        #expect(zip(pixel, [191, 64, 64, 255]).allSatisfy { abs($0 - $1) <= 1 })
    }

    @Test func matteFollowsGeometryOfTheLowerLayer() async throws {
        let compositor = try Compositor()
        var g = LayerGeometry()
        g.scaleX = 0.5
        g.positionX = 0.25
        let red = RGBAColor(red: 1, green: 0, blue: 0)
        let lower = RenderFixtures.layer(.white, size: size, geometry: g, opacity: 0.5)
        let upper = RenderFixtures.layer(red, size: size, effects: [RenderFixtures.effect("matte.track")])
        let frame = try await compositor.render(.init(time: .zero, size: size, background: .clear, items: [lower, upper]), sources: .init())
        let included = try RenderFixtures.channels(frame, x: 15, y: 15)
        #expect(zip(included, [191, 64, 64, 191]).allSatisfy { abs($0 - $1) <= 1 })
        #expect(try RenderFixtures.channels(frame, x: 70, y: 15) == [0, 0, 0, 0])
    }

    @Test func oddEmptyAndHighPrecisionOutputs() async throws {
        let compositor = try Compositor()
        for (size, expected) in [(PixelSize(width: 49, height: 37), PixelSize(width: 50, height: 38)),
                                 (PixelSize(width: 0, height: 0), PixelSize(width: 2, height: 2))] {
            let composition = FrameComposition(time: .zero, size: size, background: .white)
            let frame = try await compositor.render(composition, sources: .init(), options: .init(highPrecision: true))
            #expect(frame.size == expected)
            #expect(frame.pixelFormat == PixelFormats.rgba16Float)
            #expect(CVPixelBufferGetIOSurface(frame.pixelBuffer) != nil)
            #expect(CVBufferCopyAttachment(frame.pixelBuffer, kCVImageBufferColorPrimariesKey, nil) as? String
                    == kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
            CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
            let pixel = try #require(CVPixelBufferGetBaseAddress(frame.pixelBuffer)).assumingMemoryBound(to: Float16.self)
            #expect(pixel[0] == 1 && pixel[3] == 1)
        }
        await #expect(throws: KinemaError.self) {
            try await compositor.render(.init(time: .zero, size: size), sources: .init(), options: .init(scale: .infinity))
        }
    }

    @Test func downscaledCheckerHasStableAreaAverage() async throws {
        let compositor = try Compositor()
        let input = PixelSize(width: 128, height: 128)
        let output = PixelSize(width: 32, height: 32)
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let buffer = try PixelBuffers.make(size: input)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        if let base {
            for y in 0..<input.height {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
                for x in 0..<input.width { row[x] = (x + y).isMultiple(of: 2) ? 0xff00_0000 : 0xffff_ffff }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        try #require(base != nil)
        var geometry = LayerGeometry()
        geometry.scaleX = 0.25
        geometry.scaleY = 0.25
        let source = VideoFrame(pixelBuffer: buffer, time: .zero)
        let layer = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: input, geometry: geometry)
        let frame = try await compositor.render(.init(time: .zero, size: output, items: [.layer(layer)]), sources: .init([request: source]))
        let channels = try RenderFixtures.bytes(frame)
        #expect(channels.enumerated().allSatisfy { index, value in
            index % 4 == 3 ? value == 255 : value == 127 || value == 128
        })
    }

    @Test func rgbTransferDecodesAndAssociatesStraightAlpha() async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 8, height: 8)
        let buffer = try PixelBuffers.make(size: size)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)
        if let base {
            for y in 0..<size.height {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt32.self)
                for x in 0..<size.width { row[x] = 0x8080_8080 }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        try #require(base != nil)
        CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelModeKey, kCVImageBufferAlphaChannelMode_StraightAlpha, .shouldPropagate)
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let layer = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size)
        let composition = FrameComposition(time: .zero, size: size, background: .clear, items: [.layer(layer)])
        let source = VideoFrame(pixelBuffer: buffer, time: .zero, color: .sRGB)
        let frame = try await compositor.render(composition, sources: .init([request: source]))
        let pixel = try RenderFixtures.channels(frame, x: 3, y: 3)
        let straight = 128.0 / 255
        let linear = pow((straight + 0.055) / 1.055, 2.4)
        let working = 1.099 * pow(linear, 0.45) - 0.099
        let expected = Int((working * 128).rounded())
        #expect(pixel[3] == 128 && pixel.prefix(3).allSatisfy { abs($0 - expected) <= 1 })
    }

    @Test func transitionOnAFreeEdgeShowsUnderlyingLayer() async throws {
        let compositor = try Compositor()
        let background = RenderFixtures.layer(RGBAColor(red: 0, green: 0, blue: 1), size: size)
        let foreground = CompositionLayer(clipID: UUID(), source: .solid(RGBAColor(red: 1, green: 0, blue: 0)), sourceSize: size)
        let transition = CompositionTransition(transitionID: UUID(), typeID: BuiltIn.crossDissolve, progress: 0.5,
                                               from: nil, to: foreground)
        let composition = FrameComposition(time: .zero, size: size, items: [background, .transition(transition)])
        let frame = try await compositor.render(composition, sources: .init())
        let pixel = try RenderFixtures.channels(frame, x: 17, y: 21)
        #expect(zip(pixel, [128, 0, 128, 255]).allSatisfy { abs($0 - $1) <= 1 })
    }

    @Test func overlappingRendersRetainTheirOwnOutput() async throws {
        let compositor = try Compositor()
        let red = RGBAColor(red: 1, green: 0, blue: 0)
        let green = RGBAColor(red: 0, green: 1, blue: 0)
        async let first = compositor.render(.init(time: .zero, size: size, background: red), sources: .init())
        async let second = compositor.render(.init(time: .zero, size: size, background: green), sources: .init())
        #expect(try await RenderFixtures.channels(first, x: 1, y: 1) == [255, 0, 0, 255])
        #expect(try await RenderFixtures.channels(second, x: 1, y: 1) == [0, 255, 0, 255])
    }
}
