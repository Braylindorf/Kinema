@preconcurrency import AVFoundation
import ImageIO
import KinemaCore
import UniformTypeIdentifiers

extension MediaLibrary {
    /// Delivers equally spaced thumbnail positions in source order. Cancelling the consumer cancels decoding.
    public func filmstrip(for asset: MediaAsset, range: TimeRange, count: Int, maxPixelHeight: Int) -> AsyncStream<(MediaTime, CGImage)> {
        let cursor = FilmstripCursor()
        return AsyncStream(unfolding: {
            guard !range.isEmpty else { return nil }
            while !Task.isCancelled, let i = await cursor.take(until: count) {
                let time = range.start + MediaTime(ticks: MediaTime.mulDiv(range.duration.ticks, Int64(i), Int64(count), rounding: .down))
                if let image = await self.thumbnail(for: asset, at: time, maxPixelHeight: maxPixelHeight) {
                    return (time, image)
                }
            }
            return nil
        })
    }
}

private actor FilmstripCursor {
    private var index = 0
    func take(until count: Int) -> Int? {
        guard index < count else { return nil }
        defer { index += 1 }
        return index
    }
}

/// The image cache and LRU counters share a lock. Each decode owns its generator and cancellation handler.
final class ThumbnailStore: @unchecked Sendable {
    private struct Item { let id: UUID; let image: CGImage; var age: UInt64 }
    private let lock = NSLock()
    private var images: [String: Item] = [:]
    private var clock: UInt64 = 0
    private var cost = 0
    private let budget = min(Int(ProcessInfo.processInfo.physicalMemory / 100), 32 << 20)
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))

    init() {
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            lock.withLock { images.removeAll(); cost = 0 }
        }
        pressure.resume()
    }
    deinit { pressure.cancel() }
    var memoryBytes: Int { lock.withLock { cost } }
    func purge() { lock.withLock { images.removeAll(); cost = 0 } }
    func forget(_ id: UUID) {
        lock.withLock {
            for (key, item) in images where item.id == id {
                images[key] = nil; cost -= item.image.height * item.image.bytesPerRow
            }
        }
    }

    func image(_ asset: MediaAsset, _ time: MediaTime, _ height: Int, directory: URL) async -> CGImage? {
        guard let info = asset.info.video, height > 0 else { return nil }
        let work = Task.detached(priority: .utility) { () -> CGImage? in
            let scope = FileScope(asset)
            defer { withExtendedLifetime(scope) {} }
            let t = asset.kind == .image ? MediaTime.zero : max(.zero, min(time, asset.info.duration - info.frameRate.frameDuration))
            guard let key = try? DiskCache.key(scope.url, "thumbnail-\(t.ticks)-\(height)"), !Task.isCancelled else { return nil }
            let folder = directory.appending(path: "Thumbnails")
            let file = folder.appending(path: key + ".png")
            if let hit = self.lock.withLock({ () -> CGImage? in
                self.clock &+= 1
                self.images[key]?.age = self.clock
                return self.images[key]?.image
            }) { DiskBudget.touch(file); return hit }
            let image: CGImage
            if FileManager.default.fileExists(atPath: file.path), let src = CGImageSourceCreateWithURL(file as CFURL, nil),
               let cached = CGImageSourceCreateImageAtIndex(src, 0, nil) { DiskBudget.touch(file); image = cached }
            else {
                let h = min(height, info.displaySize.height)
                let w = max(1, Int((Double(h) * info.displaySize.aspectRatio).rounded()))
                if asset.kind == .image || ImageFrames.handles(info) {
                    let sample = ImageFrames.handles(info) ? (try? ImageFrames(scope.url, info: info))?.sample(t) : nil
                    guard let src = CGImageSourceCreateWithURL((sample?.url ?? scope.url) as CFURL, nil),
                          let result = CGImageSourceCreateThumbnailAtIndex(src, sample?.index ?? 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: max(w, h),
                            kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
                    image = result
                } else {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: scope.url))
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: w, height: h)
                    generator.requestedTimeToleranceAfter = .zero
                    guard let result = await withTaskCancellationHandler(operation: { try? await generator.image(at: t.cmTime) },
                                                                        onCancel: { generator.cancelAllCGImageGeneration() }) else { return nil }
                    image = result.image
                }
                guard !Task.isCancelled else { return nil }
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let data = NSMutableData()
                if let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, image, nil)
                    if CGImageDestinationFinalize(dest) { try? (data as Data).write(to: file, options: .atomic) }
                }
            }
            self.lock.withLock {
                self.clock &+= 1
                if self.images[key] == nil { self.cost += image.height * image.bytesPerRow }
                self.images[key] = Item(id: asset.id, image: image, age: self.clock)
                while self.cost > self.budget, let victim = self.images.min(by: { $0.value.age < $1.value.age }) {
                    self.images[victim.key] = nil
                    self.cost -= victim.value.image.height * victim.value.image.bytesPerRow
                }
            }
            return image
        }
        return await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
    }
}
