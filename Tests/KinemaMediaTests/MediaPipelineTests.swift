@preconcurrency import AVFoundation
import Testing
import ImageIO
import UniformTypeIdentifiers
import KinemaCore
import KinemaTestSupport
@testable import KinemaMedia

@Suite(.serialized) struct MediaPipelineTests {
    let size = PixelSize(width: 320, height: 180)

    @Test func fractionalRateSeekPreservesFrameIdentity() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (rate, codec) in [(FrameRate.fps23_976, TestMedia.Codec.hevc), (.fps59_94, .proRes422)] {
            let library = MediaLibrary(cacheDirectory: directory)
            let url = try TestMedia.makeMovie(in: directory, frameRate: rate, frameCount: 48, codec: codec, audio: false)
            let asset = try await library.importAsset(at: url)
            for index in [19, 0, 47, 8, 31, 1] {
                let t = rate.time(ofFrame: index) + rate.frameDuration.scaled(by: 0.5)
                let frame = try await library.frame(for: asset, at: t, access: .exact)
                #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(frame)) == index)
                #expect(frame.pixelFormat == (codec == .hevc ? PixelFormats.yuv8 : PixelFormats.yuv10))
                #expect(CVPixelBufferGetIOSurface(frame.pixelBuffer) != nil)
                #expect(library.cachedFrame(for: asset, at: t)?.pixelBuffer === frame.pixelBuffer)
            }
            #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(await library.frame(for: asset, at: MediaTime(seconds: 120), access: .exact))) == 47)
            library.forget(assetID: asset.id)
            #expect(library.cachedFrame(for: asset, at: .zero) == nil)
        }
    }

    @Test func rotatedVariableRateProxyKeepsDisplayIntervals() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "vfr.mov")
        let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, includeAudio: false),
                                     size: size, frameRate: .fps30, audioSampleRate: 48_000, audioChannelCount: 2,
                                     transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0), colorProperties: [:])
        let rate = FrameRate.fps30
        for i in [0, 1, 4, 8, 9] {
            let t = rate.time(ofFrame: i)
            try await writer.append(VideoFrame(pixelBuffer: TestMedia.makeFrame(index: i, size: size), time: t), at: t)
        }
        try await writer.finish()
        let library = MediaLibrary(cacheDirectory: dir)
        let asset = try await library.importAsset(at: url)
        #expect(asset.info.video?.displaySize == PixelSize(width: 180, height: 320))
        #expect(try await library.hasVariableFrameRate(for: asset))
        let updated = try await library.makeProxy(for: asset, in: dir)
        for (time, expected) in [(6, 4), (2, 1), (9, 9), (0, 0)] {
            for proxy in [true, false] {
                let frame = try await library.frame(for: updated, at: rate.time(ofFrame: time), access: .exact, useProxy: proxy)
                let raw = VideoFrame(pixelBuffer: frame.pixelBuffer, time: frame.time)
                let got = TestMedia.frameIndex(in: try ContractSupport.bgra(raw))
                #expect(got == expected, "target \(time), proxy \(proxy), PTS \(frame.time)")
                #expect(frame.rotationDegrees == 90)
                #expect(frame.size.width == (proxy ? 160 : 320))
            }
        }
        var heights: [Int] = []
        for await (_, image) in library.filmstrip(for: asset, range: TimeRange(start: .zero, duration: asset.info.duration), count: 4, maxPixelHeight: 64) {
            heights.append(image.height)
        }
        #expect(heights == [64, 64, 64, 64])
    }

    @Test func conformedAudioAndPeaksSurviveReopen() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = MediaLibrary(cacheDirectory: dir)
        // A four-channel PCM WAV. AVAudioFormat’s convenience initializer on this OS only accepts mono/stereo.
        let url = dir.appending(path: "quad.wav")
        let tone = TestMedia.toneSource(seconds: 3, channelCount: 1, amplitude: 0.8)
        let n = Int(tone.frameCount)
        var mono = [Float](repeating: 0, count: n)
        mono.withUnsafeMutableBufferPointer { tone.read(channel: 0, from: 0, count: n, into: $0.baseAddress!) }
        var wav = Data("RIFF".utf8)
        func word<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        word(UInt32(36 + n * 8)); wav.append(contentsOf: "WAVEfmt ".utf8)
        word(UInt32(16)); word(UInt16(1)); word(UInt16(4)); word(UInt32(48_000)); word(UInt32(384_000))
        word(UInt16(8)); word(UInt16(16)); wav.append(contentsOf: "data".utf8); word(UInt32(n * 8))
        for sample in mono { for _ in 0..<4 { word(Int16(sample * 32767)) } }
        try wav.write(to: url)
        let asset = try await lib.importAsset(at: url)
        let source = try await lib.audio(for: asset, sampleRate: 44_100)
        #expect(source.channelCount == 4 && source.frameCount == 132_300)
        var values = [Float](repeating: 1, count: 100)
        values.withUnsafeMutableBufferPointer { source.read(channel: 3, from: -15, count: 100, into: $0.baseAddress!) }
        #expect(values.prefix(15).allSatisfy { $0 == 0 })
        #expect(values.max() ?? 0 > 0.75)
        let other = try await lib.audio(for: asset, sampleRate: 48_000)
        #expect(other.frameCount == 144_000)
        let reopened = MediaLibrary(cacheDirectory: dir)
        let again = try await reopened.audio(for: asset, sampleRate: 44_100)
        #expect(again.frameCount == source.frameCount)
        let peaks = await reopened.waveform(for: asset, range: TimeRange(start: .zero, duration: asset.info.duration), columns: 3)
        #expect(peaks.count == 4)
        for channel in peaks {
            for column in channel {
                #expect(abs(column.max - 0.8) < 0.01)
                #expect(abs(column.min + 0.8) < 0.01)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "Audio").path).count == 2)
        await #expect(throws: CancellationError.self) {
            _ = try await reopened.audio(for: asset, sampleRate: 96_000, context: WorkContext(isCancelled: { true }))
        }
    }

    @Test func reversePrerollPopulatesPreviousFrames() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = MediaLibrary(cacheDirectory: dir), rate = FrameRate.fps30
        let url = try TestMedia.makeMovie(in: dir, frameCount: 60, audio: false)
        let asset = try await lib.importAsset(at: url)
        lib.preroll(asset, at: rate.time(ofFrame: 30), rate: -1)
        let deadline = ContinuousClock.now + .seconds(10)
        while lib.cachedFrame(for: asset, at: rate.time(ofFrame: 30)) == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        for i in (20...30).reversed() {
            let frame = try #require(lib.cachedFrame(for: asset, at: rate.time(ofFrame: i)))
            #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(frame)) == i)
        }
        let approximate = try await lib.frame(for: asset, at: rate.time(ofFrame: 59), access: .scrub)
        #expect(approximate.time >= rate.time(ofFrame: 19))
        let settled = try await lib.frame(for: asset, at: rate.time(ofFrame: 59), access: .exact)
        #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(settled)) == 59)
    }

    @Test func delayedAudioTrackStartsWithSilence() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let picture = AVURLAsset(url: try TestMedia.makeMovie(in: dir, frameCount: 45, audio: false))
        let tone = AVURLAsset(url: try TestMedia.makeTone(in: dir, seconds: 1, amplitude: 0.5))
        let comp = AVMutableComposition()
        for (av, kind, start) in [(picture, AVMediaType.video, CMTime.zero), (tone, .audio, CMTime(value: 1, timescale: 2))] {
            let track = try #require(try await av.loadTracks(withMediaType: kind).first)
            let out = try #require(comp.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await track.load(.timeRange)
            try out.insertTimeRange(range, of: track, at: start)
        }
        let session = try #require(AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough))
        let url = dir.appending(path: "offset.mov")
        try await session.export(to: url, as: .mov)
        let lib = MediaLibrary(cacheDirectory: dir)
        let asset = try await lib.importAsset(at: url)
        let source = try await lib.audio(for: asset, sampleRate: 48_000)
        var block = [Float](repeating: 1, count: 500)
        block.withUnsafeMutableBufferPointer { source.read(channel: 0, from: 23_500, count: 500, into: $0.baseAddress!) }
        #expect(block.allSatisfy { $0 == 0 })
        block.withUnsafeMutableBufferPointer { source.read(channel: 0, from: 24_000, count: 500, into: $0.baseAddress!) }
        #expect(abs((block.max() ?? 0) - 0.5) < 0.001)
    }

    @Test func importsAndConformsLayerThreeSound() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // ISO/IEC 11172-3 MPEG-1 Layer III: 128 kbit/s at 44.1 kHz, no CRC, no padding.
        // Zero part2_3_length and big_values in the side information encode silence in both channels.
        let packet = Data([0xff, 0xfb, 0x90, 0x00]) + Data(repeating: 0, count: 413)
        var data = Data()
        for _ in 0..<80 { data.append(packet) }
        let url = dir.appending(path: "silence.mp3")
        try data.write(to: url)
        let lib = MediaLibrary(cacheDirectory: dir)
        let asset = try await lib.importAsset(at: url)
        #expect(asset.kind == .audio && asset.info.audio?.sampleRate == 44_100)
        let source = try await lib.audio(for: asset, sampleRate: 48_000)
        #expect(source.frameCount > 90_000 && source.channelCount == 2)
        var block = [Float](repeating: 1, count: 512)
        block.withUnsafeMutableBufferPointer { source.read(channel: 1, from: 4096, count: 512, into: $0.baseAddress!) }
        #expect(block.allSatisfy { $0 == 0 })
    }

    @Test func downsampleFiltersOutOfBandTone() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = MediaLibrary(cacheDirectory: dir)
        let url = try TestMedia.makeTone(in: dir, frequency: 18_000, sampleRate: 48_000)
        let source = try await lib.audio(for: lib.importAsset(at: url), sampleRate: 16_000)
        var block = [Float](repeating: 1, count: 4096)
        block.withUnsafeMutableBufferPointer { source.read(channel: 1, from: 256, count: 4096, into: $0.baseAddress!) }
        #expect(block.map(abs).max() ?? 1 < 0.0001)
    }

    @Test func batchImportPreservesOrderAndReportsOffline() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = MediaLibrary(cacheDirectory: dir)
        let names = ["five", "four", "three", "two", "one"]
        let urls = try names.map { try TestMedia.makeStill(in: dir, name: $0, size: PixelSize(width: 17, height: 31)) }
        let assets = try await lib.importAssets(at: urls)
        #expect(assets.map(\.name) == names)
        let asset = try #require(assets.first)
        guard case .available = lib.location(of: asset) else { Issue.record("Expected an available bookmark"); return }
        let renamed = dir.appending(path: "renamed.png")
        try FileManager.default.moveItem(at: asset.url, to: renamed)
        guard case .moved(let moved) = lib.location(of: asset) else { Issue.record("Expected the bookmark to follow a rename"); return }
        #expect(moved.lastPathComponent == renamed.lastPathComponent)
        let frame = try await lib.frame(for: asset, at: .zero, access: .exact)
        #expect(frame.size == PixelSize(width: 17, height: 31))
        try FileManager.default.removeItem(at: renamed)
        guard case .offline = lib.location(of: asset) else { Issue.record("Expected missing media to be offline"); return }
    }

    @Test func audioAndVideoMayArriveInEitherOrder() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for audioFirst in [true, false] {
            let url = dir.appending(path: "both-\(audioFirst).mp4")
            let writer = try MovieWriter(url: url, settings: ExportSettings(), size: size, frameRate: .fps29_97)
            let tone = Array(repeating: Float(0.2), count: 48_048)
            for audio in [audioFirst, !audioFirst] {
                if audio {
                    for _ in 0..<3 { try await writer.append(audio: [tone, tone]) }
                } else {
                    for i in 0..<90 {
                        let t = FrameRate.fps29_97.time(ofFrame: i)
                        try await writer.append(VideoFrame(pixelBuffer: TestMedia.makeFrame(index: i, size: size), time: t), at: t)
                    }
                }
            }
            try await writer.finish()
            let lib = MediaLibrary(cacheDirectory: dir)
            let asset = try await lib.importAsset(at: url)
            #expect(asset.hasAudio && asset.hasVideo)
            let sound = try await lib.audio(for: asset, sampleRate: 48_000)
            var sample: Float = 0
            sound.read(channel: 1, from: 2400, count: 1, into: &sample)
            #expect(abs(sample - 0.2) < 0.015)
            #expect(abs(asset.info.duration.seconds - 3.003) < 0.003)
            let frame = try await lib.frame(for: asset, at: MediaTime(seconds: 3), access: .exact)
            #expect(TestMedia.frameIndex(in: try ContractSupport.bgra(frame)) == 89)
        }
    }

    @Test func pcmAudioOnlyRetainsSampleZeroAndChannelOrder() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for codec in [AudioCodec.pcm16, .pcm24] {
            let url = dir.appending(path: "\(codec.rawValue).mov")
            let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, audioCodec: codec, includeVideo: false),
                                         size: size, frameRate: .fps30)
            var left = [Float](repeating: 0, count: 4800)
            left[0] = 0.5
            try await writer.append(audio: [left, left.map { -$0 }])
            try await writer.finish()
            let lib = MediaLibrary(cacheDirectory: dir)
            let asset = try await lib.importAsset(at: url)
            let source = try await lib.audio(for: asset, sampleRate: 48_000)
            #expect(source.frameCount == 4800)
            for c in 0..<2 {
                var out = [Float](repeating: 0, count: 2)
                out.withUnsafeMutableBufferPointer { source.read(channel: c, from: 0, count: 2, into: $0.baseAddress!) }
                #expect(abs(out[0] - (c == 0 ? 0.5 : -0.5)) < 0.0001 && abs(out[1]) < 0.0001)
            }
        }
    }

    @Test func highPrecisionCodecsRetainDepth() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = MediaLibrary(cacheDirectory: dir)
        for codec in [VideoCodec.hevc10, .proRes422HQ, .proRes4444] {
            let url = dir.appending(path: "\(codec.rawValue).mov")
            let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: codec, includeAudio: false), size: size, frameRate: .fps24)
            let buffer = try PixelBuffers.make(size: size, format: PixelFormats.rgba16Float)
            try await writer.append(VideoFrame(pixelBuffer: buffer, time: .zero), at: .zero)
            try await writer.finish()
            let asset = try await lib.importAsset(at: url)
            #expect(asset.info.video?.bitDepth ?? 0 >= 10)
            let frame = try await lib.frame(for: asset, at: .zero, access: .exact)
            #expect(frame.color.primaries == .rec709)
            #expect(frame.color.transfer == .rec709)
            #expect(frame.color.matrix == .rec709)
            #expect(frame.pixelFormat == (codec == .proRes4444 ? PixelFormats.rgba16Float : PixelFormats.yuv10))
        }
    }

    @Test func tenBitHDRTagsReachDecoderOutput() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (tag, expected) in [(AVVideoTransferFunction_SMPTE_ST_2084_PQ, TransferFunction.pq),
                                (AVVideoTransferFunction_ITU_R_2100_HLG, .hlg)] {
            let url = dir.appending(path: "\(expected.rawValue).mov")
            let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: .hevc10, includeAudio: false),
                                         size: size, frameRate: .fps24, audioSampleRate: 48_000, audioChannelCount: 2,
                                         transform: .identity, colorProperties: [AVVideoTransferFunctionKey: tag,
                                            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                                            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020])
            let pixels = try PixelBuffers.make(size: size, format: PixelFormats.yuv10)
            try await writer.append(VideoFrame(pixelBuffer: pixels, time: .zero), at: .zero)
            try await writer.finish()
            let lib = MediaLibrary(cacheDirectory: dir)
            let asset = try await lib.importAsset(at: url)
            let picture = try await lib.frame(for: asset, at: .zero, access: .exact)
            #expect(picture.pixelFormat == PixelFormats.yuv10)
            #expect(picture.color == ColorInfo(primaries: .rec2020, transfer: expected, matrix: .rec2020))
        }
    }

    @Test func tenBitEncodersKeepMoreThanEightBitsOfLuma() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let size = PixelSize(width: 1024, height: 64)
        let buffer = try PixelBuffers.make(size: size, format: PixelFormats.rgba16Float)
        CVPixelBufferLockBaseAddress(buffer, [])
        for y in 0..<size.height {
            let row = CVPixelBufferGetBaseAddress(buffer)!.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer))
                .assumingMemoryBound(to: Float16.self)
            for x in 0..<size.width {
                let level = Float16(Float(x) / Float(size.width - 1))
                row[4*x] = level; row[4*x+1] = level; row[4*x+2] = level; row[4*x+3] = 1
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for codec in [VideoCodec.hevc10, .proRes422HQ] {
            let url = dir.appending(path: "ramp.mov")
            let writer = try MovieWriter(url: url, settings: ExportSettings(container: .mov, videoCodec: codec, videoBitRate: 8_000_000, includeAudio: false),
                                         size: size, frameRate: .fps30)
            try await writer.append(VideoFrame(pixelBuffer: buffer, time: .zero), at: .zero)
            try await writer.finish()
            let lib = MediaLibrary(cacheDirectory: dir)
            let asset = try await lib.importAsset(at: url)
            if codec == .hevc10 { #expect(asset.info.video?.codec == "hvc1") }
            let decoded = try await lib.frame(for: asset, at: .zero, access: .exact)
            CVPixelBufferLockBaseAddress(decoded.pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(decoded.pixelBuffer, .readOnly) }
            let first = try #require(CVPixelBufferGetBaseAddressOfPlane(decoded.pixelBuffer, 0)?.assumingMemoryBound(to: UInt16.self))
            let codes = Set((0..<size.width).map { first[$0] >> 6 })
            #expect(codes.count > 256)
        }
    }

    @Test func orientedSixteenBitP3Still() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "p3.tiff")
        let colors = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let pixels = [UInt16](repeating: 32001, count: 3 * 31 * 17)
        let provider = try #require(pixels.withUnsafeBytes { CGDataProvider(data: Data($0) as CFData) })
        let image = try #require(CGImage(width: 31, height: 17, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: 31 * 6,
                                         space: colors, bitmapInfo: [.byteOrder16Little], provider: provider, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        let lib = MediaLibrary(cacheDirectory: dir)
        let asset = try await lib.importAsset(at: url)
        #expect(asset.info.video?.encodedSize == PixelSize(width: 31, height: 17))
        let frame = try await lib.frame(for: asset, at: .zero, access: .exact)
        #expect(frame.size == PixelSize(width: 17, height: 31))
        #expect(frame.color.primaries == .p3 && frame.pixelFormat == PixelFormats.rgba16Float)
    }

    @Test func readsStartingTimecodeTrack() async throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "timecode.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        let video = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        var fmt: CMTimeCodeFormatDescription?
        let duration = CMTime(value: 1001, timescale: 30_000)
        let status = CMTimeCodeFormatDescriptionCreate(allocator: nil, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                                                       frameDuration: duration, frameQuanta: 30, flags: kCMTimeCodeFlag_DropFrame,
                                                       extensions: nil, formatDescriptionOut: &fmt)
        #expect(status == noErr)
        let format = try #require(fmt)
        let tcInput = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: format)
        let timecode = writer.inputReceiver(for: tcInput)
        input.addTrackAssociation(withTrackOf: tcInput, type: AVAssetTrack.AssociationType.timecode.rawValue)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        let source = CVReadOnlyPixelBuffer(unsafeBuffer: try TestMedia.makeFrame(index: 1, size: size))
        try await video.append(source, with: .zero)
        try await video.append(source, with: duration)
        video.finish()
        var block: CMBlockBuffer?
        #expect(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 4, blockAllocator: nil,
                                                   customBlockSource: nil, offsetToData: 0, dataLength: 4, flags: 0, blockBufferOut: &block) == noErr)
        let data = try #require(block)
        var number = Int32(107_892).bigEndian
        #expect(CMBlockBufferReplaceDataBytes(with: &number, blockBuffer: data, offsetIntoDestination: 0, dataLength: 4) == noErr)
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var count = 4
        var sample: CMSampleBuffer?
        #expect(CMSampleBufferCreateReady(allocator: nil, dataBuffer: data, formatDescription: format, sampleCount: 1,
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                          sampleSizeArray: &count, sampleBufferOut: &sample) == noErr)
        try await timecode.append(CMReadySampleBuffer(unsafeBuffer: try #require(sample)))
        timecode.finish()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        let asset = try await MediaLibrary(cacheDirectory: dir).importAsset(at: url)
        #expect(asset.info.startTimecode == FrameRate.fps29_97.time(ofFrame: 107_892))
    }

    @Test func rejectsDamagedTimebasesAndRemoteMedia() throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var project = Project(name: "Sample")
        project.timelines = [Timeline(name: "Sequence")]
        for rate in [(0, 1), (1, 0), (1, Int.max)] {
            project.timelines[0].settings.frameRate.numerator = rate.0
            project.timelines[0].settings.frameRate.denominator = rate.1
            try ProjectFile.write(project, to: dir)
            #expect(throws: KinemaError.self) { try ProjectFile.read(from: dir) }
        }
        project.timelines[0].settings.frameRate = .fps30
        for rate in [0, -1, Double.greatestFiniteMagnitude] {
            project.timelines[0].settings.audioSampleRate = rate
            try ProjectFile.write(project, to: dir)
            #expect(throws: KinemaError.self) { try ProjectFile.read(from: dir) }
        }
        project.timelines[0].settings = .init(size: .init(width: Int.max, height: 1))
        try ProjectFile.write(project, to: dir)
        #expect(throws: KinemaError.self) { try ProjectFile.read(from: dir) }
        project.timelines[0].settings = .init()
        let remote = try #require(URL(string: "https://example.invalid/media.mov"))
        project.assets = [MediaAsset(name: "Remote", url: remote, kind: .video, info: .init(duration: .zero))]
        try ProjectFile.write(project, to: dir)
        #expect(throws: KinemaError.self) { try ProjectFile.read(from: dir) }
        project.assets[0].url = dir.appending(path: "offline.mov")
        project.assets[0].proxyURL = remote
        try ProjectFile.write(project, to: dir)
        #expect(throws: KinemaError.self) { try ProjectFile.read(from: dir) }
    }

    @Test func autosaveBackupAndVersionGate() throws {
        let dir = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var project = Project(name: "A")
        try ProjectFile.write(project, to: dir)
        project.name = "B"
        try ProjectFile.write(project, to: dir)
        project.name = "C"
        try ProjectFile.autosave(project, to: dir)
        #expect(try ProjectFile.read(from: dir.appending(path: "Autosave")).name == "C")
        #expect(try ProjectFile.read(from: dir).name == "B")
        let previous = try Data(contentsOf: dir.appending(path: "project.previous.json"))
        #expect(try JSONDecoder().decode(Project.self, from: previous).name == "A")
        try Data(#"{"formatVersion":200}"#.utf8).write(to: dir.appending(path: "project.json"))
        #expect(throws: KinemaError.self) { try ProjectFile.read(from: dir) }
    }
}
