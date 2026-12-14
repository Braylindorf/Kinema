// OWNER: lead (contract)
import CoreVideo
import Foundation

/// One picture: a decoded source frame, or a finished frame from the compositor. The single currency
/// for pictures between modules.
///
/// The pixel buffer is IOSurface-backed, so on Apple silicon's unified memory the same pages are the
/// decoder's output, a Metal texture, the viewer's layer contents and the encoder's input: a frame is
/// never copied on its way from the file to the screen or to the exported movie.
///
/// A `VideoFrame` is immutable once made. Never write into the pixel buffer of a frame you were given.
public struct VideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    /// Source frames: the frame's presentation time in its file. Composited frames: the timeline time.
    public let time: MediaTime
    public let color: ColorInfo
    /// Clockwise quarter turns still to apply for display: 0, 90, 180 or 270. Decoders hand frames over
    /// as encoded and the compositor rotates on the GPU. Always 0 for composited frames.
    public let rotationDegrees: Int

    public init(pixelBuffer: CVPixelBuffer, time: MediaTime, color: ColorInfo = .rec709, rotationDegrees: Int = 0) {
        self.pixelBuffer = pixelBuffer
        self.time = time
        self.color = color
        self.rotationDegrees = rotationDegrees
    }

    /// The buffer's size in pixels, before rotation.
    public var size: PixelSize {
        PixelSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
    }

    public var pixelFormat: OSType { CVPixelBufferGetPixelFormatType(pixelBuffer) }
}

/// The decoded frames a composition needs, by request.
public struct SourceFrames: Sendable {
    public var frames: [MediaFrameRequest: VideoFrame]

    public init(_ frames: [MediaFrameRequest: VideoFrame] = [:]) { self.frames = frames }

    public subscript(request: MediaFrameRequest) -> VideoFrame? {
        get { frames[request] }
        set { frames[request] = newValue }
    }
}

/// Pixel formats modules exchange. Decoders produce the first three (whichever the file is closest to);
/// the compositor produces `bgra8` for display and 8-bit export and `rgba16Float`/`yuv10` paths where depth matters.
public enum PixelFormats {
    /// 8-bit 4:2:0 bi-planar, video range ('420v').
    public static let yuv8 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    /// 10-bit 4:2:0 bi-planar, video range ('x420').
    public static let yuv10 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    /// 8-bit BGRA, premultiplied alpha (stills, ProRes 4444 with alpha, compositor output).
    public static let bgra8 = kCVPixelFormatType_32BGRA
    /// 16-bit float RGBA, premultiplied alpha (high-precision compositor output).
    public static let rgba16Float = kCVPixelFormatType_64RGBAHalf
}
