// OWNER: App workstream (A1). Which assets' files are missing, as one cached answer the project panel and
// the timeline share. Resolving a file goes through `MediaLibrary.location(of:)`, which follows a moved
// file's bookmark; that can take long enough to stall the window, so it never runs on the main thread, and
// only for files that aren't at their recorded path:
// checks run at utility QoS (efficiency cores) and the answer arrives on the main actor. Each asset is
// resolved once per file reference (url and bookmark), and again only when asked to recheck.
import Foundation
import KinemaCore
import KinemaMedia

@MainActor
public final class OfflineMedia {
    /// One per media library (a session's).
    public static func shared(for media: MediaLibrary) -> OfflineMedia {
        let key = ObjectIdentifier(media)
        if let existing = all[key] { return existing }
        let made = OfflineMedia(media: media)
        all[key] = made
        return made
    }
    private static var all: [ObjectIdentifier: OfflineMedia] = [:]

    private struct Reference: Hashable { var url: URL; var bookmark: Data? }

    private let media: MediaLibrary
    private var known: [UUID: (reference: Reference, offline: Bool)] = [:]
    private var checking: Set<UUID> = []
    private var waiting: [() -> Void] = []

    private init(media: MediaLibrary) { self.media = media }

    /// The offline ones among `assets` as known now (unchecked assets count as online).
    public func offline(among assets: [MediaAsset]) -> Set<UUID> {
        Set(assets.filter { asset in known[asset.id].map { $0.reference == Reference(url: asset.url, bookmark: asset.bookmark) && $0.offline } ?? false }.map(\.id))
    }

    /// Checks `assets` not yet checked (or whose file reference changed), off the main thread; `done` runs on
    /// the main actor once they all have answers (at once when nothing needed checking).
    public func check(_ assets: [MediaAsset], recheck: Bool = false, done: @escaping () -> Void = {}) {
        let stale = assets.filter { asset in
            recheck || known[asset.id]?.reference != Reference(url: asset.url, bookmark: asset.bookmark)
        }.filter { !checking.contains($0.id) }
        guard !stale.isEmpty else {
            if checking.isEmpty { done() } else { waiting.append(done) }
            return
        }
        checking.formUnion(stale.map(\.id))
        waiting.append(done)
        let media = self.media
        Task.detached(priority: .utility) { [weak self] in
            let results = stale.map { asset -> (UUID, Reference, Bool) in
                // A file at its recorded path is online; only a missing one needs its bookmark resolved
                // (which may find it moved). Resolving every bookmark would compete with the decoders.
                let offline = FileManager.default.fileExists(atPath: asset.url.path) ? false
                    : { if case .offline = media.location(of: asset) { true } else { false } }()
                return (asset.id, Reference(url: asset.url, bookmark: asset.bookmark), offline)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (id, reference, offline) in results {
                    self.known[id] = (reference, offline)
                    self.checking.remove(id)
                }
                guard self.checking.isEmpty else { return }
                let callbacks = self.waiting
                self.waiting = []
                callbacks.forEach { $0() }
            }
        }
    }

    /// Checks `assets` now and waits for the answer (tests, the project panel's relink).
    public func checkNow(_ assets: [MediaAsset], recheck: Bool = true) async -> Set<UUID> {
        await withCheckedContinuation { continuation in check(assets, recheck: recheck) { continuation.resume() } }
        return offline(among: assets)
    }
}
