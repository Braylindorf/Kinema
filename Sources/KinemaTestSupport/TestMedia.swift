// OWNER: lead (contract). Synthetic media for tests. Written with AVFoundation directly so it depends on
// no workstream's code. Never linked into the app.
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import KinemaCore
import UniformTypeIdentifiers

/// Makes small movies, stills and tones whose content tests can check exactly.
///
/// Every movie frame carries its own frame number, drawn as sixteen black or white blocks along the
/// top quarter of the picture (most significant bit on the left). `frameIndex(in:)` reads it back, so a
/// test can tell *which* frame a decoder, the compositor or an export produced, even after compression.
/// Below the blocks the picture is a flat colour that changes every frame (`color(forFrame:)`).
public enum TestMedia {
    /// A fresh directory under the system temporary directory. The caller removes it when done.
    public static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kinema-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public enum Codec: Sendable {
        case h264, hevc, proRes422
    }

    /// Writes a movie of `frameCount` numbered frames and returns its URL.
    /// With `audio`, it has a stereo 48 kHz track: a 440 Hz tone on the left and 880 Hz on the right, at −12 dBFS.
    public static func makeMovie(in directory: URL, name: String = "movie", size: PixelSize = PixelSize(width: 320, height: 180),
                                 frameRate: FrameRate = .fps30, frameCount: Int = 30, codec: Codec = .h264, audio: Bool = true,
                                 keyFrameInterval: Int = 15) throws -> URL {
        let isProRes = codec == .proRes422
        let url = directory.appendingPathComponent(name).appendingPathExtension(isProRes ? "mov" : "mp4")
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: isProRes ? .mov : .mp4)

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec == .h264 ? AVVideoCodecType.h264 : codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.proRes422,
            AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        ]
        if !isProRes {
            videoSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: max(600_000, size.width * size.height * 4),
                AVVideoMaxKeyFrameIntervalKey: keyFrameInterval,
                AVVideoAllowFrameReorderingKey: true,
            ]
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: isProRes ? kAudioFormatLinearPCM : kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            ].merging(isProRes ? [AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                                  AVLinearPCMIsNonInterleaved: false] : [AVEncoderBitRateKey: 128_000]) { a, _ in a })
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioInput = input
        }

        guard writer.startWriting() else { throw writer.error ?? KinemaError("The test movie writer didn't start.") }
        writer.startSession(atSourceTime: .zero)

        // Feed both inputs as each asks for data. A writer interleaves picture and sound, and stops
        // accepting one while it waits for the other, so appending all of one first can stall forever.
        let totalSamples = audioInput == nil ? 0 : Int(frameRate.time(ofFrame: frameCount).sampleIndex(at: 48_000))
        var nextFrame = 0
        var samplesWritten = 0
        while nextFrame < frameCount || samplesWritten < totalSamples {
            var progressed = false
            let videoReady = nextFrame < frameCount && videoInput.isReadyForMoreMediaData
            if videoReady {
                guard adaptor.append(try makeFrame(index: nextFrame, size: size), withPresentationTime: frameRate.time(ofFrame: nextFrame).cmTime) else {
                    throw writer.error ?? KinemaError("The test movie writer refused a frame.")
                }
                nextFrame += 1
                if nextFrame == frameCount { videoInput.markAsFinished() }
                progressed = true
            }
            if let audioInput, samplesWritten < totalSamples, audioInput.isReadyForMoreMediaData {
                // Sound keeps pace with the picture, and runs ahead only when the picture is waiting for it.
                let pictureSamples = nextFrame == frameCount ? totalSamples : Int(frameRate.time(ofFrame: nextFrame).sampleIndex(at: 48_000))
                if !videoReady || samplesWritten < pictureSamples {
                    let count = min(4800, totalSamples - samplesWritten)
                    guard audioInput.append(try makeToneBuffer(firstFrame: samplesWritten, count: count)) else {
                        throw writer.error ?? KinemaError("The test movie writer refused sound.")
                    }
                    samplesWritten += count
                    if samplesWritten == totalSamples { audioInput.markAsFinished() }
                    progressed = true
                }
            }
            if !progressed {
                if writer.status != .writing { throw writer.error ?? KinemaError("The test movie writer stopped.") }
                usleep(500)
            }
        }

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? KinemaError("The test movie didn't finish.") }
        return url
    }

    /// One numbered frame as a `bgra8` buffer: what `makeMovie` encodes for frame `index`.
    public static func makeFrame(index: Int, size: PixelSize) throws -> CVPixelBuffer {
        let buffer = try PixelBuffers.make(size: size)
        let width = CGFloat(size.width)
        let height = CGFloat(size.height)
        PixelBuffers.draw(into: buffer) { context in
            let color = color(forFrame: index)
            context.setFillColor(red: color.red, green: color.green, blue: color.blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Core Graphics is y-up: the top quarter starts at 3/4 of the height.
            for bit in 0..<16 {
                let on = (index >> (15 - bit)) & 1 == 1
                context.setFillColor(gray: on ? 1 : 0, alpha: 1)
                context.fill(CGRect(x: width * CGFloat(bit) / 16, y: height * 0.75, width: width / 16, height: height * 0.25))
            }
        }
        return buffer
    }

    /// The flat colour of frame `index` below its number blocks (mid-range values, so it survives
    /// video-range encoding).
    public static func color(forFrame index: Int) -> RGBAColor {
        RGBAColor(red: 0.25 + 0.5 * Double(index % 5) / 4, green: 0.25 + 0.5 * Double((index / 5) % 5) / 4,
                  blue: 0.25 + 0.5 * Double((index / 25) % 5) / 4)
    }

    /// Reads the frame number out of a picture made by `makeMovie` (any size, `bgra8`). Nil for other formats.
    public static func frameIndex(in buffer: CVPixelBuffer) -> Int? {
        guard CVPixelBufferGetPixelFormatType(buffer) == PixelFormats.bgra8 else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        var value = 0
        for bit in 0..<16 {
            guard let pixel = PixelBuffers.pixel(in: buffer, x: Int((Double(bit) + 0.5) * Double(width) / 16), y: height / 8) else { return nil }
            let luma = (Int(pixel.r) + Int(pixel.g) + Int(pixel.b)) / 3
            value = (value << 1) | (luma > 127 ? 1 : 0)
        }
        return value
    }

    /// Writes a PNG of one flat colour (with a white square in its top-left quarter, so orientation is checkable).
    public static func makeStill(in directory: URL, name: String = "still", size: PixelSize = PixelSize(width: 400, height: 300),
                                 color: RGBAColor = RGBAColor(red: 0.2, green: 0.4, blue: 0.8)) throws -> URL {
        let buffer = try PixelBuffers.make(size: size)
        PixelBuffers.draw(into: buffer) { context in
            context.setFillColor(red: color.red, green: color.green, blue: color.blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: size.height / 2, width: size.width / 4, height: size.height / 2))
        }
        let url = directory.appendingPathComponent(name).appendingPathExtension("png")
        guard let image = PixelBuffers.cgImage(from: buffer),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw KinemaError("Couldn't create the test still.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw KinemaError("Couldn't write the test still.") }
        return url
    }

    /// Writes a WAV of a sine tone (16-bit) and returns its URL.
    public static func makeTone(in directory: URL, name: String = "tone", seconds: Double = 1, frequency: Double = 440,
                                sampleRate: Double = 48_000, channelCount: Int = 2, amplitude: Double = 0.25) throws -> URL {
        let url = directory.appendingPathComponent(name).appendingPathExtension("wav")
        try? FileManager.default.removeItem(at: url)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channelCount), interleaved: false) else {
            throw KinemaError("Couldn't describe the test tone.")
        }
        let frames = AVAudioFrameCount(seconds * sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { throw KinemaError("Couldn't allocate the test tone.") }
        buffer.frameLength = frames
        for channel in 0..<channelCount {
            let samples = buffer.floatChannelData![channel]
            for frame in 0..<Int(frames) { samples[frame] = Float(amplitude * sin(2 * .pi * frequency * Double(frame) / sampleRate)) }
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channelCount,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ])
        try file.write(from: buffer)
        return url
    }

    /// A sine tone in memory, for mixer tests.
    public static func toneSource(seconds: Double = 1, frequency: Double = 440, sampleRate: Double = 48_000,
                                  channelCount: Int = 2, amplitude: Double = 0.25) -> MemoryAudioSource {
        let count = Int(seconds * sampleRate)
        let samples = (0..<count).map { Float(amplitude * sin(2 * .pi * frequency * Double($0) / sampleRate)) }
        return MemoryAudioSource(sampleRate: sampleRate, channels: [[Float]](repeating: samples, count: channelCount))
    }

    private static func makeToneBuffer(firstFrame: Int, count: Int) throws -> CMSampleBuffer {
        var samples = [Int16](repeating: 0, count: count * 2)
        for frame in 0..<count {
            let t = Double(firstFrame + frame) / 48_000
            samples[frame * 2] = Int16(0.25 * 32767 * sin(2 * .pi * 440 * t))
            samples[frame * 2 + 1] = Int16(0.25 * 32767 * sin(2 * .pi * 880 * t))
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let byteCount = samples.count * 2
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                           blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                           dataLength: byteCount, flags: 0, blockBufferOut: &block)
        guard let format, let block else { throw KinemaError("Couldn't prepare test sound.") }
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: count,
            presentationTimeStamp: CMTime(value: CMTimeValue(firstFrame), timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample else { throw KinemaError("Couldn't prepare test sound.") }
        return sample
    }
}
