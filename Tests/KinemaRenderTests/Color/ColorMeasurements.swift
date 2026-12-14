import CoreGraphics
import Foundation
import ImageIO
import KinemaCore
@preconcurrency import Metal
import Testing

@testable import KinemaRender

@Suite struct ColorMeasurements {
    private func chart(_ size: PixelSize) throws -> VideoFrame {
        let bars: [SIMD3<Float>] = [
            .one, .init(1, 1, 0), .init(0, 1, 1), .init(0, 1, 0), .init(1, 0, 1), .init(1, 0, 0),
            .init(0, 0, 1), .zero,
        ]
        let skin: [SIMD3<Float>] = [
            .init(0.27, 0.16, 0.12), .init(0.46, 0.29, 0.21), .init(0.67, 0.45, 0.35),
            .init(0.84, 0.64, 0.53),
        ]
        return try ColorFixture.frame(size) { x, y in
            let t = Float(x) / Float(max(1, size.width - 1))
            switch y * 4 / size.height {
            case 0: return SIMD4(SIMD3(repeating: t), 1)
            case 1: return SIMD4(bars[min(7, x * 8 / size.width)] * 0.75, 1)
            case 2: return SIMD4(skin[min(3, x * 4 / size.width)], 1)
            default: return SIMD4(0.1 + 0.83 * t, 0.12 + 0.52 * t, 0.57 - 0.32 * t, 1)
            }
        }
    }

    @Test func chartsForInspection() async throws {
        guard let path = ProcessInfo.processInfo.environment["KINEMA_COLOR_CHARTS"] else { return }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func save(_ frame: VideoFrame, _ name: String) throws {
            let image = try #require(PixelBuffers.cgImage(from: frame.pixelBuffer))
            let dest = try #require(
                CGImageDestinationCreateWithURL(
                    dir.appending(path: name + ".png") as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
        let src = try chart(.init(width: 384, height: 192))
        try save(await ColorFixture.render("color.lumetri", [:], frame: src), "original")
        let file = dir.appending(path: "chart.cube")
        try "LUT_1D_SIZE 2\n0.06 0.02 0\n1 0.92 0.83".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        for (id, values) in ColorFixture.samples {
            var p = values
            if id == "color.lut" { p["file"] = .text(file.path) }
            try save(await ColorFixture.render(id, p, frame: src), id)
        }
        for (key, p) in [
            ("vignette", ["amount": ParamValue.number(-0.8)]),
            ("secondary", ["showMask": .bool(true), "hueLow": .number(342), "hueHigh": .number(35)]),
            ("creative", ["fade": .number(0.8), "sharpen": .number(0.7)]),
            ("tonal", ["shadows": .number(0.4), "highlights": .number(-0.3)]),
        ] {
            try save(await ColorFixture.render("color.lumetri", p, frame: src), key)
        }
        let renderer = try ScopeRenderer()
        for kind in ScopeKind.allCases {
            try save(
                await renderer.render(kind, of: src, size: .init(width: 384, height: 224)), kind.rawValue)
        }
    }

    @Test func releaseTiming() async throws {
        guard ProcessInfo.processInfo.environment["KINEMA_COLOR_BENCH"] == "1" else { return }
        let gpu = try RenderDevice.shared()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".cube")
        // A production-sized cube keeps the tetrahedral fetch cost representative.
        var lines = ["LUT_3D_SIZE 33"]
        lines.reserveCapacity(33 * 33 * 33 + 1)
        for b in 0..<33 {
            for g in 0..<33 {
                for r in 0..<33 {
                    lines.append("\(Double(r)/32) \(Double(g)/32) \(Double(b)/32)")
                }
            }
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        print("W4 GPU \(gpu.device.name), median of five warmed frames, milliseconds")
        let renderer = try ScopeRenderer()
        for size in [PixelSize.hd1080, .uhd4K] {
            let src = try chart(size)
            let tex = try gpu.makeTexture(from: src)
            for (id, values) in ColorFixture.samples {
                let effect = try #require(VideoEffects.effect(for: id))
                var p = values
                if id == "color.lut" || id == "color.lumetri" { p["file"] = .text(url.path) }
                var times: [Double] = []
                for i in 0...5 {
                    let cmd = try #require(gpu.queue.makeCommandBuffer())
                    let ctx = EffectContext(
                        device: gpu, commandBuffer: cmd, frameSize: size, renderScale: 1, time: .zero)
                    _ = try effect.render(tex, params: p, in: ctx)
                    await ctx.commitAndWait()
                    #expect(cmd.error == nil)
                    if i > 0 { times.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000) }
                }
                print("W4 \(size.width) \(id) \(String(format:"%.3f",times.sorted()[2]))")
            }
            for kind in ScopeKind.allCases {
                var times: [Double] = []
                for i in 0...5 {
                    let start = CFAbsoluteTimeGetCurrent()
                    _ = try await renderer.render(kind, of: src, size: .init(width: 512, height: 256))
                    if i > 0 { times.append((CFAbsoluteTimeGetCurrent() - start) * 1000) }
                }
                print("W4 \(size.width) \(kind.rawValue) wall \(String(format:"%.3f",times.sorted()[2]))")
            }
        }
    }
}
