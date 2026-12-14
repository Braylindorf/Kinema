import CryptoKit
import Foundation

enum DiskCache {
    /// Includes inode, size and subsecond mtime so an overwrite at the same path invalidates every derivative.
    static func key(_ url: URL, _ variant: String) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let identity = [url.standardizedFileURL.path, String(describing: attributes[.systemFileNumber]),
                        String(describing: attributes[.size]),
                        String((attributes[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern ?? 0), variant]
        return SHA256.hash(data: Data(identity.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Only published SHA-256 derivatives belong to this policy. Staging inodes and proxies
/// remain valid during a purge. Existing mmap readers retain an unlinked inode.
final class DiskBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var cap: Int64?
    private struct Entry { let url: URL, date: Date, bytes: Int64 }

    private func entries(_ directory: URL) throws -> [Entry] {
        var entries: [Entry] = []
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        for folder in ["Audio", "Thumbnails"] {
            let base = directory.appending(path: folder)
            guard FileManager.default.fileExists(atPath: base.path),
                  try base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            for file in try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: Array(keys)) {
                let name = folder == "Audio" ? file.lastPathComponent : file.deletingPathExtension().lastPathComponent
                guard name.count == 64, name.allSatisfy(\.isHexDigit),
                      folder == "Audio" || file.pathExtension == "png",
                      let v = try? file.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
                entries.append(Entry(url: file, date: v.contentModificationDate ?? .distantPast, bytes: Int64(v.fileSize ?? 0)))
            }
        }
        return entries
    }

    func size(in directory: URL) -> Int64 { lock.withLock { (try? entries(directory).reduce(0) { $0 + $1.bytes }) ?? 0 } }
    func clear(in directory: URL) throws { try lock.withLock { try trim(0, directory) } }
    func set(_ bytes: Int64?, in directory: URL) {
        lock.withLock {
            cap = bytes.map { max(0, $0) }
            if let cap { try? trim(cap, directory) }
        }
    }
    /// Called after every file written to the cache. Trimming lists the whole cache, so a burst of
    /// thumbnails must not trim once per file: at most one trim every few seconds (the cap may be
    /// overshot briefly, by what is written in that time).
    func enforce(in directory: URL) {
        lock.withLock {
            guard let cap else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now &- lastEnforced > 10_000_000_000 else { return }
            lastEnforced = now
            try? trim(cap, directory)
        }
    }
    private var lastEnforced: UInt64 = 0
    private func trim(_ limit: Int64, _ directory: URL) throws {
        let files = try entries(directory)
        var total = files.reduce(Int64(0)) { $0 + $1.bytes }
        for file in files.sorted(by: { $0.date < $1.date }) {
            guard total > limit else { break }
            do { try FileManager.default.removeItem(at: file.url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            total -= file.bytes
        }
    }

    static func touch(_ file: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
    }
}
