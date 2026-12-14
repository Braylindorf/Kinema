// OWNER: lead (contract). The public API is fixed; the bodies are stand-ins the Media owner replaces.
import Foundation

/// How much the media library is holding, for the Settings window.
public struct MediaCacheUsage: Hashable, Sendable {
    /// Decoded frames and thumbnails in memory, in bytes.
    public var memoryBytes: Int64
    /// Conformed sound, peak data, thumbnails and proxies on disk, in bytes.
    public var diskBytes: Int64

    public init(memoryBytes: Int64, diskBytes: Int64) {
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
    }
}

extension MediaLibrary {
    /// What the caches hold right now. Cheap enough to call when the Settings window opens.
    public var cacheUsage: MediaCacheUsage {
        MediaCacheUsage(memoryBytes: Int64(pictures.memoryBytes + thumbnails.memoryBytes),
                        diskBytes: cachePolicy.size(in: cacheDirectory) + proxies.diskBytes)
    }

    /// The folder persistent caches live in.
    public var cacheLocation: URL { cacheDirectory }

    /// Caps the decoded-frame cache. Nil (the default) = chosen from physical memory.
    /// Lowering it evicts at once.
    public func setFrameCacheBudget(bytes: Int64?) { pictures.setBudget(bytes) }

    /// Caps what is kept on disk; the least recently used files go first. Nil = no cap.
    public func setDiskCacheBudget(bytes: Int64?) { cachePolicy.set(bytes, in: cacheDirectory) }

    /// Empties the memory caches and deletes everything on disk that can be rebuilt (conformed
    /// sound, peaks, thumbnails), leaving proxies the person asked for. Media in use is re-read on demand.
    public func clearCaches() throws {
        pictures.purge()
        thumbnails.purge()
        sound.purge()
        try cachePolicy.clear(in: cacheDirectory)
    }
}
