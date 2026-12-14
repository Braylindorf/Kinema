import Foundation
import KinemaCore
import Testing
@testable import KinemaRender

struct NativeGradeTests {
    @Test(arguments: [false, true], [-6.0, 0.8, 6.0])
    func fusedGradeMatchesSeparateConversionGradeAndBlend(blurred: Bool, exposure: Double) async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 96, height: 64)
        let time = FrameRate.fps30.time(ofFrame: 11)
        let request = MediaFrameRequest(assetID: UUID(), time: time)
        let backdrop = RGBAColor(red: 0.14, green: 0.20, blue: 0.11)
        for tenBit in [false, true] {
            let code = tenBit ? 4 : 1
            let buffer = try RenderFixtures.yuv(size: size, tenBit: tenBit, fullRange: false,
                                                y: 0, cb: 100 * code, cr: 166 * code, horizontalRamp: 255 * code)
            let sources = SourceFrames([request: VideoFrame(pixelBuffer: buffer, time: time)])
            for opacity in [1.0, 0.45] {
                var effects = [RenderFixtures.effect("color.lumetri", [
                    "exposure": .number(exposure), "contrast": .number(0.2),
                    "pivot": .number(0.4), "saturation": .number(1.28),
                ])]
                if blurred {
                    effects.append(RenderFixtures.effect("blur.gaussian", ["radius": .number(12), "repeatEdge": .bool(false)]))
                }
                let layer = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size,
                                             opacity: opacity, effects: effects)
                let side = CompositionTransition(transitionID: UUID(), typeID: BuiltIn.crossDissolve,
                                                 progress: 0, from: layer, to: nil)
                let native = try await compositor.render(.init(time: time, size: size, background: backdrop,
                                                                 items: [.layer(layer)]), sources: sources)
                let separate = try await compositor.render(.init(time: time, size: size, background: backdrop,
                                                                   items: [.transition(side)]), sources: sources)
                let (a, b) = try (RenderFixtures.bytes(native), RenderFixtures.bytes(separate))
                let deviation = zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 255
                #expect(deviation <= 1, "The fused \(tenBit ? 10 : 8)-bit path deviated by \(deviation) code values.")
            }
        }
    }
}
