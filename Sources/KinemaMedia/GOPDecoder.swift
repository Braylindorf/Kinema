@preconcurrency import AVFoundation
import KinemaCore
import VideoToolbox

/// Actor-confined compressed-sample decoder for random AVC/HEVC seeks. AVAssetReader remains
/// the sequential path. An independent GOP can reuse the hardware session at its sync sample.
final class GOPDecoder {
    private let generator: AVSampleBufferGenerator
    private var session: VTDecompressionSession?
    private var next: AVSampleCursor?
    init(_ asset: AVAsset) { generator = AVSampleBufferGenerator(asset: asset, timebase: nil) }
    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    private final class ResultBuffer: @unchecked Sendable {
        // VT owns writes until WaitForAsynchronousFrames has completed.
        var image: CVPixelBuffer?
    }

    func frame(_ target: AVSampleCursor, info: VideoStreamInfo) throws -> CVPixelBuffer? {
        guard target.decodeTimeStamp.isNumeric, let cursor = target.copy() as? AVSampleCursor else { return nil }
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            try Task.checkCancellation()
            if cursor.stepInDecodeOrder(byCount: -1) == 0 { return nil }
        }
        var sample = cursor
        if let next, next.decodeTimeStamp >= cursor.decodeTimeStamp, next.decodeTimeStamp <= target.decodeTimeStamp {
            sample = next
        }
        self.next = nil
        let result = ResultBuffer()
        while true {
            try Task.checkCancellation()
            let last = sample.decodeTimeStamp == target.decodeTimeStamp
            let dependency = sample.currentSampleDependencyInfo
            if last || !dependency.sampleIndicatesWhetherItHasDependentSamples.boolValue || dependency.sampleHasDependentSamples.boolValue {
                let packet = try generator.makeSampleBuffer(for: AVSampleBufferRequest(start: sample))
                guard let format = packet.formatDescription else { return nil }
                if session == nil {
                    let attributes: [CFString: Any] = [
                        kCVPixelBufferPixelFormatTypeKey: info.bitDepth > 8 ? PixelFormats.yuv10 : PixelFormats.yuv8,
                        kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
                        kCVPixelBufferWidthKey: info.encodedSize.width, kCVPixelBufferHeightKey: info.encodedSize.height
                    ]
                    guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                        decoderSpecification: [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary,
                        imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session) == noErr else { return nil }
                }
                guard let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) else { return nil }
                let flags: VTDecodeFrameFlags = last ? [._EnableAsynchronousDecompression] : [._EnableAsynchronousDecompression, ._DoNotOutputFrame]
                let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: packet, flags: flags, infoFlagsOut: nil) { status, _, image, _, _ in
                    if last, status == noErr { result.image = image }
                }
                guard status == noErr else { return nil }
            }
            if last {
                if sample.stepInDecodeOrder(byCount: 1) == 1 { next = sample }
                break
            }
            guard sample.stepInDecodeOrder(byCount: 1) == 1, sample.decodeTimeStamp <= target.decodeTimeStamp else { return nil }
        }
        guard let session, VTDecompressionSessionWaitForAsynchronousFrames(session) == noErr,
              let image = result.image, CVPixelBufferGetWidth(image) == info.encodedSize.width,
              CVPixelBufferGetHeight(image) == info.encodedSize.height else { next = nil; return nil }
        return image
    }
}
