// OWNER: lead (contract)
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import KinemaCore

public enum ContractSupport {
    /// The picture of any frame as a `bgra8` buffer, upright (rotation applied), for reading pixels in
    /// tests whatever format a decoder produced. Uses Core Image, so it is independent of Kinema's renderer.
    public static func bgra(_ frame: VideoFrame) throws -> CVPixelBuffer {
        if frame.pixelFormat == PixelFormats.bgra8, frame.rotationDegrees == 0 { return frame.pixelBuffer }
        var image = CIImage(cvPixelBuffer: frame.pixelBuffer)
        if frame.rotationDegrees != 0 {
            image = image.transformed(by: CGAffineTransform(rotationAngle: -CGFloat(frame.rotationDegrees) * .pi / 180))
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        let size = PixelSize(width: Int(image.extent.width.rounded()), height: Int(image.extent.height.rounded()))
        let output = try PixelBuffers.make(size: size)
        CIContext().render(image, to: output, bounds: image.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return output
    }
}
