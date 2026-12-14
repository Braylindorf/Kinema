@preconcurrency import AVFoundation
import ImageIO
import KinemaCore
import KinemaTestSupport
import Testing
import UniformTypeIdentifiers
@testable import KinemaMedia

@Suite(.serialized) struct RoundTwoMedia {
    @Test func cacheBudgetAndUnlinkedMapping() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(cacheDirectory: dir)
        let original = try await library.importAsset(at: TestMedia.makeMovie(in: dir, frameCount: 12))
        let proxy = try await library.makeProxy(for: original, in: dir)
        _ = try await library.frame(for: original, at: .zero, access: .exact)
        #expect(library.cacheUsage.memoryBytes > 0)
        library.setFrameCacheBudget(bytes: 0)
        #expect(library.cacheUsage.memoryBytes == 0)
        _ = await library.thumbnail(for: original, at: .zero, maxPixelHeight: 60)
        let source = try await library.audio(for: original, sampleRate: 48000)
        let peakBefore = try #require(await library.waveform(for: original, range: TimeRange(start: .zero, duration: original.info.duration), columns: 1).first?.first?.max)
        #expect(peakBefore > 0.1)
        let proxyURL = try #require(proxy.proxyURL)
        let proxyBytes = try #require(proxyURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(library.cacheUsage.diskBytes > Int64(proxyBytes))
        library.setDiskCacheBudget(bytes: 0)
        #expect(library.cacheUsage.diskBytes == Int64(proxyBytes))
        try library.clearCaches()
        #expect(library.cacheUsage.memoryBytes == 0)
        var samples = [Float](repeating: 0, count: 1024)
        samples.withUnsafeMutableBufferPointer { source.read(channel: 0, from: 1024, count: $0.count, into: $0.baseAddress!) }
        #expect(samples.max() ?? 0 > 0.1)
        #expect(FileManager.default.fileExists(atPath: proxyURL.path))
    }

    @Test func proxyAndScaledFramesAfterProjectMove() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let package = dir.appending(path: "A.kinema"), moved = dir.appending(path: "B.kinema")
        let library = MediaLibrary(cacheDirectory: dir)
        let original = try await library.importAsset(at: TestMedia.makeMovie(in: dir, audio: false))
        let proxy = try await library.makeProxy(for: original, in: package)
        var project = Project()
        project.assets = [proxy]
        try ProjectFile.write(project, to: package)
        try FileManager.default.moveItem(at: package, to: moved)
        let restored = try #require(ProjectFile.read(from: moved).assets.first)
        let reopened = MediaLibrary(cacheDirectory: dir)
        reopened.useProxies = true
        let time = FrameRate.fps30.time(ofFrame: 7)
        let editing = try await reopened.frame(for: restored, at: time, access: .exact)
        #expect(editing.size.height == 90)
        let detached = reopened.detachProxy(from: restored)
        let export = try await reopened.frame(for: detached, at: time, access: .exact)
        #expect(export.size.height == 180)
        let small = try await reopened.frame(for: detached, at: time, access: .exact, maxPixelHeight: 90)
        #expect(small.size.height == 90)
        #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(small)) == 7)
        #expect(try await reopened.frame(for: detached, at: time, access: .exact).size.height == 180)
    }

    @Test func imageSequencesAndAnimationTiming() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(cacheDirectory: dir)
        let files = try (0..<3).map { try TestMedia.makeStill(in: dir, name: "take-00" + String($0), color: RGBAColor(red: Double($0) / 2, green: 0, blue: 0)) }
        let sequence = try await library.importImageSequence(at: dir, frameRate: .fps24)
        #expect(sequence.info.duration == FrameRate.fps24.time(ofFrame: 3))
        let at = FrameRate.fps24.time(ofFrame: 2)
        let frame = try await library.frame(for: sequence, at: at, access: .exact)
        #expect(frame.time == at)
        #expect(PixelBuffers.pixel(in: frame.pixelBuffer, x: 200, y: 150)?.r == 255)
        for type in [UTType.gif, .png] {
            let url = dir.appending(path: "animation." + (type.preferredFilenameExtension ?? "img"))
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 3, nil))
            for (i, file) in files.enumerated() {
                let image = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
                let dict = type == .gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyPNGDictionary
                let key = type == .gif ? kCGImagePropertyGIFDelayTime : kCGImagePropertyAPNGDelayTime
                CGImageDestinationAddImageFromSource(dest, image, 0, [dict: [key: Double(i + 1) * 0.1]] as CFDictionary)
            }
            #expect(CGImageDestinationFinalize(dest))
            let animation = try await library.importAsset(at: url)
            #expect(animation.kind == .video)
            #expect(abs(animation.info.duration.seconds - 0.6) < 0.001)
            let last = try await library.frame(for: animation, at: MediaTime(seconds: 0.33), access: .exact)
            #expect(abs(last.time.seconds - 0.3) < 0.001)
            #expect((PixelBuffers.pixel(in: last.pixelBuffer, x: 200, y: 150)?.r ?? 0) > 245)
        }
    }

    @Test func writerTimecodeAndTruncatedInputs() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "tc.mov")
        let start = FrameRate.fps29_97.time(ofFrame: 107892)
        let size = PixelSize(width: 128, height: 64)
        let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: .h264, includeAudio: false),
                                     size: size, frameRate: .fps29_97, startTimecode: start)
        let picture = VideoFrame(pixelBuffer: try TestMedia.makeFrame(index: 0, size: size), time: .zero)
        for i in 0..<5 { try await writer.append(picture, at: FrameRate.fps29_97.time(ofFrame: i)) }
        try await writer.finish()
        let library = MediaLibrary(cacheDirectory: dir)
        #expect(try await library.importAsset(at: url).info.startTimecode == start)
        let data = try Data(contentsOf: url)
        for n in [0, 8, data.count / 2] {
            let cut = dir.appending(path: "damaged-\(n).mov")
            try data.prefix(n).write(to: cut)
            do {
                let partial = try await library.importAsset(at: cut)
                let frame = try await library.frame(for: partial, at: .zero, access: .exact)
                #expect(frame.size == size)
            } catch { #expect(error is KinemaError) }
        }
    }
}

extension RoundTwoMedia {
    @Test func growingMappingReadsSilenceUntilPublished() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(cacheDirectory: dir)
        let asset = try await library.importAsset(at: TestMedia.makeTone(in: dir, seconds: 2))
        let resume = DispatchSemaphore(value: 0)
        let gate = ConformGate()
        let context = WorkContext(progress: { progress in
            if progress < 0.9 && gate.take() { _ = resume.wait(timeout: .now() + 15) }
        })
        let partial = try await library.audio(for: asset, sampleRate: 48000, progressive: true, context: context)
        func peak(_ frame: Int64) -> Float {
            var pcm = [Float](repeating: 0, count: 128)
            pcm.withUnsafeMutableBufferPointer { partial.read(channel: 0, from: frame, count: $0.count, into: $0.baseAddress!) }
            return pcm.max() ?? 0
        }
        let initial = peak(0), tail = peak(90000)
        let wave = await library.waveform(for: asset, range: TimeRange(start: .zero, duration: asset.info.duration), columns: 10)
        resume.signal()
        #expect(initial > 0.2 && tail == 0)
        #expect(wave.first?.first?.max ?? 0 > 0.2 && wave.first?.last?.max == 0)
        _ = try await library.audio(for: asset, sampleRate: 48000)
        #expect(peak(90000) > 0.2)
    }
}

private final class ConformGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    func take() -> Bool { lock.withLock { defer { open = false }; return open } }
}

extension RoundTwoMedia {
    @Test func manyAssetsAndOfflineMovie() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(cacheDirectory: dir)
        let url = try TestMedia.makeMovie(in: dir, size: PixelSize(width: 96, height: 64), frameCount: 2, audio: false)
        let asset = try await library.importAsset(at: url)
        // Each import has an independent decoder identity even for hard-linked source media.
        for _ in 0..<200 {
            var distinct = asset
            distinct.id = UUID()
            _ = try await library.frame(for: distinct, at: .zero, access: .exact)
            #expect(library.pictures.openAssetCount <= 8)
        }
        library.forget(assetID: asset.id)
        try FileManager.default.removeItem(at: url)
        await #expect(throws: (any Error).self) { try await library.frame(for: asset, at: .zero, access: .exact) }
    }

    @Test func audioOnlyMP4AndAlpha4444() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(cacheDirectory: dir)
        let audio = dir.appending(path: "sound.mp4"), size = PixelSize(width: 96, height: 64)
        let writer = try MovieWriter(url: audio, settings: ExportSettings(includeVideo: false), size: size, frameRate: .fps30)
        try await writer.append(audio: [Array(repeating: 0.25, count: 48000)])
        try await writer.finish()
        let asset = try await library.importAsset(at: audio)
        #expect(asset.kind == .audio && !asset.hasVideo && asset.hasAudio)
        let url = dir.appending(path: "alpha.mov")
        let movie = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: .proRes4444, includeAudio: false),
                                    size: size, frameRate: .fps30)
        let input = try PixelBuffers.make(size: size)
        PixelBuffers.draw(into: input) { context in
            context.setBlendMode(.copy)
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.375)
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        try await movie.append(VideoFrame(pixelBuffer: input, time: .zero), at: .zero)
        try await movie.finish()
        let restored = try await library.importAsset(at: url)
        let frame = try await library.frame(for: restored, at: .zero, access: .exact)
        let bgra = try ContractSupport.bgra(frame)
        let pixel = try #require(PixelBuffers.pixel(in: bgra, x: 48, y: 32))
        #expect(abs(Int(pixel.a) - 96) <= 3)
    }
}

extension RoundTwoMedia {
    @Test func shrinkingDiskBudgetEvictsLeastRecentlyUsedDerivative() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(cacheDirectory: dir)
        var assets: [MediaAsset] = []
        for i in 0..<3 {
            let asset = try await library.importAsset(at: TestMedia.makeStill(in: dir, name: "image-\(i)"))
            assets.append(asset)
            _ = await library.thumbnail(for: asset, at: .zero, maxPixelHeight: 24)
        }
        let files = try assets.map { asset in
            let name = try DiskCache.key(asset.url, "thumbnail-0-24")
            return dir.appending(path: "Thumbnails").appending(path: name + ".png")
        }
        for (i, file) in files.enumerated() {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(100 + i))], ofItemAtPath: file.path)
        }
        _ = await library.thumbnail(for: assets[0], at: .zero, maxPixelHeight: 24)
        let oldestBytes = try #require(files[1].resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let before = library.cacheUsage.diskBytes
        library.setDiskCacheBudget(bytes: before - Int64(oldestBytes))
        #expect(files.map { FileManager.default.fileExists(atPath: $0.path) } == [true, false, true])
        #expect(library.cacheUsage.diskBytes == before - Int64(oldestBytes))
        print("A3 disk budget", before, "to", library.cacheUsage.diskBytes, "bytes")
    }
}

extension RoundTwoMedia {
    @Test func flattenedImageIOFormats() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = try TestMedia.makeStill(in: dir, size: PixelSize(width: 128, height: 96))
        let src = try #require(CGImageSourceCreateWithURL(input as CFURL, nil))
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        for type in [UTType.tiff, .heic, UTType("com.adobe.photoshop-image")].compactMap({ $0 }) where writable.contains(type.identifier) {
            let url = dir.appending(path: "converted." + (type.preferredFilenameExtension ?? "img"))
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImageFromSource(dest, src, 0, nil)
            #expect(CGImageDestinationFinalize(dest))
            let library = MediaLibrary(cacheDirectory: dir)
            let asset = try await library.importAsset(at: url)
            #expect(asset.kind == .image)
            let frame = try await library.frame(for: asset, at: .zero, access: .exact)
            #expect(frame.size == PixelSize(width: 128, height: 96))
            print("Verified ImageIO still", type.identifier)
        }
    }
}
