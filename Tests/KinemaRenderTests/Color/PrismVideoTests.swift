import CoreVideo
import Foundation
import KinemaCore
import PrismColorCore
import PrismColorVideo
import Testing
@testable import KinemaRender

struct PrismVideoTests {
    @Test func levelsPreserveUntouchedHeadroomAndReversedOutput() async throws {
        try await ColorFixture.expectPixel("color.levels", [
            "redGamma": .number(2), "redOutBlack": .number(1), "redOutWhite": .number(0)
        ], .init(0.0625, -0.1, 1.25), .init(0.75, -0.1, 1.25), alpha: 0.5)
    }

    @Test func legacyCurveKeepsItsEndpoints() async throws {
        var points = (0...64).map { CurvePoint(x: Double($0) / 64, y: 1 - Double($0) / 64) }
        points.append(.init(x: 0.5, y: 0.5))
        try await ColorFixture.expectPixel("color.curves", ["master": .curve(points)],
                                           .init(0, 0.25, 1), .init(1, 0.75, 0))
    }

    @Test func combinedShaperAndCube() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".cube")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = """
        LUT_1D_SIZE 2
        LUT_3D_SIZE 2
        1 1 1
        0 0 0
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        try text.write(to: url, atomically: true, encoding: .utf8)
        try await ColorFixture.expectPixel("color.lut", ["file": .text(url.path)], .init(0.75, 0.5, 0.25),
                                           .init(0.25, 0.5, 0.75), alpha: 0.5)
    }

    @Test func outputTagsMatchStorage() throws {
        let pools = OutputPools()
        for format in [PixelFormats.bgra8, PixelFormats.rgba16Float, PixelFormats.yuv8, PixelFormats.yuv10] {
            let buffer = try pools.make(size: .init(width: 64, height: 64), format: format)
            let signal = try VideoColorBridge.metadata(of: buffer).signal
            let rgb = !CVPixelBufferIsPlanar(buffer)
            #expect(signal.primaries == .bt709 && signal.transfer == .bt709)
            #expect(signal.matrix == (rgb ? .identity : .bt709))
            #expect(signal.range == (rgb ? .full : .narrow))
            #expect(signal.chromaLocation == (rgb ? nil : .center))
        }
    }

    @Test(arguments: [false, true])
    func encoderPlanesMatchPrism(tenBit: Bool) async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 64, height: 64)
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let buffer = try RenderFixtures.yuv(size: size, tenBit: false, fullRange: false, y: 117, cb: 97, cr: 155)
        let sources = SourceFrames([request: VideoFrame(pixelBuffer: buffer, time: .zero)])
        let grade = RenderFixtures.effect("color.lumetri", ["saturation": .number(0.7)])
        let layer = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size, effects: [grade])
        // A transition at its first frame forces the standalone grade and working texture route.
        let side = CompositionTransition(transitionID: UUID(), typeID: BuiltIn.crossDissolve,
                                         progress: 0, from: layer, to: nil)
        let matrix = try YCbCr(matrix: .bt709)
        let input = try VideoRangeTransform(range: .narrow, packing: .native(bits: 8))
        let rgb = matrix.decode(input.decode(SIMD3(117, 97, 155) / 255))
        let correction = try PrimaryGrade(encoding: PrismGrade.working, contrastMode: .codeValues,
                                          saturation: 0.7, luminanceWeights: ZoneMasks.rec709Luminance)
        let output = try VideoRangeTransform(range: .narrow, packing: tenBit ? .msbPacked(bits: 10) : .native(bits: 8))
        let expected = try output.quantize(matrix.encode(correction.evaluate(rgb)))
        for item in [CompositionItem.layer(layer), .transition(side)] {
            let frame = try await compositor.renderForEncoding(.init(time: .zero, size: size, items: [item]),
                                                               sources: sources, options: .init(), tenBit: tenBit)
            let pixels = frame.pixelBuffer
            try #require(CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            for i in 0..<3 {
                let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixels, i == 0 ? 0 : 1))
                let index = i == 2 ? 1 : 0
                let word = tenBit ? Int(base.assumingMemoryBound(to: UInt16.self)[index])
                                  : Int(base.assumingMemoryBound(to: UInt8.self)[index])
                if tenBit { #expect(word & 63 == 0) }
                let sample = tenBit ? word >> 6 : word
                #expect(abs(sample - expected[i]) <= 1)
            }
        }
    }

    @Test func hdrToSDRMatchesPrism() async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 8, height: 8)
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let layer = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size)
        let composition = FrameComposition(time: .zero, size: size, items: [.layer(layer)])
        for transfer in [KinemaCore.TransferFunction.pq, .hlg] {
            let map = try BT2390ToneMap(sourcePeak: transfer == .pq ? 10000 : 1000, targetPeak: 100)
            let code = 0.625
            let buffer = try ColorFixture.frame(size) { _, _ in SIMD4(0.625, 0.625, 0.625, 1) }.pixelBuffer
            let color = ColorInfo(primaries: .rec2020, transfer: transfer, matrix: .rec2020, isFullRange: true)
            let input = VideoFrame(pixelBuffer: buffer, time: .zero, color: color)
            let output = try await compositor.render(composition, sources: .init([request: input]))
            let nits = transfer == .pq ? RGB(repeating: PrismColorCore.TransferFunction.pq.decode(code))
                : HLGDisplay.display(RGB(repeating: PrismColorCore.TransferFunction.hlg.decode(code)), peak: 1000, gamma: 1.2)
            let target = PrismColorCore.TransferFunction.bt709.encode(map.apply(nits).x / 100)
            let actual = try ColorFixture.pixel(output, 4, 4)
            #expect(abs(actual.x - target) <= 1.1 / 255)
        }
    }
}
