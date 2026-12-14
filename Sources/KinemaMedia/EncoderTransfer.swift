import PrismColorVideo
import KinemaCore
import VideoToolbox

/// One converter and IOSurface pool per writer. All calls are serialized by the MovieWriter contract.
final class EncoderTransfer {
    private let session: VTPixelTransferSession
    private let pool: CVPixelBufferPool

    init(_ size: PixelSize, codec: VideoCodec) throws {
        var created: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &created) == noErr, let created else {
            throw KinemaError("The pixel transfer session could not be opened.")
        }
        session = created
        let format: OSType = switch codec {
        case .proRes4444: kCVPixelFormatType_64ARGB
        case .hevc10: PixelFormats.yuv10
        case .h264, .hevc: PixelFormats.yuv8
        default: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        }
        let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: size.width, kCVPixelBufferHeightKey: size.height,
                                      kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        var buffers: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &buffers) == noErr, let buffers else {
            throw KinemaError("The encoder pixel buffer pool could not be created.")
        }
        pool = buffers
        let signal = try Rec709ExportTagging.bt709.export().signal
        let matrix = try VideoColorBridge.attachmentValue(for: signal.matrix)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: matrix as CFString?)
    }
    func convert(_ source: CVPixelBuffer) throws -> CVPixelBuffer {
        var dest: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dest) == noErr, let dest,
              VTPixelTransferSessionTransferImage(session, from: source, to: dest) == noErr else {
            throw KinemaError("The high-precision picture could not be converted for encoding.")
        }
        return dest
    }
}
