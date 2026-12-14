import PrismColorCore
import PrismColorVideo
@preconcurrency import AVFoundation
import ImageIO
import KinemaCore
import UniformTypeIdentifiers

/// A resolved original can be moved or temporarily offline. Retain the returned URL's scope while reading it.
public enum MediaLocation: Sendable {
    case available(URL), moved(URL), offline
}

extension MediaLibrary {
    /// Resolves a saved bookmark without opening UI or mounting volumes.
    public func location(of asset: MediaAsset) -> MediaLocation {
        let scope = FileScope(asset)
        defer { withExtendedLifetime(scope) {} }
        guard FileManager.default.fileExists(atPath: scope.url.path) else { return .offline }
        return scope.url.standardizedFileURL == asset.url.standardizedFileURL ? .available(scope.url) : .moved(scope.url)
    }
}

final class FileScope: Sendable {
    let url: URL
    let active: Bool
    init(_ url: URL) { self.url = url; active = url.startAccessingSecurityScopedResource() }
    convenience init(_ asset: MediaAsset) {
        var url = asset.url
        if let bookmark = asset.bookmark {
            var stale = false
            let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            let resolved = (try? URL(resolvingBookmarkData: bookmark, options: options.union(.withSecurityScope),
                                     relativeTo: nil, bookmarkDataIsStale: &stale))
                ?? (try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale))
            if let resolved, resolved.isFileURL { url = resolved }
        }
        self.init(url)
    }
    deinit { if active { url.stopAccessingSecurityScopedResource() } }
}

enum MediaInspector {
    static func sequence(_ url: URL, _ rate: FrameRate) async throws -> MediaAsset {
        guard url.isFileURL else { throw KinemaError("Choose media on disk.") }
        let scope = FileScope(url)
        defer { withExtendedLifetime(scope) {} }
        let files = try ImageFrames.run(at: url)
        guard let first = files.first else { throw KinemaError("The sequence contains no images.") }
        var asset = try await inspect(first)
        asset.kind = .video
        asset.url = url
        asset.bookmark = (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])) ?? (try? url.bookmarkData())
        asset.info.video?.codec = ImageFrames.numbered
        asset.info.video?.frameRate = rate
        asset.info.duration = rate.time(ofFrame: files.count)
        return asset
    }
    static func inspect(_ url: URL) async throws -> MediaAsset {
        guard url.isFileURL else { throw KinemaError("Choose media on disk.") }
        let scope = FileScope(url)
        defer { withExtendedLifetime(scope) {} }
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return try await sequence(url, .fps30) }
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let info: MediaInfo
        let kind: MediaKind
        do {
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
                info = try stillInfo(url, size)
                kind = info.duration > .zero ? .video : .image
            } else {
                let av = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                async let duration = av.load(.duration)
                let tracks = try await av.load(.tracks)
                let video = try await videoInfo(tracks.first { $0.mediaType == .video })
                let audio = try await audioInfo(tracks.first { $0.mediaType == .audio })
                let length = try await duration
                guard length.isNumeric, length > .zero else { throw KinemaError("The media has no playable duration.") }
                info = MediaInfo(duration: MediaTime(length), video: video, audio: audio,
                                          startTimecode: timecode(av, tracks.first { $0.mediaType == .timecode }), fileSize: size)
                guard info.video != nil || info.audio != nil else { throw KinemaError("The file has no readable tracks.") }
                kind = info.video == nil ? .audio : .video
            }
        } catch {
            throw KinemaError("Couldn’t open “\(url.lastPathComponent)”: \(error.localizedDescription)")
        }
        var asset = MediaAsset(name: url.deletingPathExtension().lastPathComponent, url: url, kind: kind, info: info)
        asset.bookmark = (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]))
            ?? (try? url.bookmarkData())
        return asset
    }

    private static func timecode(_ av: AVAsset, _ track: AVAssetTrack?) -> MediaTime? {
        guard let track, let reader = try? AVAssetReader(asset: av) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            if let format = sample.formatDescription, let data = sample.dataBuffer {
                return timecodeValue(format, data)
            }
        }
        return nil
    }

    private static func timecodeValue(_ format: CMFormatDescription, _ data: CMBlockBuffer) -> MediaTime? {
        var value: Int64 = 0
        switch format.mediaSubType.rawValue {
        case kCMTimeCodeFormatType_TimeCode32:
            var word: Int32 = 0
            guard CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: 4, destination: &word) == noErr else { return nil }
            value = Int64(Int32(bigEndian: word))
        case kCMTimeCodeFormatType_TimeCode64:
            guard CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: 8, destination: &value) == noErr else { return nil }
            value = Int64(bigEndian: value)
        default: return nil
        }
        return MediaTime(CMTimeMultiplyByRatio(CMTime(value: value, timescale: CMTimeCodeFormatDescriptionGetFrameDuration(format).timescale),
                                              multiplier: Int32(clamping: CMTimeCodeFormatDescriptionGetFrameDuration(format).value), divisor: 1))
    }

    private static func stillInfo(_ url: URL, _ bytes: Int64) throws -> MediaInfo {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else {
            throw KinemaError("The image header could not be read.")
        }
        let swapped = (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let profile = p[kCGImagePropertyProfileName] as? String ?? ""
        var color = ColorInfo.sRGB
        if profile.contains("P3") { color.primaries = .p3 }
        let video = VideoStreamInfo(encodedSize: PixelSize(width: w, height: h),
                                    displaySize: PixelSize(width: swapped ? h : w, height: swapped ? w : h),
                                    frameRate: .fps30, codec: "still", bitDepth: p[kCGImagePropertyDepth] as? Int ?? 8,
                                    hasAlpha: p[kCGImagePropertyHasAlpha] as? Bool ?? false, color: color, isIntraOnly: true)
        if let duration = ImageFrames.animationEnds(src).last {
            var stream = video
            stream.codec = ImageFrames.animated
            stream.frameRate = FrameRate(approximating: Double(CGImageSourceGetCount(src)) / duration.seconds)
            return MediaInfo(duration: duration, video: stream, fileSize: bytes)
        }
        return MediaInfo(duration: .zero, video: video, fileSize: bytes)
    }

    private static func audioInfo(_ track: AVAssetTrack?) async throws -> AudioStreamInfo? {
        guard let track, let format = try await track.load(.formatDescriptions).first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
        return AudioStreamInfo(sampleRate: asbd.mSampleRate, channelCount: Int(asbd.mChannelsPerFrame),
                               codec: MediaLibrary.fourCC(asbd.mFormatID))
    }

    // A malformed optional attachment should not discard the other usable fields.
    static func videoSignal(_ format: CMFormatDescription) -> VideoSignalDescription {
        if let metadata = try? VideoColorBridge.metadata(of: format) { return metadata.signal }
        func value(_ key: CFString) -> String {
            CMFormatDescriptionGetExtension(format, extensionKey: key) as? String ?? ""
        }
        let full = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo)
        return VideoSignalDescription(
            primaries: (try? VideoColorBridge.primaries(attachmentValue: value(kCMFormatDescriptionExtension_ColorPrimaries))) ?? .unspecified,
            transfer: (try? VideoColorBridge.transfer(attachmentValue: value(kCMFormatDescriptionExtension_TransferFunction))) ?? .unspecified,
            matrix: (try? VideoColorBridge.matrix(attachmentValue: value(kCMFormatDescriptionExtension_YCbCrMatrix))) ?? .unspecified,
            range: full as? Bool == true ? .full : .narrow)
    }

    private static func videoInfo(_ track: AVAssetTrack?) async throws -> VideoStreamInfo? {
        guard let track else { return nil }
        let (formats, transform, fps) = try await track.load(.formatDescriptions, .preferredTransform, .nominalFrameRate)
        guard let f = formats.first else { return nil }
        let dims = CMVideoFormatDescriptionGetDimensions(f)
        let display = CMVideoFormatDescriptionGetPresentationDimensions(f, usePixelAspectRatio: true, useCleanAperture: true)
            .applying(transform)
        let codec = MediaLibrary.fourCC(CMFormatDescriptionGetMediaSubType(f))
        let ext = (CMFormatDescriptionGetExtensions(f) as NSDictionary?) ?? [:]
        let signal = videoSignal(f)
        let color = ColorInfo(signal: signal, standardDefinition: dims.height <= 576)
        let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Data]
        // ISO/IEC 14496-15 HEVCDecoderConfigurationRecord.bitDepthLumaMinus8.
        let config = atoms?["hvcC"]
        let hevcDepth: Int? = config.flatMap { $0.count > 17 ? 8 + Int($0[17] & 7) : nil }
        let alpha = codec == "ap4h" || codec == "ap4x" || codec == "muxa" || ext[kCMFormatDescriptionExtension_ContainsAlphaChannel] as? Bool == true
        return VideoStreamInfo(encodedSize: PixelSize(width: Int(dims.width), height: Int(dims.height)),
                               displaySize: PixelSize(width: Int(abs(display.width).rounded()), height: Int(abs(display.height).rounded())),
                               frameRate: FrameRate(approximating: fps.isFinite ? Double(fps) : 30),
                               rotationDegrees: (Int((atan2(transform.b, transform.a) * 180 / .pi).rounded()) + 360) % 360,
                               codec: codec, bitDepth: ext[kCMFormatDescriptionExtension_BitsPerComponent] as? Int ?? hevcDepth ?? (codec.hasPrefix("ap") ? (alpha ? 12 : 10) : 8),
                               hasAlpha: alpha, color: color, isIntraOnly: codec.hasPrefix("ap") || ["jpeg", "mjpa", "mjpb", "png"].contains(codec))
    }
}

extension MediaLibrary {
    /// Inspects up to four files concurrently and preserves the order from the open panel.
    public func importAssets(at urls: [URL]) async throws -> [MediaAsset] {
        try await withThrowingTaskGroup(of: (Int, MediaAsset).self) { group in
            var result = [MediaAsset?](repeating: nil, count: urls.count)
            for (index, url) in urls.enumerated() {
                if index >= 4, let (i, asset) = try await group.next() { result[i] = asset }
                group.addTask { (index, try await self.importAsset(at: url)) }
            }
            for try await (i, asset) in group { result[i] = asset }
            return result.compactMap { $0 }
        }
    }

    /// Checks display intervals from the sample table, without decoding or delaying import.
    /// A one-tick rounding difference is common in constant-rate files with coarse track timescales.
    public func hasVariableFrameRate(for asset: MediaAsset) async throws -> Bool {
        guard asset.kind == .video else { return false }
        let scope = FileScope(asset)
        defer { withExtendedLifetime(scope) {} }
        if let info = asset.info.video, ImageFrames.handles(info) {
            let images = try ImageFrames(scope.url, info: info)
            guard let first = images.ends.first else { return false }
            return zip(images.ends, images.ends.dropFirst()).contains { abs((($1 - $0) - first).ticks) > 1 }
        }
        let av = AVURLAsset(url: scope.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await av.loadTracks(withMediaType: .video).first,
              let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else {
            throw KinemaError("The movie’s frame timing could not be inspected.")
        }
        let scale = try await track.load(.naturalTimeScale)
        var previous = cursor.presentationTimeStamp
        var smallest = Int64.max, largest: Int64 = 0
        while cursor.stepInPresentationOrder(byCount: 1) != 0 {
            try Task.checkCancellation()
            let pts = cursor.presentationTimeStamp
            let delta = CMTimeConvertScale(CMTimeSubtract(pts, previous), timescale: scale, method: .default).value
            smallest = min(smallest, delta)
            largest = max(largest, delta)
            if largest - smallest > 1 { return true }
            previous = pts
        }
        return false
    }
}
