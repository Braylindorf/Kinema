import Foundation
import ImageIO
import KinemaCore
import UniformTypeIdentifiers

/// Reconstructed from the original URL when a project reopens. A numbered run is anchored
/// at its first file. Folder imports require a single, unambiguous run.
struct ImageFrames {
    static let numbered = "Image sequence", animated = "Animated image"
    let urls: [URL]
    let ends: [MediaTime]

    static func handles(_ info: VideoStreamInfo) -> Bool { [numbered, animated].contains(info.codec) }

    static func run(at url: URL) throws -> [URL] {
        let directory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        let folder = directory ? url : url.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
        func parts(_ file: URL) -> (String, String, Int)? {
            let stem = file.deletingPathExtension().lastPathComponent
            let suffix = String(stem.reversed().prefix(while: { $0.isASCII && $0.isNumber }).reversed())
            guard let index = Int(suffix) else { return nil }
            return (String(stem.dropLast(suffix.count)), file.pathExtension.lowercased(), index)
        }
        guard let anchor = directory ? files.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }).first : url,
              let (prefix, ext, first) = parts(anchor) else { throw KinemaError("Choose a numbered sequence of image files.") }
        let matches = files.compactMap { file -> (Int, URL)? in
            guard let (p, e, n) = parts(file), p == prefix, e == ext, n >= first else { return nil }
            return (n, file)
        }.sorted { $0.0 < $1.0 }
        var result: [URL] = []
        for (index, file) in matches {
            guard index - first == result.count else { break }
            result.append(file)
        }
        guard !result.isEmpty, !directory || result.count == files.count else {
            throw KinemaError("The folder must contain one consecutively numbered image sequence.")
        }
        return result
    }

    static func animationEnds(_ src: CGImageSource) -> [MediaTime] {
        guard CGImageSourceGetCount(src) > 1, let type = CGImageSourceGetType(src) as String?,
              type == UTType.gif.identifier || type == UTType.png.identifier else { return [] }
        var time = MediaTime.zero
        return (0..<CGImageSourceGetCount(src)).map { index in
            let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
            let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let png = props?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] ?? gif?[kCGImagePropertyGIFDelayTime]
                ?? png?[kCGImagePropertyAPNGUnclampedDelayTime] ?? png?[kCGImagePropertyAPNGDelayTime]) as? Double ?? 0.1
            time = time + MediaTime(seconds: delay.isFinite && delay > 0 ? delay : 0.1)
            return time
        }
    }

    init(_ url: URL, info: VideoStreamInfo) throws {
        if info.codec == Self.numbered {
            urls = try Self.run(at: url)
            ends = (1...urls.count).map { info.frameRate.time(ofFrame: $0) }
        } else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw KinemaError("The animated image could not be opened.") }
            urls = [url]
            ends = Self.animationEnds(source)
        }
        guard !ends.isEmpty else { throw KinemaError("The image sequence has no frames.") }
    }

    func sample(_ t: MediaTime) -> (url: URL, index: Int, start: MediaTime, end: MediaTime) {
        var lo = 0, hi = ends.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ends[mid] <= t { lo = mid + 1 } else { hi = mid }
        }
        let i = min(lo, ends.count - 1)
        return (urls.count == 1 ? urls[0] : urls[i], urls.count == 1 ? i : 0, i == 0 ? .zero : ends[i - 1], ends[i])
    }
}

extension MediaLibrary {
    /// Imports a folder or a numbered run beginning at the selected still, with an explicit playback rate.
    public func importImageSequence(at url: URL, frameRate: FrameRate) async throws -> MediaAsset {
        try await MediaInspector.sequence(url, frameRate)
    }
}
