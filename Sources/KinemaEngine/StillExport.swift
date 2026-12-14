import Foundation
import ImageIO
import KinemaCore
import UniformTypeIdentifiers

/// Still image file formats supported by the engine.
public enum StillExportFormat: String, CaseIterable, Sendable {
    case png, jpeg, tiff

    fileprivate var type: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .tiff: .tiff
        }
    }
}

extension PlaybackEngine {
    /// Exports one exact timeline picture through ImageIO. The transport stays where it was.
    public func exportStill(at time: MediaTime, to url: URL, format: StillExportFormat,
                            jpegQuality: Double = 0.9) async throws {
        let frame = try await renderFrame(at: time)
        try Task.checkCancellation()
        guard let image = PixelBuffers.cgImage(from: frame.pixelBuffer) else {
            throw KinemaError("Couldn't read the rendered picture for still export.")
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.type.identifier as CFString, 1, nil) else {
            throw KinemaError("Couldn't create a still image in the selected format.")
        }
        let properties = [kCGImageDestinationLossyCompressionQuality: min(max(jpegQuality, 0), 1)] as CFDictionary
        CGImageDestinationAddImage(destination, image, format == .jpeg ? properties : nil)
        guard CGImageDestinationFinalize(destination) else {
            throw KinemaError("Couldn't encode the still image.")
        }
        try Task.checkCancellation()
        do {
            try (data as Data).write(to: url, options: .atomic)
        } catch {
            throw KinemaError("Couldn't save “\(url.lastPathComponent)”: \(error.localizedDescription)")
        }
    }
}
