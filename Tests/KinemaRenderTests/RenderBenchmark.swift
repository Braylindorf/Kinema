import CoreVideo
import Foundation
import IOSurface
import KinemaCore
import Synchronization
import Testing
@testable import KinemaRender

@Suite struct RenderBenchmark {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_RENDER_BENCH"] == "1"))
    func releaseCompositing() async throws {
        let device = try RenderDevice.shared()
        let compositor = try Compositor()
        let start = ProcessInfo.processInfo.systemUptime
        try await compositor.warmUp()
        print("Render device \(device.device.name), cold W3 pipeline warm-up \((ProcessInfo.processInfo.systemUptime - start) * 1_000) ms")
        for (name, size, ten, count) in [
            ("R1-like", PixelSize.hd1080, false, 3), ("R4K-like", PixelSize.uhd4K, true, 1),
        ] {
            var layers: [CompositionItem] = []
            var sources = SourceFrames()
            for i in 0..<count {
                let request = MediaFrameRequest(assetID: UUID(), time: .zero)
                let multiplier = ten ? 4 : 1
                sources[request] = VideoFrame(pixelBuffer: try RenderFixtures.yuv(
                    size: size, tenBit: ten, fullRange: false, y: (70 + i * 20) * multiplier,
                    cb: (110 + 8 * i) * multiplier, cr: (145 - i * 5) * multiplier, horizontalRamp: 80 * multiplier
                ), time: .zero)
                var effects = [RenderFixtures.effect("color.lumetri", [
                    "exposure": .number(0.35), "saturation": .number(1.12),
                ])]
                if i == 1 { effects.append(RenderFixtures.effect("blur.gaussian", ["radius": .number(12)])) }
                layers.append(.layer(.init(clipID: UUID(), source: .media(request), sourceSize: size,
                                          opacity: i == 0 ? 1 : 0.57, effects: effects)))
            }
            if count == 3 {
                var label = TitleLayer.text("Kinema")
                label.isBold = true
                layers.append(.layer(.init(clipID: UUID(), source: .title(.init(layers: [label])), sourceSize: size)))
            }
            let composition = FrameComposition(time: .zero, size: size, items: layers)
            let options = RenderOptions()
            for _ in 0..<12 { _ = try await compositor.render(composition, sources: sources, options: options) }
            let before = device.textures.allocations
            let samples = Mutex([(Double, Double)]())
            var surfaces = Set<IOSurfaceID>()
            for _ in 0..<200 {
                let frame = try await compositor.renderMeasured(composition, sources: sources, options: options) { cpu, gpu in
                    samples.withLock { $0.append((cpu * 1_000, gpu * 1_000)) }
                }
                if let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer) {
                    surfaces.insert(IOSurfaceGetID(surface.takeUnretainedValue()))
                }
            }
            let times = samples.withLock { $0 }
            func percentile(_ key: (Double, Double) -> Double, _ index: Int) -> Double {
                times.map { key($0.0, $0.1) }.sorted()[index]
            }
            let cpu = [percentile({ cpu, _ in cpu }, 100), percentile({ cpu, _ in cpu }, 190)]
            let gpu = [percentile({ _, gpu in gpu }, 100), percentile({ _, gpu in gpu }, 190)]
            print("\(name) 200 frames, CPU encode p50/p95 \(cpu) ms, GPU p50/p95 \(gpu) ms, new scratch textures \(device.textures.allocations - before), output IOSurface IDs \(surfaces.count)")
            #expect(times.allSatisfy { $0.1 > 0 })
        }
    }
}
