// OWNER: App workstream (W7). The project panel's commands (bins, renaming, labels, deleting, relinking,
// sequences) and the generated items Kinema makes itself (titles, colour mattes, adjustment layers, bars).
import Foundation
import KinemaCore
import KinemaMedia

extension SessionCommands {
    // MARK: Bins

    /// ⌘/: a new bin inside `parent` (nil = the top level). Returns its id.
    @discardableResult
    public func newBin(named name: String? = nil, in parent: UUID? = nil) -> UUID {
        let siblings = session.project.bins.filter { $0.parentID == parent }.map(\.name)
        var candidate = name ?? "Bin"
        var number = 1
        while name == nil, siblings.contains(candidate) { number += 1; candidate = "Bin \(number)" }
        let bin = Bin(name: candidate, parentID: parent)
        session.edit("New Bin") { $0.bins.append(bin) }
        return bin.id
    }

    public func renameBin(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.edit("Rename Bin") { project in
            guard let index = project.bins.firstIndex(where: { $0.id == id }) else { return }
            project.bins[index].name = trimmed
        }
    }

    public func renameAsset(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.edit("Rename") { project in
            guard let index = project.assets.firstIndex(where: { $0.id == id }) else { return }
            project.assets[index].name = trimmed
        }
    }

    public func renameSequence(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.edit("Rename Sequence") { $0.updateTimeline(id) { $0.name = trimmed } }
    }

    /// True when `bin` is `ancestor` or sits somewhere inside it.
    public func bin(_ bin: UUID?, isInside ancestor: UUID) -> Bool {
        var current = bin
        var guardCount = 0
        while let id = current, guardCount < 10_000 {
            if id == ancestor { return true }
            current = session.project.bins.first { $0.id == id }?.parentID
            guardCount += 1
        }
        return false
    }

    /// Drag into a bin: moves assets and bins (a bin can't move into itself or its own sub-bins).
    public func move(assets: Set<UUID>, bins: Set<UUID>, into target: UUID?) {
        let movableBins = bins.filter { target == nil || !bin(target, isInside: $0) }
        guard !assets.isEmpty || !movableBins.isEmpty else { return }
        session.edit("Move to Bin") { project in
            for index in project.assets.indices where assets.contains(project.assets[index].id) { project.assets[index].binID = target }
            for index in project.bins.indices where movableBins.contains(project.bins[index].id) { project.bins[index].parentID = target }
        }
    }

    // MARK: Labels and duplicates

    public func setAssetLabel(_ label: LabelColor?, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        session.edit("Label") { project in
            for index in project.assets.indices where ids.contains(project.assets[index].id) { project.assets[index].label = label }
        }
    }

    /// Duplicates assets (new ids, the same file) and sequences.
    public func duplicate(assets ids: Set<UUID>, sequences: Set<UUID> = []) {
        let copies = session.project.assets.filter { ids.contains($0.id) }.map { asset -> MediaAsset in
            var copy = asset
            copy.id = UUID()
            copy.name = asset.name + " copy"
            return copy
        }
        let sequenceCopies = session.project.timelines.filter { sequences.contains($0.id) }.map { timeline -> Timeline in
            var copy = timeline
            copy.id = UUID()
            copy.name = timeline.name + " copy"
            return copy
        }
        guard !copies.isEmpty || !sequenceCopies.isEmpty else { return }
        session.edit("Duplicate") { project in
            project.assets += copies
            project.timelines += sequenceCopies
        }
        session.selectedAssetIDs = Set(copies.map(\.id))
    }

    // MARK: Deleting

    /// How many clips on every sequence use these assets (for the "are you sure" question).
    public func clipCount(using assets: Set<UUID>) -> Int {
        session.project.timelines.reduce(0) { total, timeline in
            total + timeline.allClips.filter { $0.assetID.map(assets.contains) ?? false }.count
        }
    }

    /// Every bin inside `ids`, at any depth, and `ids` themselves.
    public func binsWithDescendants(_ ids: Set<UUID>) -> Set<UUID> {
        var result = ids
        var grew = true
        while grew {
            let more = session.project.bins.filter { $0.parentID.map(result.contains) ?? false }.map(\.id)
            grew = !Set(more).isSubset(of: result)
            result.formUnion(more)
        }
        return result
    }

    /// Removes assets (and the clips that use them), sequences, and bins with everything inside them.
    public func deleteItems(assets: Set<UUID>, bins: Set<UUID>, sequences: Set<UUID>) {
        let allBins = binsWithDescendants(bins)
        let doomedAssets = assets.union(session.project.assets.filter { $0.binID.map(allBins.contains) ?? false }.map(\.id))
        guard !doomedAssets.isEmpty || !allBins.isEmpty || !sequences.isEmpty else { return }
        session.edit("Delete") { project in
            project.assets.removeAll { doomedAssets.contains($0.id) }
            project.bins.removeAll { allBins.contains($0.id) }
            project.timelines.removeAll { sequences.contains($0.id) }
            for index in project.timelines.indices {
                let ids = Set(project.timelines[index].allClips.filter { clip in
                    if let asset = clip.assetID { return doomedAssets.contains(asset) }
                    if case .nested(let id) = clip.content { return sequences.contains(id) }
                    return false
                }.map(\.id))
                if !ids.isEmpty { project.timelines[index].remove(ids, ripple: false) }
            }
        }
        for id in doomedAssets { session.services.media.forget(assetID: id) }
        session.selectedAssetIDs.subtract(doomedAssets)
        if let source = session.sourceAssetID, doomedAssets.contains(source) { session.openInSource(nil) }
    }

    // MARK: Offline media

    /// Assets whose file can't be found, through `MediaLibrary.location(of:)` (which follows a moved
    /// file's bookmark, so a file that was only moved isn't offline), checked off the main thread.
    public func offlineAssets() async -> Set<UUID> {
        await OfflineMedia.shared(for: session.services.media).checkNow(session.project.assets)
    }

    /// Core's `Project.offlineClips` with the media library's view of which files exist: a sentence for
    /// the status bar when clips in the project play missing media, or nil.
    public func offlineReport() async -> String? {
        let offline = await offlineAssets()
        guard !offline.isEmpty else { return nil }
        let clips = session.project.offlineClips { !offline.contains($0.id) }
        guard !clips.isEmpty else { return nil }
        return "\(clips.count) \(clips.count == 1 ? "clip plays" : "clips play") missing media. Choose File ▸ Relink Media… to find it."
    }

    // MARK: Proxies

    /// Builds a half-size ProRes Proxy for each movie in `ids` inside the saved project package
    /// (`MediaLibrary.makeProxy`), one after another, committing each as it finishes (playback then reads
    /// the proxy; export always reads the original). Progress shows in the status bar.
    public func makeProxies(_ ids: [UUID]) async {
        guard let projectURL = session.fileURL else {
            session.statusMessage = "Save the project first: proxies are kept inside the project."
            return
        }
        let movies = ids.compactMap { session.project.asset($0) }.filter { $0.kind == .video && $0.proxyURL == nil }
        guard !movies.isEmpty else { session.statusMessage = "The selection has no movies without a proxy."; return }
        var made = 0
        for (index, asset) in movies.enumerated() {
            session.statusMessage = "Proxy \(index + 1) of \(movies.count): \(asset.name)"
            do {
                let proxy = try await session.services.media.makeProxy(for: asset, in: projectURL)
                session.edit("Create Proxy") { project in
                    guard let at = project.assets.firstIndex(where: { $0.id == asset.id }) else { return }
                    project.assets[at].proxyURL = proxy.proxyURL ?? proxy.url
                }
                made += 1
            } catch {
                session.statusMessage = "\(error)"
                return
            }
        }
        session.statusMessage = "Proxy made for \(made) \(made == 1 ? "clip" : "clips")"
    }

    /// Detaches the proxies of `ids` (the files stay in the package until it's cleaned up).
    public func removeProxies(_ ids: Set<UUID>) {
        guard session.project.assets.contains(where: { ids.contains($0.id) && $0.proxyURL != nil }) else { return }
        let media = session.services.media
        session.edit("Remove Proxy") { project in
            for index in project.assets.indices where ids.contains(project.assets[index].id) && project.assets[index].proxyURL != nil {
                // Detaching also lets go of the proxy's decoder; the file stays on disk.
                project.assets[index] = media.detachProxy(from: project.assets[index])
            }
        }
    }

    /// Uses a proxy file someone made elsewhere for a movie (`MediaLibrary.attachProxy` checks it has a
    /// picture and the original's duration). One undo step.
    public func attachProxy(_ url: URL, to id: UUID) async throws {
        guard let asset = session.project.asset(id) else { return }
        let attached = try await session.services.media.attachProxy(at: url, to: asset)
        session.edit("Attach Proxy") { project in
            guard let index = project.assets.firstIndex(where: { $0.id == id }) else { return }
            project.assets[index].proxyURL = attached.proxyURL
        }
        session.statusMessage = "Attached \(url.lastPathComponent) as the proxy for \(asset.name)"
    }

    /// Points an asset at a new file, keeping its id, name, bin, label and marks, so every clip using it
    /// comes back. Throws when the file can't be used.
    public func relink(_ id: UUID, to url: URL) async throws {
        let fresh = try await session.services.media.importAsset(at: url)
        guard let old = session.project.asset(id) else { return }
        if old.hasVideo && !fresh.hasVideo || old.hasAudio && !fresh.hasAudio {
            throw KinemaError("“\(url.lastPathComponent)” doesn't have the picture and sound the original had.")
        }
        session.services.media.forget(assetID: id)
        session.edit("Relink Media") { project in
            guard let index = project.assets.firstIndex(where: { $0.id == id }) else { return }
            project.assets[index].url = fresh.url
            project.assets[index].bookmark = fresh.bookmark
            project.assets[index].info = fresh.info
            project.assets[index].kind = fresh.kind
        }
        session.statusMessage = "Relinked \(old.name)"
    }

    // MARK: Sequences

    /// "New Sequence From Clip": a sequence matching the asset with the asset on it.
    public func newSequence(from assetID: UUID) {
        guard let asset = session.project.asset(assetID) else { return }
        session.addTimeline(Timeline(matching: asset, name: asset.name))
        place(asset, mode: .overwrite, at: .zero)
        session.program.seek(to: .zero)
    }

    public func updateSequenceSettings(_ id: UUID, name: String, settings: TimelineSettings) {
        session.edit("Sequence Settings") { project in
            project.updateTimeline(id) { timeline in
                timeline.name = name
                timeline.settings = settings
            }
        }
    }

    // MARK: Generated items

    /// Puts a generated clip on the first free video track at the playhead (adding a track when every
    /// one is busy), selects it and returns its id.
    @discardableResult
    public func placeGenerated(_ content: ClipContent, name: String, duration: MediaTime = MediaTime(seconds: 5)) -> UUID? {
        if timeline == nil { session.addTimeline(Timeline(name: "Sequence 01")) }
        guard let current = timeline else { return nil }
        let rate = current.frameRate
        let start = rate.floor(playhead)
        let range = TimeRange(start: start, duration: rate.round(duration))
        let clip = Clip(name: name, content: content, start: start, duration: range.duration)
        session.editTimeline("New \(name)") { timeline in
            var index = Self.freeVideoTrack(for: range, in: timeline)
            if index == nil { index = timeline.addTrack(.video).index }
            if let index { timeline.place([PlacedClip(clip, on: .video(index))], mode: .overwrite) }
        }
        session.selectedClipIDs = [clip.id]
        return clip.id
    }

    /// The first video track free over `range` (V2 and up first, then V1), or nil when every track is busy.
    static func freeVideoTrack(for range: TimeRange, in timeline: Timeline) -> Int? {
        let order = Array(timeline.videoTracks.indices.dropFirst()) + [0]
        return order.first { index in
            let track = timeline.videoTracks[index]
            return !track.isLocked && !track.clips.contains { $0.range.overlaps(range) }
        }
    }

    /// ⌘T: a title with one line of text in the middle of the frame.
    @discardableResult
    public func newTitle(text: String = "Title", at position: CurvePoint? = nil, duration: MediaTime = MediaTime(seconds: 5)) -> UUID? {
        var layer = TitleLayer.text(text)
        layer.fontSize = 0.09
        layer.isBold = true
        if let position { layer.position = position }
        return placeGenerated(.title(TitleDocument(layers: [layer])), name: "Title", duration: duration)
    }

    /// Adds a shape to the selected title (or a new title holding it).
    @discardableResult
    public func addShape(_ kind: TitleLayer.Kind) -> UUID? {
        var layer = TitleLayer(kind: kind)
        layer.size = CurvePoint(x: 0.3, y: 0.2)
        layer.fill = RGBAColor(red: 0.18, green: 0.39, blue: 0.78)
        if let clip = selectedClips.first, case .title(var document) = clip.content {
            document.layers.append(layer)
            let updated = document
            session.editTimeline("Add Shape") { $0.updateClip(clip.id) { $0.content = .title(updated) } }
            return clip.id
        }
        return placeGenerated(.title(TitleDocument(layers: [layer])), name: "Graphic")
    }

    @discardableResult
    public func newColorMatte(_ color: RGBAColor, duration: MediaTime = MediaTime(seconds: 5)) -> UUID? {
        placeGenerated(.solid(color), name: "Color Matte", duration: duration)
    }

    @discardableResult
    public func newAdjustmentLayer(duration: MediaTime = MediaTime(seconds: 5)) -> UUID? {
        placeGenerated(.adjustment, name: "Adjustment Layer", duration: duration)
    }

    /// SMPTE colour bars (75%, after SMPTE EG 1-1990's layout: seven bars over the top two thirds, the
    /// reverse-blue row, then the -I / white / +Q / black row with the PLUGE steps).
    @discardableResult
    public func newBars(duration: MediaTime = MediaTime(seconds: 10)) -> UUID? {
        placeGenerated(.title(Self.smpteBars()), name: "Bars", duration: duration)
    }

    public static func smpteBars() -> TitleDocument {
        func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double, _ g: Double, _ b: Double) -> TitleLayer {
            var layer = TitleLayer(kind: .rectangle(cornerRadius: 0))
            layer.position = CurvePoint(x: x + w / 2, y: y + h / 2)
            layer.size = CurvePoint(x: w, y: h)
            layer.fill = RGBAColor(red: r, green: g, blue: b)
            return layer
        }
        let v = 0.75
        let top: [(Double, Double, Double)] = [(v, v, v), (v, v, 0), (0, v, v), (0, v, 0), (v, 0, v), (v, 0, 0), (0, 0, v)]
        let middle: [(Double, Double, Double)] = [(0, 0, v), (0.075, 0.075, 0.075), (v, 0, v), (0.075, 0.075, 0.075), (0, v, v), (0.075, 0.075, 0.075), (v, v, v)]
        let w = 1.0 / 7
        var layers: [TitleLayer] = [rect(0, 0, 1, 1, 0.075, 0.075, 0.075)]
        for (i, c) in top.enumerated() { layers.append(rect(Double(i) * w, 0, w, 0.67, c.0, c.1, c.2)) }
        for (i, c) in middle.enumerated() { layers.append(rect(Double(i) * w, 0.67, w, 0.08, c.0, c.1, c.2)) }
        let bottom: [(Double, Double, (Double, Double, Double))] = [
            (0, 1.25 * w, (0, 0.13, 0.30)), (1.25 * w, 1.25 * w, (1, 1, 1)), (2.5 * w, 1.25 * w, (0.2, 0, 0.42)),
            (5 * w, w / 3, (0.035, 0.035, 0.035)), (5 * w + 2 * w / 3, w / 3, (0.115, 0.115, 0.115)),
        ]
        for (x, width, c) in bottom { layers.append(rect(x, 0.75, width, 0.25, c.0, c.1, c.2)) }
        return TitleDocument(layers: layers)
    }
}
