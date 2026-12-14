// OWNER: lead (contract). Public signatures and documented behavior are fixed. Media owns the implementation.
@preconcurrency import AVFoundation
import Foundation
import VideoToolbox
import KinemaCore
import PrismColorVideo

/// Writes a movie file: the destination of an export. Pictures and sound are appended in order; the
/// writer encodes and interleaves them.
///
/// One task drives a writer: its methods must not be called concurrently.
///
/// Callers may append picture and sound in any proportion (a second of sound ahead, or all of one
/// first): the writer queues sound itself and interleaves the two, so an append never waits on data
/// that only the *other* kind of append could supply.
public final class MovieWriter: @unchecked Sendable {
    public let url: URL
    public let settings: ExportSettings
    public let size: PixelSize
    public let frameRate: FrameRate
    public let audioSampleRate: Double
    public let audioChannelCount: Int

    private let writer: AVAssetWriter
    private var timecode: MovieTimecode?
    private var video: AVAssetWriterInput.PixelBufferReceiver?
    private var audio: AVAssetWriterInput.SampleBufferReceiver?
    private var audioFramesWritten: Int64 = 0
    private var lastPicture: MediaTime?
    private var transfer: EncoderTransfer?
    private var finished = false

    /// Opens `url` for writing, replacing any file there. `size` and `frameRate` are those of the
    /// frames that will be appended (the caller has already applied `settings.size`/`frameRate`).
    public convenience init(url: URL, settings: ExportSettings, size: PixelSize, frameRate: FrameRate,
                audioSampleRate: Double = 48_000, audioChannelCount: Int = 2) throws {
        try self.init(url: url, settings: settings, size: size, frameRate: frameRate, audioSampleRate: audioSampleRate,
                      audioChannelCount: audioChannelCount, transform: .identity, colorProperties: VideoColorBridge.colorProperties(
                        for: Rec709ExportTagging.bt709.export().signal), startTimecode: .zero)
    }

    /// Writes a QuickTime timecode track starting at the timeline frame number.
    public convenience init(url: URL, settings: ExportSettings, size: PixelSize, frameRate: FrameRate,
                            audioSampleRate: Double = 48_000, audioChannelCount: Int = 2, startTimecode: MediaTime) throws {
        try self.init(url: url, settings: settings, size: size, frameRate: frameRate, audioSampleRate: audioSampleRate,
                      audioChannelCount: audioChannelCount, transform: .identity, colorProperties: VideoColorBridge.colorProperties(
                        for: Rec709ExportTagging.bt709.export().signal), startTimecode: startTimecode)
    }

    init(url: URL, settings: ExportSettings, size: PixelSize, frameRate: FrameRate,
         audioSampleRate: Double, audioChannelCount: Int, transform: CGAffineTransform, colorProperties: [String: String], startTimecode: MediaTime? = nil) throws {
        self.url = url
        self.settings = settings
        self.size = size
        self.frameRate = frameRate
        self.audioSampleRate = audioSampleRate
        self.audioChannelCount = audioChannelCount
        guard settings.includeAudio || settings.includeVideo, !settings.includeVideo || !size.isEmpty,
              !settings.includeAudio || ((1...32).contains(audioChannelCount) && audioSampleRate.isFinite &&
                (1...384000).contains(audioSampleRate) && audioSampleRate.rounded() == audioSampleRate) else {
            throw KinemaError("The export settings have no usable picture or sound format.")
        }
        let both = settings.includeAudio && settings.includeVideo
        let type: AVFileType = settings.container == .mp4 ? .mp4 : .mov
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
                    throw KinemaError("The movie destination must be a regular file.")
                }
                try FileManager.default.removeItem(at: url)
            }
            writer = try AVAssetWriter(outputURL: url, fileType: type)
        } catch {
            throw KinemaError("Couldn’t create “\(url.lastPathComponent)”: \(error.localizedDescription)")
        }
        writer.shouldOptimizeForNetworkUse = type == .mp4
        writer.movieTimeScale = MediaTime.cmTimescale
        if settings.includeVideo {
            let codec: AVVideoCodecType = switch settings.videoCodec {
            case .h264: .h264
            case .hevc, .hevc10: .hevc
            case .proRes422: .proRes422
            case .proRes422HQ: .proRes422HQ
            case .proRes422LT: .proRes422LT
            case .proRes422Proxy: .proRes422Proxy
            case .proRes4444: .proRes4444
            }
            var output: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height]
            output[AVVideoPixelAspectRatioKey] = [AVVideoPixelAspectRatioHorizontalSpacingKey: 1, AVVideoPixelAspectRatioVerticalSpacingKey: 1]
            output[AVVideoCleanApertureKey] = [AVVideoCleanApertureWidthKey: size.width, AVVideoCleanApertureHeightKey: size.height,
                AVVideoCleanApertureHorizontalOffsetKey: 0, AVVideoCleanApertureVerticalOffsetKey: 0]
            if !colorProperties.isEmpty { output[AVVideoColorPropertiesKey] = colorProperties }
            output[AVVideoEncoderSpecificationKey] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
            if settings.videoCodec == .h264 || settings.videoCodec == .hevc || settings.videoCodec == .hevc10 {
                let bitRate = settings.videoBitRate ?? Self.defaultBitRate(size: size, frameRate: frameRate, codec: settings.videoCodec)
                guard bitRate > 0 else { throw KinemaError("The video bit rate must be positive.") }
                var properties: [String: Any] = [
                    AVVideoAverageBitRateKey: bitRate, AVVideoMaxKeyFrameIntervalDurationKey: 2,
                    AVVideoAllowFrameReorderingKey: true, AVVideoExpectedSourceFrameRateKey: frameRate.fps,
                    kVTCompressionPropertyKey_DataRateLimits as String: [max(1, bitRate / 4), 1],
                ]
                if settings.videoCodec == .h264 {
                    properties[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
                    properties[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC
                } else {
                    properties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel
                    properties[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String] = true
                }
                if settings.videoCodec == .hevc10 { properties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel }
                output[AVVideoCompressionPropertiesKey] = properties
            }
            guard writer.canApply(outputSettings: output, forMediaType: .video) else { throw KinemaError("The selected container cannot hold this video format.") }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: output)
            input.expectsMediaDataInRealTime = false
            if both { input.mediaDataLocation = .sparselyInterleavedWithMainMediaData }
            input.transform = transform
            input.mediaTimeScale = MediaTime.cmTimescale
            guard writer.canAdd(input) else { throw KinemaError("The video encoder is unavailable.") }
            video = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
            if let startTimecode, type == .mov { timecode = try MovieTimecode(writer, video: input, rate: frameRate, start: startTimecode) }
        }
        if settings.includeAudio {
            var output: [String: Any] = [AVSampleRateKey: audioSampleRate, AVNumberOfChannelsKey: audioChannelCount]
            switch settings.audioCodec {
            case .aac:
                output[AVFormatIDKey] = kAudioFormatMPEG4AAC
                output[AVEncoderBitRateKey] = settings.audioBitRate
            case .pcm16, .pcm24:
                output[AVFormatIDKey] = kAudioFormatLinearPCM
                output[AVLinearPCMBitDepthKey] = settings.audioCodec == .pcm16 ? 16 : 24
                output[AVLinearPCMIsFloatKey] = false
                output[AVLinearPCMIsBigEndianKey] = false
                output[AVLinearPCMIsNonInterleaved] = false
            }
            let sink = writer
            guard sink.canApply(outputSettings: output, forMediaType: .audio) else { throw KinemaError("The selected container cannot hold this audio format.") }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: output)
            input.expectsMediaDataInRealTime = false
            if both { input.mediaDataLocation = .sparselyInterleavedWithMainMediaData }
            guard sink.canAdd(input) else { throw KinemaError("The audio encoder is unavailable.") }
            audio = sink.inputReceiver(for: input)
        }
        guard writer.startWriting() else { throw failure() }
        writer.startSession(atSourceTime: .zero)
    }

    /// A sensible bit rate for delivery when the person hasn't chosen one.
    public static func defaultBitRate(size: PixelSize, frameRate: FrameRate, codec: VideoCodec) -> Int {
        let pixelsPerSecond = Double(max(0, size.width)) * Double(max(0, size.height)) * frameRate.fps
        let bitsPerPixel = codec == .h264 ? 0.10 : 0.065
        return Int(max(1_000_000, min(Double(Int32.max), pixelsPerSecond * bitsPerPixel)))
    }

    /// Appends the next picture, to be shown at `time` (from zero). Frames must arrive in time order.
    /// Waits while the encoder is busy.
    public func append(_ frame: VideoFrame, at time: MediaTime) async throws {
        guard let video else { return }
        guard !finished, frame.size == size, time >= .zero, lastPicture.map({ time > $0 }) ?? true else {
            throw KinemaError("Movie frames must match the export dimensions and arrive in increasing time order.")
        }
        let buffer: CVPixelBuffer
        if frame.pixelFormat == PixelFormats.rgba16Float {
            if transfer == nil { transfer = try EncoderTransfer(size, codec: settings.videoCodec) }
            guard let transfer else { throw KinemaError("The encoder pixel converter is unavailable.") }
            buffer = try transfer.convert(frame.pixelBuffer)
        } else { buffer = frame.pixelBuffer }
        try await video.append(CVReadOnlyPixelBuffer(unsafeBuffer: buffer), with: time.cmTime)
        lastPicture = time
    }

    /// Appends the next block of sound: one array per channel, all the same length, at `audioSampleRate`.
    /// Blocks follow one another with no gaps, starting at time zero.
    public func append(audio channels: [[Float]]) async throws {
        guard let audio, let frames = channels.first?.count, frames > 0 else { return }
        guard !finished, channels.allSatisfy({ $0.count == frames }) else {
            throw KinemaError("Audio channels must have equal lengths in each export block.")
        }
        var interleaved = [Float](repeating: 0, count: frames * audioChannelCount)
        for channel in 0..<audioChannelCount {
            let source = channels[min(channel, channels.count - 1)]
            for frame in 0..<frames { interleaved[frame * audioChannelCount + channel] = source[frame] }
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: audioSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * audioChannelCount), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * audioChannelCount),
            mChannelsPerFrame: UInt32(audioChannelCount), mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let byteCount = interleaved.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                           blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                           dataLength: byteCount, flags: 0, blockBufferOut: &block)
        guard let format, let block else { throw KinemaError("Couldn't prepare sound for “\(url.lastPathComponent)”.") }
        interleaved.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: frames,
            presentationTimeStamp: CMTime(value: audioFramesWritten, timescale: Int32(audioSampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample else { throw KinemaError("Couldn't prepare sound for “\(url.lastPathComponent)”.") }
        audioFramesWritten += Int64(frames)
        try await audio.append(CMReadySampleBuffer(unsafeBuffer: sample))
    }

    /// Finishes all tracks and closes the interleaved movie.
    public func finish() async throws {
        try await finish(videoEnd: lastPicture.map { $0 + frameRate.frameDuration })
    }

    func finish(videoEnd: MediaTime?) async throws {
        guard !finished else { throw KinemaError("The movie writer is already closed.") }
        guard video == nil || videoEnd != nil else { cancel(); throw KinemaError("The movie has no video frames.") }
        finished = true
        if let videoEnd {
            let audioEnd = MediaTime(sample: audioFramesWritten, sampleRate: audioSampleRate)
            try await timecode?.finish(duration: videoEnd.cmTime)
            writer.endSession(atSourceTime: max(videoEnd, audioEnd).cmTime)
        }
        video?.finish()
        audio?.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw failure() }
    }

    /// Stops and deletes the partial file.
    public func cancel() {
        finished = true
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
        // A fast-start MP4 is assembled in a sidecar ("name.mp4.sb-…") next to the destination, and a
        // cancelled writer leaves it behind.
        let folder = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".sb-"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func failure() -> KinemaError {
        KinemaError("Couldn't write “\(url.lastPathComponent)”: \(writer.error?.localizedDescription ?? "the encoder stopped")")
    }
}
