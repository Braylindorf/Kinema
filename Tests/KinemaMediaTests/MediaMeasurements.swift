import Darwin
import Foundation
import KinemaCore
import KinemaTestSupport
import Testing
@testable import KinemaMedia

/// Opt-in because this exercises the shared hardware codecs for several minutes.
@Suite struct MediaMeasurements {
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }
    private func report(_ label: String, _ value: Double) { print("W2 \(label) \(String(format: "%.3f", value))") }
    private func residentMiB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.resident_size) / 1048576 : -1
    }

    private func footprintMiB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_MEDIA_BENCH"] == "1"))
    func measureMedia() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for size in [PixelSize.hd1080, .uhd4K] {
            let sequence = try (0..<4).map { VideoFrame(pixelBuffer: try TestMedia.makeFrame(index: $0, size: size), time: .zero) }
            for codec in VideoCodec.allCases {
                let lib = MediaLibrary(cacheDirectory: directory)
                let url = directory.appending(path: "bench-\(size.width)-\(codec.rawValue).mov")
                let full = codec == .h264 || codec == .hevc || (size == .uhd4K && codec == .hevc10)
                let n = full ? 1800 : 90
                let before = now()
                let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: codec, includeAudio: false),
                                             size: size, frameRate: .fps30)
                for i in 0..<n { try await writer.append(sequence[i % sequence.count], at: FrameRate.fps30.time(ofFrame: i)) }
                try await writer.finish()
                let label = "\(size.width)x\(size.height) \(codec.rawValue)"
                report("\(label) encode fps", Double(n) / (now() - before))
                guard full else { continue }
                let asset = try await lib.importAsset(at: url)
                let start = now()
                for i in 0..<n { _ = try await lib.frame(for: asset, at: FrameRate.fps30.time(ofFrame: i), access: .exact) }
                report("\(label) sequential fps", Double(n) / (now() - start))
                var seeks: [Double] = []
                var rng: UInt64 = 2147
                for _ in 0..<100 {
                    rng = rng &* 6364136223846793005 &+ 1
                    let t = FrameRate.fps30.time(ofFrame: Int((rng >> 32) % UInt64(n)))
                    let start = now()
                    _ = try await lib.frame(for: asset, at: t, access: .exact)
                    seeks.append(1000 * (now() - start))
                }
                seeks.sort()
                report("\(label) 100 seeks median ms", seeks[50])
                report("\(label) 100 seeks worst ms", seeks[99])
                var scrubs: [Double] = []
                for _ in 0..<100 {
                    rng = rng &* 6364136223846793005 &+ 1
                    let t = FrameRate.fps30.time(ofFrame: Int((rng >> 32) % UInt64(n)))
                    let start = now()
                    _ = try await lib.frame(for: asset, at: t, access: .scrub)
                    scrubs.append(1000 * (now() - start))
                }
                report("\(label) 100 warm scrubs worst ms", scrubs.max() ?? 0)
                let reverse = now()
                for i in (0..<150).reversed() { _ = try await lib.frame(for: asset, at: FrameRate.fps30.time(ofFrame: i), access: .playback(rate: -1)) }
                report("\(label) reverse fps", 150 / (now() - reverse))
                if size == .uhd4K && codec == .hevc10 {
                    let start = now()
                    _ = await lib.thumbnail(for: asset, at: MediaTime(seconds: 33), maxPixelHeight: 96)
                    report("4K HEVC10 cold thumbnail ms", 1000 * (now() - start))
                    var hits = 0
                    let clock = ContinuousClock()
                    let origin = clock.now
                    for i in 0..<180 {
                        let t = FrameRate.fps30.time(ofFrame: i + 500)
                        if lib.cachedFrame(for: asset, at: t) != nil { hits += 1 }
                        _ = try await lib.frame(for: asset, at: t, access: .playback(rate: 1))
                        try await clock.sleep(until: origin + .milliseconds((i+1)*1000/30))
                    }
                    report("30 fps paced playback cache hit percent", 100 * Double(hits) / 180)
                    for i in 0..<18000 {
                        _ = try await lib.frame(for: asset, at: FrameRate.fps30.time(ofFrame: i % n), access: .playback(rate: 1))
                        if i == 1799 || i == 17999 {
                            let minutes = (i + 1) / 1800
                            report("process RSS MiB after \(minutes) simulated minutes", residentMiB())
                            report("process footprint MiB after \(minutes) simulated minutes", footprintMiB())
                        }
                    }
                }
            }
        }
        let lib = MediaLibrary(cacheDirectory: directory)
        let tone = try TestMedia.makeTone(in: directory, seconds: 30, sampleRate: 44_100)
        let asset = try await lib.importAsset(at: tone)
        let conform = now()
        _ = try await lib.audio(for: asset, sampleRate: 48_000)
        report("30s stereo 44.1 to 48k conform x realtime", 30 / (now() - conform))
        var urls: [URL] = []
        let original = directory.appending(path: "bench-1920-h264.mov")
        for i in 0..<100 {
            let url = directory.appending(path: "import-\(i).mov")
            try FileManager.default.copyItem(at: original, to: url)
            urls.append(url)
        }
        let start = now()
        _ = try await lib.importAssets(at: urls)
        report("100 movie imports seconds", now() - start)
    }
}
