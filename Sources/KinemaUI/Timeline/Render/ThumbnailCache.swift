// OWNER: Timeline workstream. Filmstrip thumbnails in one texture atlas of fixed cells with a byte budget.
// Each frame the scene asks for the cells it wants (visible clips only, left to right); missing ones load
// lazily through `MediaLibrary.thumbnail` at utility QoS (efficiency cores), a few at a time, and loads
// for cells that scrolled away are cancelled. Least-recently-drawn cells are reused first.
import AppKit
import KinemaCore
import KinemaMedia
import Metal

@MainActor
final class ThumbnailCache {
    struct Key: Hashable, Sendable {
        var assetID: UUID
        /// The source frame (asset frame index) the cell shows.
        var frame: Int
    }

    struct Request {
        var key: Key
        var asset: MediaAsset
        var time: MediaTime
    }

    static let cellWidth = Theme.Timeline.thumbnailCell.width
    static let cellHeight = Theme.Timeline.thumbnailCell.height
    /// At most this many loads run at once.
    /// Two at a time: media reads may block a cooperative thread, and playback must always find one free.
    static let maxInFlight = 2

    private let device: any MTLDevice
    private(set) var texture: (any MTLTexture)?
    let columns: Int
    let rows: Int
    /// The atlas's size in bytes: the cache's whole budget (a quarter of a percent of physical memory,
    /// between 8 and 32 MB).
    let budgetBytes: Int

    private var slotOf: [Key: Int] = [:]
    private var keyIn: [Key?]
    private var lastUsed: [UInt64]
    private var frameStamp: UInt64 = 0
    private var inFlight: [Key: Task<Void, Never>] = [:]
    private var wanted: [Request] = []
    private var wantedKeys: Set<Key> = []
    /// Keys that failed (no picture): not asked for again.
    private var failed: Set<Key> = []

    var media: MediaLibrary?
    /// Called when a cell finished loading (draw again).
    var onLoad: (() -> Void)?

    private(set) var loadsStarted = 0
    private(set) var loadsCancelled = 0
    var inFlightCount: Int { inFlight.count }
    var cachedCount: Int { slotOf.count }

    init(device: any MTLDevice, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        self.device = device
        let budget = min(max(Int(physicalMemory / 400), 8 << 20), 32 << 20)
        let width = 2048
        columns = width / Self.cellWidth
        rows = max(budget / (width * 4) / Self.cellHeight, 1)
        budgetBytes = width * rows * Self.cellHeight * 4
        keyIn = Array(repeating: nil, count: columns * rows)
        lastUsed = Array(repeating: 0, count: columns * rows)
    }

    private func ensureTexture() -> (any MTLTexture)? {
        if let texture { return texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: columns * Self.cellWidth,
                                                                  height: rows * Self.cellHeight, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        texture = device.makeTexture(descriptor: descriptor)
        return texture
    }

    /// Starts a frame: requests from the previous frame are forgotten.
    func beginFrame() {
        frameStamp += 1
        wanted.removeAll(keepingCapacity: true)
        wantedKeys.removeAll(keepingCapacity: true)
    }

    /// The cell's texture coordinates if it is loaded (marking it used this frame); otherwise records the
    /// request and returns nil.
    func uv(for request: Request) -> SIMD4<Float>? {
        if let slot = slotOf[request.key] {
            lastUsed[slot] = frameStamp
            return uv(slot)
        }
        if !failed.contains(request.key), wantedKeys.insert(request.key).inserted { wanted.append(request) }
        return nil
    }

    private func uv(_ slot: Int) -> SIMD4<Float> {
        let x = slot % columns
        let y = slot / columns
        let w = Float(columns * Self.cellWidth)
        let h = Float(rows * Self.cellHeight)
        // Half a texel in, so linear filtering never reads the neighbouring cell.
        return SIMD4((Float(x * Self.cellWidth) + 0.5) / w, (Float(y * Self.cellHeight) + 0.5) / h,
                     (Float((x + 1) * Self.cellWidth) - 0.5) / w, (Float((y + 1) * Self.cellHeight) - 0.5) / h)
    }

    /// Ends a frame: cancels loads nobody wants any more and starts the wanted ones, in order.
    func endFrame() {
        for (key, task) in inFlight where !wantedKeys.contains(key) {
            task.cancel()
            inFlight[key] = nil
            loadsCancelled += 1
        }
        guard let media else { return }
        for request in wanted where inFlight.count < Self.maxInFlight && inFlight[request.key] == nil {
            start(request, media: media)
        }
    }

    private func start(_ request: Request, media: MediaLibrary) {
        let key = request.key
        let asset = request.asset
        let time = request.time
        loadsStarted += 1
        let width = Self.cellWidth
        let height = Self.cellHeight
        inFlight[key] = Task.detached(priority: .utility) { [weak self] in
            let image = await media.thumbnail(for: asset, at: time, maxPixelHeight: height)
            guard !Task.isCancelled else { return }
            let pixels = image.flatMap { Self.cellPixels($0, width: width, height: height) }
            await MainActor.run { [weak self] in self?.finish(key, pixels: pixels) }
        }
    }

    private func finish(_ key: Key, pixels: [UInt8]?) {
        guard inFlight.removeValue(forKey: key) != nil else { return }
        guard let pixels else { failed.insert(key); return }
        guard let texture = ensureTexture() else { return }
        // A free cell, else the least recently drawn one not used this frame.
        var slot = keyIn.firstIndex { $0 == nil }
        if slot == nil {
            var oldest = UInt64.max
            for index in lastUsed.indices where lastUsed[index] < oldest && lastUsed[index] != frameStamp {
                oldest = lastUsed[index]
                slot = index
            }
        }
        guard let slot else { return }
        if let previous = keyIn[slot] { slotOf[previous] = nil }
        keyIn[slot] = key
        slotOf[key] = slot
        lastUsed[slot] = 0
        let x = (slot % columns) * Self.cellWidth
        let y = (slot / columns) * Self.cellHeight
        pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(x, y, Self.cellWidth, Self.cellHeight), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: Self.cellWidth * 4)
        }
        onLoad?()
    }

    /// The image scaled to fill a cell (centre crop), as premultiplied BGRA bytes. Any thread.
    nonisolated static func cellPixels(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            let scale = max(CGFloat(width) / CGFloat(max(image.width, 1)), CGFloat(height) / CGFloat(max(image.height, 1)))
            let drawn = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: (CGFloat(width) - drawn.width) / 2, y: (CGFloat(height) - drawn.height) / 2,
                                           width: drawn.width, height: drawn.height))
            return true
        }
        return ok ? bytes : nil
    }

    /// Drops every cell and the atlas itself (memory pressure). Loads in flight are cancelled.
    func purge() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        slotOf.removeAll()
        keyIn = Array(repeating: nil, count: columns * rows)
        lastUsed = Array(repeating: 0, count: columns * rows)
        texture = nil
    }

    /// Bytes held right now (the atlas, once a thumbnail has loaded).
    var residentBytes: Int { texture == nil ? 0 : budgetBytes }
}
