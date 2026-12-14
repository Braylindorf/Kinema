// OWNER: App workstream (W7). Small generated media for the snapshot runner, the self-test and the bench
// (the app can't link KinemaTestSupport): movies with moving colour and a frame counter, a sound-only
// tone, and a still. Written with AVFoundation into a temporary folder the caller removes.
@preconcurrency import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import KinemaCore
import UniformTypeIdentifiers

nonisolated enum DemoMedia {
    struct Palette {
        var name: String
        var top: (Double, Double, Double)
        var bottom: (Double, Double, Double)
    }

    static let palettes = [
        Palette(name: "Harbor Dawn", top: (0.95, 0.62, 0.38), bottom: (0.18, 0.24, 0.45)),
        Palette(name: "City Night", top: (0.10, 0.12, 0.28), bottom: (0.55, 0.18, 0.42)),
        Palette(name: "Forest Walk", top: (0.30, 0.55, 0.38), bottom: (0.08, 0.20, 0.14)),
        Palette(name: "Studio Interview", top: (0.42, 0.44, 0.48), bottom: (0.16, 0.16, 0.18)),
    ]

    /// Writes the demo set into `directory` and returns the files.
    static func make(in directory: URL, size: PixelSize = PixelSize(width: 640, height: 360), seconds: Double = 4) throws -> [URL] {
        var urls: [URL] = []
        for (index, palette) in palettes.enumerated() {
            urls.append(try movie(palette, index: index, in: directory, size: size, frameCount: Int(seconds * 30) + index * 15))
        }
        urls.append(try tone(in: directory, seconds: seconds * 2))
        urls.append(try still(in: directory, size: PixelSize(width: 1280, height: 720)))
        return urls
    }

    static func movie(_ palette: Palette, index: Int, in directory: URL, size: PixelSize, frameCount: Int, rate: FrameRate = .fps30) throws -> URL {
        let url = directory.appendingPathComponent(palette.name).appendingPathExtension("mov")
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_000_000, AVVideoMaxKeyFrameIntervalKey: 15],
        ])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ])
        audio.expectsMediaDataInRealTime = false
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? KinemaError("The demo movie writer didn't start.") }
        writer.startSession(atSourceTime: .zero)
        let totalSamples = Int(rate.time(ofFrame: frameCount).sampleIndex(at: 48_000))
        var frame = 0
        var samples = 0
        let block = 4800
        var videoDone = false
        var audioDone = false
        // Feed both inputs as each asks (AGENTS.md: a movie writer interleaves).
        while frame < frameCount || samples < totalSamples {
            var progressed = false
            if frame < frameCount, video.isReadyForMoreMediaData {
                let buffer = try PixelBuffers.make(size: size)
                PixelBuffers.draw(into: buffer) { draw(palette, index: index, frame: frame, frameCount: frameCount, size: size, in: $0) }
                guard adaptor.append(buffer, withPresentationTime: rate.time(ofFrame: frame).cmTime) else {
                    throw writer.error ?? KinemaError("The demo movie writer refused a frame.")
                }
                frame += 1
                progressed = true
            }
            if samples < totalSamples, audio.isReadyForMoreMediaData {
                let count = min(block, totalSamples - samples)
                guard let sample = toneBuffer(start: samples, count: count, frequency: 220 * Double(index + 2) / 2) else {
                    throw KinemaError("The demo sound couldn't be made.")
                }
                guard audio.append(sample) else { throw writer.error ?? KinemaError("The demo movie writer refused sound.") }
                samples += count
                progressed = true
            }
            // Finish each input as soon as it's done, so the writer stops waiting for it.
            if frame >= frameCount, !videoDone { video.markAsFinished(); videoDone = true }
            if samples >= totalSamples, !audioDone { audio.markAsFinished(); audioDone = true }
            if !progressed { usleep(1000) }
        }
        if !videoDone { video.markAsFinished() }
        if !audioDone { audio.markAsFinished() }
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? KinemaError("The demo movie wasn't finished.") }
        return url
    }

    /// A gradient that drifts, a soft circle moving across, and the frame number.
    static func draw(_ palette: Palette, index: Int, frame: Int, frameCount: Int, size: PixelSize, in context: CGContext) {
        let w = CGFloat(size.width), h = CGFloat(size.height)
        // PixelBuffers.draw hands a y-up context; draw y-down like the rest of Kinema.
        context.translateBy(x: 0, y: h)
        context.scaleBy(x: 1, y: -1)
        let t = CGFloat(frame) / CGFloat(max(frameCount - 1, 1))
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let top = CGColor(srgbRed: palette.top.0, green: palette.top.1, blue: palette.top.2, alpha: 1)
        let bottom = CGColor(srgbRed: palette.bottom.0, green: palette.bottom.1, blue: palette.bottom.2, alpha: 1)
        if let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: w * t * 0.3, y: 0), end: CGPoint(x: w * (1 - t * 0.3), y: h),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        let r = h * 0.22
        context.fillEllipse(in: CGRect(x: w * (0.15 + 0.7 * t) - r, y: h * 0.45 - r + sin(t * 6) * h * 0.08, width: r * 2, height: r * 2))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.25))
        context.fill(CGRect(x: 0, y: h * 0.82, width: w, height: h * 0.18))
        let text = "\(palette.name)  ·  \(String(format: "%03d", frame))" as CFString
        let font = CTFontCreateUIFontForLanguage(.system, h * 0.07, nil)!
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.9)] as CFDictionary
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text, attributes))
        context.saveGState()
        context.textMatrix = .identity
        context.translateBy(x: w * 0.04, y: h * 0.93)
        context.scaleBy(x: 1, y: -1)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    static func toneBuffer(start: Int, count: Int, frequency: Double) -> CMSampleBuffer? {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                      mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
                                                      mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                             magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr, let format else { return nil }
        var samples = [Float](repeating: 0, count: count * 2)
        for i in 0..<count {
            let time = Double(start + i) / 48_000
            // A gentle pulse so the waveform has shape: −12 dBFS peaks.
            let envelope = 0.25 * (0.6 + 0.4 * sin(2 * .pi * 0.5 * time))
            let value = Float(envelope * sin(2 * .pi * frequency * time))
            samples[i * 2] = value
            samples[i * 2 + 1] = value * 0.8
        }
        var block: CMBlockBuffer?
        let bytes = samples.count * MemoryLayout<Float>.size
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48_000),
                                                             packetDescriptions: nil, sampleBufferOut: &sample)
        return sample
    }

    static func tone(in directory: URL, seconds: Double) throws -> URL {
        let url = directory.appendingPathComponent("Room Tone").appendingPathExtension("m4a")
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ])
        audio.expectsMediaDataInRealTime = false
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? KinemaError("The demo tone writer didn't start.") }
        writer.startSession(atSourceTime: .zero)
        let total = Int(seconds * 48_000)
        var written = 0
        while written < total {
            guard audio.isReadyForMoreMediaData else { usleep(1000); continue }
            let count = min(4800, total - written)
            guard let sample = toneBuffer(start: written, count: count, frequency: 110), audio.append(sample) else {
                throw writer.error ?? KinemaError("The demo tone writer refused sound.")
            }
            written += count
        }
        audio.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        return url
    }

    static func still(in directory: URL, size: PixelSize) throws -> URL {
        let url = directory.appendingPathComponent("Title Card").appendingPathExtension("png")
        let buffer = try PixelBuffers.make(size: size)
        PixelBuffers.draw(into: buffer) { draw(palettes[3], index: 3, frame: 0, frameCount: 1, size: size, in: $0) }
        guard let image = PixelBuffers.cgImage(from: buffer),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw KinemaError("The demo still couldn't be made.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw KinemaError("The demo still couldn't be saved.") }
        return url
    }
}
