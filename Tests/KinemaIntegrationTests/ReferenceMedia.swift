@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
@preconcurrency import CoreVideo
import Foundation
import KinemaCore
import KinemaRender
import IOSurface
import Metal
import VideoToolbox

/// Generated camera-like motion, texture and time markers, encoded by Apple's hardware paths.
struct ReferenceMedia {
    private struct ClipFormat {
        let name: String
        let size: PixelSize
        let rate: Int
        var tenBit = false
        var frames = 1_800
        var rotatedHDR = false
        var ramp = false
    }

    static func prepare(in cache: URL) async throws {
        let formats: [ClipFormat] = [
            .init(name: "r1-a", size: .hd1080, rate: 20_000_000),
            .init(name: "r1-b", size: .hd1080, rate: 20_000_000),
            .init(name: "r1-c", size: .hd1080, rate: 20_000_000),
            .init(name: "r4k-main10", size: .uhd4K, rate: 50_000_000, tenBit: true),
            .init(name: "r4k-avc", size: .uhd4K, rate: 50_000_000),
        ]
        for (seed, format) in formats.enumerated() {
            let url = url(format.name, in: cache)
            if FileManager.default.fileExists(atPath: url.path) { continue }
            print("Encoding reference \(format.name)")
            let pending = cache.appending(path: "reference-pending.mov")
            if FileManager.default.fileExists(atPath: pending.path) { try FileManager.default.removeItem(at: pending) }
            defer { try? FileManager.default.removeItem(at: pending) }
            try await write(pending, format: format, seed: seed)
            try FileManager.default.moveItem(at: pending, to: url)
        }
    }

    static func url(_ name: String, in cache: URL) -> URL {
        cache.appending(path: "v1-\(name).mov")
    }

    static func shortClip(in directory: URL, name: String, seed: Int = 0, ramp: Bool = false,
                          rotatedHDR: Bool = false) async throws -> URL {
        let url = directory.appending(path: name + ".mov")
        let size = ramp ? PixelSize(width: 1_024, height: 96) : PixelSize(width: 320, height: 180)
        try await write(url, format: .init(name: name, size: size, rate: ramp ? 8_000_000 : 3_000_000,
                                           tenBit: ramp || rotatedHDR, frames: 30, rotatedHDR: rotatedHDR, ramp: ramp),
                        seed: seed)
        return url
    }

    private static func write(_ url: URL, format: ClipFormat, seed: Int) async throws {
        let device = try RenderDevice.shared()
        let shader = try await device.device.makeLibrary(source: source, options: nil)
        guard let function = shader.makeFunction(name: "scene") else { throw KinemaError("The reference shader is missing.") }
        let generator = try await device.device.makeComputePipelineState(function: function)
        let size = format.size
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var properties: [String: Any] = [
            AVVideoAverageBitRateKey: format.rate, AVVideoMaxKeyFrameIntervalKey: 60,
            AVVideoExpectedSourceFrameRateKey: 30, AVVideoAllowFrameReorderingKey: true,
            kVTCompressionPropertyKey_DataRateLimits as String: [format.rate / 4, 1],
        ]
        if format.tenBit { properties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel }
        let color = [
            AVVideoColorPrimariesKey: format.rotatedHDR ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: format.rotatedHDR ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: format.rotatedHDR ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: format.tenBit ? AVVideoCodecType.hevc : .h264,
            AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: properties, AVVideoColorPropertiesKey: color,
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true],
        ])
        if format.rotatedHDR { video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(size.height), ty: 0) }
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
        ])
        guard writer.canAdd(video), writer.canAdd(audio) else { throw KinemaError("Couldn't configure reference encoding.") }
        nonisolated(unsafe) let picture = writer.inputPixelBufferReceiver(for: video, pixelBufferAttributes: nil)
        nonisolated(unsafe) let sound = writer.inputReceiver(for: audio)
        let formatType = format.tenBit ? PixelFormats.yuv10 : PixelFormats.yuv8
        guard writer.startWriting() else { throw writer.error ?? KinemaError("Couldn't start reference encoding.") }
        writer.startSession(atSourceTime: .zero)
        do {
            try await withThrowingDiscardingTaskGroup { group in
                group.addTask {
                    let tone = try ReferenceTone()
                    for index in 0..<format.frames {
                        try Task.checkCancellation()
                        nonisolated(unsafe) let sample = try tone.sample(at: index)
                        try await sound.append(CMReadySampleBuffer(unsafeBuffer: sample))
                    }
                    sound.finish()
                }
                group.addTask {
                    var pool: CVPixelBufferPool?
                    let attributes = [
                        kCVPixelBufferWidthKey: size.width, kCVPixelBufferHeightKey: size.height,
                        kCVPixelBufferPixelFormatTypeKey: formatType,
                        kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:],
                    ] as [CFString: Any]
                    CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
                    guard let pool else { throw KinemaError("Couldn't make a pool for reference footage.") }
                    for index in 0..<format.frames {
                        try Task.checkCancellation()
                        var output: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
                        guard let buffer = output else { throw KinemaError("Couldn't allocate a reference frame.") }
                        try await draw(buffer, tenBit: format.tenBit, index: index, seed: seed, ramp: format.ramp, hdr: format.rotatedHDR,
                                       device: device, generator: generator)
                        nonisolated(unsafe) let completed = buffer
                        try await picture.append(CVReadOnlyPixelBuffer(unsafeBuffer: completed), with: CMTime(value: Int64(index), timescale: 30))
                    }
                    picture.finish()
                }
            }
            writer.endSession(atSourceTime: CMTime(value: Int64(format.frames), timescale: 30))
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? KinemaError("Couldn't finish reference encoding.") }
        } catch {
            writer.cancelWriting()
            throw error
        }
    }

    private static func draw(_ buffer: CVPixelBuffer, tenBit: Bool, index: Int, seed: Int, ramp: Bool, hdr: Bool,
                             device: RenderDevice, generator: any MTLComputePipelineState) async throws {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else {
            throw KinemaError("The reference frame needs an IOSurface.")
        }
        func texture(_ plane: Int, _ format: MTLPixelFormat) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: CVPixelBufferGetWidthOfPlane(buffer, plane),
                height: CVPixelBufferGetHeightOfPlane(buffer, plane), mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderWrite
            guard let result = device.device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane) else {
                throw KinemaError("Couldn't make a reference frame's Metal plane.")
            }
            return result
        }
        let luma = try texture(0, tenBit ? .r16Unorm : .r8Unorm)
        let chroma = try texture(1, tenBit ? .rg16Unorm : .rg8Unorm)
        guard let command = device.queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw KinemaError("Couldn't start drawing reference footage.")
        }
        var input = SIMD4<UInt32>(UInt32(index), UInt32(seed), tenBit ? 1 : 0, ramp ? 1 : hdr ? 2 : 0)
        encoder.setComputePipelineState(generator)
        encoder.setTexture(luma, index: 0)
        encoder.setTexture(chroma, index: 1)
        encoder.setBytes(&input, length: MemoryLayout.size(ofValue: input), index: 0)
        encoder.dispatchThreads(MTLSize(width: chroma.width, height: chroma.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            command.addCompletedHandler { _ in done.resume() }
            command.commit()
        }
        if let error = command.error { throw error }
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    uint grain(uint2 p, uint s) {
        uint n = p.x * 0x9e3779b9u ^ p.y * 0x85ebca6bu ^ s;
        n = (n ^ (n >> 16)) * 0x7feb352du;
        return (n ^ (n >> 15)) & 255;
    }

    // A changing binary slate gives every frame an unambiguous marker.
    constant uint letters[] = {0x5b6d, 0x7497, 0x7bf7, 0x79cf, 0x7fed, 0x2bed};
    float luma(uint2 p, float2 uv, uint t, uint seed) {
        float2 slide = uv + float2(float(t) * 0.0024, float(t) * 0.0011);
        float detail = sin(slide.x * 104 + sin(slide.y * 51)) * sin(slide.y * 129);
        float grainValue = float(grain(p + uint2(t * 3, t), seed * 17389)) / 255 - 0.5;
        float weave = float(grain((p + uint2(t * 4, t * 2)) / 8, seed)) / 255 - 0.5;
        float bands = sin(slide.x * (13 + seed) + slide.y * 23);
        float picture = 0.39 + 0.24 * uv.x + 0.12 * bands + 0.085 * detail + 0.12 * grainValue + 0.16 * weave;
        float2 center = float2(0.5 + 0.33 * sin(float(t) * 0.019 + seed),
                               0.49 + 0.28 * cos(float(t) * 0.012 + seed));
        float2 distance = abs(float2(1.78, 1) * (uv - center));
        if (length(distance) < 0.13) picture = 0.73 - 0.3 * detail + 0.12 * weave;
        if (all(distance < float2(0.103, 0.056))) picture = 0.18 + 0.25 * uv.y;

        float2 slate = (uv - float2(0.04, 0.075)) * float2(104, 60);
        if (all(slate >= 0) && slate.x < 24 && slate.y < 8) {
            uint2 cell = uint2(slate);
            if (cell.y < 5 && cell.x % 4 < 3 &&
                (letters[cell.x / 4] & (1u << (cell.y * 3 + cell.x % 4)))) picture = 0.94;
            if (cell.y == 7 && cell.x < 11) picture = (t & (1u << cell.x)) ? 0.94 : 0.1;
        }
        return picture;
    }

    kernel void scene(texture2d<float, access::write> y [[texture(0)]],
                      texture2d<float, access::write> c [[texture(1)]],
                      constant uint4 &input [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        float2 size = float2(y.get_width(), y.get_height());
        float2 uv = (float2(2 * p) + 1) / size;
        float2 tint = float2(sin(uv.x * 12 + uv.y * 4 + float(input.x) * 0.013 + input.y),
                             cos(uv.y * 9 - uv.x * 6 + float(input.x) * 0.019 + input.y));
        float2 cbcr = input.w == 1 ? float2(128) : 128 + (input.w == 2 ? 13 : 43) * tint;
        cbcr = input.z ? round(cbcr * 4) * (64.0 / 65535) : cbcr / 255;
        c.write(float4(cbcr, 0, 0), p);
        for (uint row = 0; row < 2; ++row) {
            for (uint col = 0; col < 2; ++col) {
                uint2 pixel = 2 * p + uint2(col, row);
                float2 at = (float2(pixel) + 0.5) / size;
                float level = input.w == 1 ? at.x : luma(pixel, at, input.x, input.y);
                if (input.w == 2) level = 0.21 + 0.49 * level;
                float code = 16 + 219 * clamp(level, 0.0, 1.0);
                y.write(float4(input.z ? round(code * 4) * (64.0 / 65535) : code / 255), pixel);
            }
        }
    }
    """
}

/// A stereo burst at each whole second allows a round trip to check sound and time.
private struct ReferenceTone {
    let format: CMAudioFormatDescription
    let quiet: CMBlockBuffer
    let burst: CMBlockBuffer
    static let frames = 1_600

    init() throws {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
            mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
        guard let desc else { throw KinemaError("Couldn't describe the reference sound.") }
        format = desc
        quiet = try Self.block(loud: false)
        burst = try Self.block(loud: true)
    }

    private static func block(loud: Bool) throws -> CMBlockBuffer {
        var samples: [Float] = []
        samples.reserveCapacity(frames * 2)
        for i in 0..<frames {
            let t = Double(i) / 48_000
            let window = pow(sin(.pi * Double(i) / Double(frames)), 2)
            let gain = loud ? 0.17 : 0.018
            samples.append(Float(gain * window * sin(2 * .pi * 480 * t)))
            samples.append(Float(gain * window * sin(2 * .pi * 720 * t)))
        }
        let length = samples.count * MemoryLayout<Float>.size
        var memory: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
                                           blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                           offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &memory)
        guard let memory else { throw KinemaError("Couldn't allocate reference sound.") }
        let status = samples.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: memory, offsetIntoDestination: 0, dataLength: length)
        }
        guard status == noErr else { throw KinemaError("Couldn't initialize reference sound.") }
        return memory
    }

    func sample(at index: Int) throws -> CMSampleBuffer {
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: index.isMultiple(of: 30) ? burst : quiet, formatDescription: format,
            sampleCount: Self.frames, presentationTimeStamp: CMTime(value: Int64(index * Self.frames), timescale: 48_000),
            packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample else { throw KinemaError("Couldn't make the reference audio packet.") }
        return sample
    }
}
