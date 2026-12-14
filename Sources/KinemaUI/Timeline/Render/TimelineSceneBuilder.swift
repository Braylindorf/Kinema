// OWNER: Timeline workstream. Builds one clip-area frame from the layout and the timeline: only what is
// visible (binary search per track), in device pixels, into arrays reused between frames.
import AppKit
import KinemaCore
import simd

/// What the input layer is showing on top of the clips while a gesture runs.
struct TimelineOverlay: Equatable {
    var snapTime: MediaTime?
    /// The razor preview line and the rows it would cut.
    var razor: (time: MediaTime, addresses: [TrackAddress])?
    var marquee: CGRect?
    /// Where dropped or pasted clips would land.
    var dropPreview: [(address: TrackAddress, range: TimeRange)] = []
    /// An insert drop: everything from here moves later.
    var insertTime: MediaTime?
    /// A clip an effect would be dropped on.
    var highlightClip: UUID?
    /// A cut a transition would be dropped on, or the edit a trim tool is about to grab.
    var highlightCut: TimelineEditPoint?
    /// The readout near the pointer while moving, trimming, slipping or sliding.
    var hud: TimelineHUD.Shown?

    static func == (a: Self, b: Self) -> Bool {
        a.snapTime == b.snapTime && a.razor?.time == b.razor?.time && a.razor?.addresses == b.razor?.addresses
            && a.marquee == b.marquee && a.insertTime == b.insertTime && a.highlightClip == b.highlightClip
            && a.highlightCut == b.highlightCut && a.hud == b.hud && a.dropPreview.count == b.dropPreview.count
            && zip(a.dropPreview, b.dropPreview).allSatisfy { $0.address == $1.address && $0.range == $1.range }
    }
}

struct SceneInput {
    var layout: TimelineLayout
    var timeline: Timeline
    var assets: [UUID: MediaAsset]
    var offlineAssets: Set<UUID>
    var selectedClips: Set<UUID>
    var selectedTransition: UUID?
    var palette: TimelinePalette
    var scale: CGFloat
    var overlay: TimelineOverlay
    var showsVideoRubberBands: Bool
    /// Edit points picked for a multi-edit trim.
    var selectedEdits: Set<EditPoint> = []
}

@MainActor
struct TimelineSceneBuilder {
    let renderer: TimelineRenderer

    func build(_ input: SceneInput, into scene: inout TimelineScene) {
        let palette = input.palette
        let layout = input.layout
        let s = Float(input.scale)
        let timeline = input.timeline
        scene.reset(background: palette.background)
        renderer.thumbnails.beginFrame()
        renderer.waveforms.beginFrame()
        renderer.waveforms.sampleRate = timeline.settings.audioSampleRate
        defer {
            renderer.thumbnails.endFrame()
            renderer.waveforms.endFrame()
        }

        let width = Float(layout.size.width) * s
        let height = Float(layout.size.height) * s
        let videoClip = Self.device(layout.videoRegion, s)
        let audioClip = Self.device(layout.audioRegion, s)
        let visible = layout.visibleRange
        let rate = timeline.frameRate

        // Lanes, then the divider.
        for address in timeline.trackAddresses {
            let region = address.kind == .video ? videoClip : audioClip
            let row = Self.device(layout.rowRect(for: address), s)
            guard row.w > region.y, row.y < region.w else { continue }
            let lane = address.kind == .video ? palette.laneVideo : palette.laneAudio
            scene.under.append(Self.rect(SIMD4(0, row.y, width, row.w - s), fill: lane, clip: region))
            scene.under.append(Self.rect(SIMD4(0, row.w - s, width, row.w), fill: palette.line, clip: region))
        }
        let divider = Self.device(layout.dividerRect, s)
        scene.under.append(Self.rect(divider, fill: palette.line.mixed(palette.background, 0.3), clip: SIMD4(0, 0, width, height)))
        scene.under.append(Self.rect(SIMD4(0, divider.y, width, divider.y + s), fill: palette.lineStrong, clip: SIMD4(0, 0, width, height)))
        scene.under.append(Self.rect(SIMD4(0, divider.w - s, width, divider.w), fill: palette.lineStrong, clip: SIMD4(0, 0, width, height)))

        // In–Out shading and marker lines sit on the lanes, under the clips.
        if let inPoint = timeline.inPoint ?? (timeline.outPoint != nil ? .zero : nil) {
            let outPoint = timeline.outPoint ?? timeline.duration
            let x0 = max(Float(layout.x(for: inPoint)) * s, -2)
            let x1 = min(Float(layout.x(for: outPoint)) * s, width + 2)
            if x1 > x0 {
                for region in [videoClip, audioClip] {
                    scene.under.append(Self.rect(SIMD4(x0, region.y, x1, region.w), fill: palette.inOut.premultiplied(0.07), clip: region))
                }
            }
        }
        for marker in timeline.markers where marker.time >= visible.start && marker.time <= visible.end {
            let x = Float(layout.x(for: marker.time)) * s
            let color = palette.labels[LabelColor.allCases.firstIndex(of: marker.color) ?? 0]
            scene.under.append(Self.rect(SIMD4(x, 0, x + s, height), fill: color.premultiplied(0.45), clip: SIMD4(0, 0, width, height)))
        }

        // Clips, track by track.
        let extended = TimeRange(start: visible.start - layout.duration(ofWidth: 8), end: visible.end + layout.duration(ofWidth: 8))
        for address in timeline.trackAddresses {
            guard let track = timeline[address] else { continue }
            let region = address.kind == .video ? videoClip : audioClip
            let row = layout.rowRect(for: address)
            let deviceRow = Self.device(row, s)
            guard deviceRow.w > region.y, deviceRow.y < region.w else { continue }
            var sliverEnd: Float = -.infinity
            for index in TimelineLayout.visibleClipIndices(track, in: extended) {
                let clip = track.clips[index]
                drawClip(clip, track: track, address: address, row: row, region: region, input: input,
                         sliverEnd: &sliverEnd, scene: &scene)
            }
            for transition in track.transitions where transition.range.end >= visible.start && transition.range.start <= visible.end {
                drawTransition(transition, row: row, region: region, input: input, scene: &scene)
            }
            if track.isLocked {
                // Locked tracks read as recessed: a veil over the whole row.
                scene.over.append(Self.rect(SIMD4(0, deviceRow.y, width, deviceRow.w - s),
                                            fill: palette.background.premultiplied(0.45), clip: region))
            }
        }

        drawOverlay(input, width: width, height: height, videoClip: videoClip, audioClip: audioClip, rate: rate, scene: &scene)
    }

    // MARK: Clips

    private func drawClip(_ clip: Clip, track: Track, address: TrackAddress, row: CGRect, region: SIMD4<Float>, input: SceneInput,
                          sliverEnd: inout Float, scene: inout TimelineScene) {
        let layout = input.layout
        let palette = input.palette
        let s = Float(input.scale)
        let widthPoints = layout.size.width
        let x0 = layout.x(for: clip.start)
        let x1 = layout.x(for: clip.end)
        let top = Float(row.minY + 1) * s
        let bottom = Float(row.maxY - 2) * s
        let deviceX0 = Float(x0) * s
        let deviceX1 = Float(x1) * s
        let isSelected = input.selectedClips.contains(clip.id)
        let assetID = clip.assetID
        let isOffline = assetID.map { input.assets[$0] == nil || input.offlineAssets.contains($0) } ?? false
        var color = isOffline ? palette.offline : palette.label(clip.label, kind: address.kind)
        if !clip.isEnabled { color = color.mixed(palette.background, 0.6) }

        // Narrower than a pixel and a half: merge runs of slivers into one bar.
        if deviceX1 - deviceX0 < 1.5 {
            if deviceX0 <= sliverEnd + 0.5, let last = scene.under.indices.last, scene.under[last].kind == 0, scene.under[last].radius == 0,
               scene.under[last].rect.y == top {
                scene.under[last].rect.z = max(scene.under[last].rect.z, deviceX0 + 1)
            } else {
                scene.under.append(Self.rect(SIMD4(deviceX0, top, deviceX0 + 1, bottom), fill: isSelected ? palette.selected : color, clip: region))
            }
            sliverEnd = max(sliverEnd, deviceX0 + 1)
            return
        }

        // Keep the geometry near the screen so float precision holds at extreme zoom.
        let pad = Float(8) * s
        let bodyX0 = max(deviceX0, -pad)
        let bodyX1 = min(deviceX1, Float(widthPoints) * s + pad)
        let radius = min(Float(Theme.Timeline.clipRadius) * s, (deviceX1 - deviceX0) / 3)
        let body = SIMD4(bodyX0, top, bodyX1, bottom)
        scene.under.append(ShapeInstance(rect: body, fill: color.premultiplied(), stroke: .zero, clip: region, radius: radius))

        let rowHeight = CGFloat(bottom - top) / input.scale
        let nameHeight = Float(Theme.Timeline.clipNameHeight) * s
        let hasContentArea = rowHeight >= Theme.Timeline.clipNameHeight + 12
        let contentTop = hasContentArea ? top + nameHeight : bottom
        let contentClip = Self.intersect(SIMD4(bodyX0 + s, contentTop, bodyX1 - s, bottom - s), region)
        if hasContentArea {
            // The picture / sound area: a darker step of the label color.
            let shade = color.mixed(SIMD4(0, 0, 0, 1), palette.isDark ? 0.45 : 0.3)
            scene.under.append(ShapeInstance(rect: SIMD4(bodyX0 + s, contentTop, bodyX1 - s, bottom - s), fill: shade.premultiplied(),
                                             stroke: .zero, clip: region, radius: max(radius - s, 0)))
            if address.kind == .video {
                drawThumbnails(clip, x0: x0, x1: x1, contentTop: contentTop, bottom: bottom - s, clip: contentClip, input: input,
                               dim: !clip.isEnabled, scene: &scene)
            } else if let assetID, let asset = input.assets[assetID] {
                drawWaveform(clip, asset: asset, x0: x0, x1: x1, top: contentTop, bottom: bottom - s, clip: contentClip,
                             color: color, input: input, scene: &scene)
            }
        }

        if address.kind == .audio, hasContentArea { drawFades(clip, x0: deviceX0, x1: deviceX1, top: contentTop, bottom: bottom - s, clip: contentClip, input: input, scene: &scene) }
        if hasContentArea, let band = RubberBand(clip: clip, kind: address.kind, rect: CGRect(x: x0, y: row.minY + 1, width: x1 - x0, height: row.height - 2), layout: layout),
           address.kind == .audio || input.showsVideoRubberBands || band.value.isAnimated {
            drawRubberBand(band, clip: contentClip, input: input, scene: &scene)
        }

        if isSelected {
            scene.over.append(ShapeInstance(rect: body, fill: .zero, stroke: palette.selected.premultiplied(), clip: region,
                                            radius: radius, strokeWidth: 1.5 * s))
        } else {
            // A hairline edge separates adjacent clips of the same color.
            scene.over.append(ShapeInstance(rect: body, fill: .zero, stroke: SIMD4(0, 0, 0, palette.isDark ? 0.55 : 0.25), clip: region,
                                            radius: radius, strokeWidth: s))
        }

        drawName(clip, address: address, x0: x0, x1: x1, top: top, region: region, isOffline: isOffline, input: input, scene: &scene)
    }

    private func drawName(_ clip: Clip, address: TrackAddress, x0: CGFloat, x1: CGFloat, top: Float, region: SIMD4<Float>,
                          isOffline: Bool, input: SceneInput, scene: inout TimelineScene) {
        let s = Float(input.scale)
        let visibleX0 = max(x0, 0)
        let visibleX1 = min(x1, input.layout.size.width)
        guard visibleX1 - visibleX0 >= 22 else { return }
        let atlas = renderer.labels
        let palette = input.palette
        let text = clip.isEnabled ? palette.clipText : palette.clipText.mixed(palette.background, 0.5)
        let nameHeight = Float(Theme.Timeline.clipNameHeight) * s
        let stripClip = Self.intersect(SIMD4(Float(x0) * s + 3 * s, top, Float(x1) * s - 3 * s, top + nameHeight), region)
        var cursor = Float(visibleX0 + 5) * s
        let limit = Float(visibleX1 - 4) * s

        func place(_ entry: LabelAtlas.Entry, color: SIMD4<Float>) {
            let y = top + (nameHeight - entry.height) / 2
            scene.labels.append(SpriteInstance(rect: SIMD4(cursor, y, cursor + entry.width, y + entry.height), uv: entry.uv,
                                               color: color.premultiplied(), clip: stripClip))
            cursor += entry.width + 3 * s
        }

        var symbols: [String] = []
        if isOffline { symbols.append("exclamationmark.triangle.fill") }
        switch clip.content {
        case .nested: symbols.append("square.stack.3d.up.fill")
        case .title: symbols.append("textformat")
        case .solid: symbols.append("square.fill")
        case .adjustment: symbols.append("slider.horizontal.3")
        case .media: break
        }
        for name in symbols { if let entry = atlas.entry(name, style: .symbol, scale: input.scale) { place(entry, color: text) } }

        // Right-aligned badges: frame hold or speed, effects, out of sync.
        var badges: [(String, SIMD4<Float>)] = []
        if clip.frameHold != nil {
            badges.append(("held", text))
        } else if clip.speed != 1 || clip.isReversed {
            let percent = Int((clip.speed * 100).rounded())
            badges.append(((clip.isReversed ? "−" : "") + "\(percent)%", text))
        }
        if !clip.effects.isEmpty { badges.append(("fx", text)) }
        if let offset = syncOffset(clip, in: input.timeline), offset != 0 {
            badges.append(((offset > 0 ? "+" : "−") + "\(abs(offset))", palette.danger.mixed(SIMD4(1, 1, 1, 1), palette.isDark ? 0.2 : 0)))
        }
        var right = limit
        var badgeEntries: [(LabelAtlas.Entry, SIMD4<Float>)] = []
        for (textValue, color) in badges {
            guard let entry = atlas.entry(textValue, style: .badge, scale: input.scale), right - entry.width > cursor + 30 * s else { continue }
            right -= entry.width
            badgeEntries.append((entry, color))
            right -= 4 * s
        }
        var badgeX = right + 4 * s
        for (entry, color) in badgeEntries.reversed() {
            let y = top + (nameHeight - entry.height) / 2
            let backdrop = SIMD4(badgeX - 2 * s, y, badgeX + entry.width + 2 * s, y + entry.height)
            scene.over.append(ShapeInstance(rect: backdrop, fill: SIMD4(0, 0, 0, 0.28), stroke: .zero, clip: stripClip, radius: 3 * s))
            scene.labels.append(SpriteInstance(rect: SIMD4(badgeX, y, badgeX + entry.width, y + entry.height), uv: entry.uv,
                                               color: color.premultiplied(), clip: stripClip))
            badgeX += entry.width + 4 * s
        }

        guard let entry = atlas.entry(clip.name.isEmpty ? " " : clip.name, style: .name, scale: input.scale) else { return }
        var nameClip = stripClip
        nameClip.z = min(nameClip.z, right)
        let y = top + (nameHeight - entry.height) / 2
        scene.labels.append(SpriteInstance(rect: SIMD4(cursor, y, cursor + entry.width, y + entry.height), uv: entry.uv,
                                           color: text.premultiplied(), clip: nameClip))
    }

    /// Frames a linked partner is out of sync by (how much later its source runs against this clip's).
    private func syncOffset(_ clip: Clip, in timeline: Timeline) -> Int? {
        guard clip.linkID != nil, clip.assetID != nil else { return nil }
        // Linked clips are few per clip; scan only the other kind's tracks at this time.
        for track in timeline.videoTracks + timeline.audioTracks {
            for index in TimelineLayout.visibleClipIndices(track, in: TimeRange(start: clip.start - MediaTime(seconds: 60), end: clip.end + MediaTime(seconds: 60)))
            where track.clips[index].linkID == clip.linkID && track.clips[index].id != clip.id {
                let partner = track.clips[index]
                guard partner.speed == clip.speed, partner.isReversed == clip.isReversed, !clip.isReversed else { return nil }
                let diff = (partner.start - partner.sourceStart) - (clip.start - clip.sourceStart)
                let frames = timeline.frameRate.frameIndex(at: MediaTime(ticks: abs(diff.ticks)))
                return diff.ticks < 0 ? -frames : frames
            }
        }
        return nil
    }

    private func drawThumbnails(_ clip: Clip, x0: CGFloat, x1: CGFloat, contentTop: Float, bottom: Float, clip region: SIMD4<Float>,
                                input: SceneInput, dim: Bool, scene: inout TimelineScene) {
        guard let assetID = clip.assetID, let asset = input.assets[assetID], let video = asset.info.video else { return }
        let s = Float(input.scale)
        let tileHeight = CGFloat(bottom - contentTop) / input.scale
        guard tileHeight >= 12 else { return }
        let aspect = CGFloat(Theme.Timeline.thumbnailCell.width) / CGFloat(Theme.Timeline.thumbnailCell.height)
        let tileWidth = tileHeight * aspect
        let layout = input.layout
        let visibleX0 = max(x0, 0)
        let visibleX1 = min(x1, layout.size.width)
        guard visibleX1 > visibleX0 else { return }
        let rate = video.frameRate
        let tileDuration = layout.duration(ofWidth: tileWidth)
        // Frames per tile in source terms, rounded up to a power of two so nearby zooms share thumbnails.
        let sourceFrames = max(Double(rate.frameIndex(at: tileDuration.scaled(by: clip.speed))), 1)
        let grid = asset.kind == .image ? 1 : Int(pow(2, ceil(log2(sourceFrames))))
        let firstTile = max(Int(floor((visibleX0 - x0) / tileWidth)), 0)
        let lastTile = Int(floor((visibleX1 - x0) / tileWidth))
        let tint = dim ? SIMD4<Float>(1, 1, 1, 0.4) : SIMD4<Float>(1, 1, 1, 1)
        for tile in firstTile...max(firstTile, lastTile) {
            let tileX = x0 + CGFloat(tile) * tileWidth
            let frame: Int
            if asset.kind == .image {
                frame = 0
            } else {
                let timelineTime = clip.start + layout.duration(ofWidth: CGFloat(tile) * tileWidth)
                let source = clip.sourceTime(at: timelineTime)
                frame = (max(rate.frameIndex(at: source), 0) / grid) * grid
            }
            let request = ThumbnailCache.Request(key: .init(assetID: assetID, frame: frame), asset: asset, time: rate.time(ofFrame: frame))
            guard let uv = renderer.thumbnails.uv(for: request) else { continue }
            let rect = SIMD4(Float(tileX) * s, contentTop, Float(tileX + tileWidth) * s, bottom)
            scene.thumbnails.append(SpriteInstance(rect: rect, uv: uv, color: tint, clip: region))
        }
    }

    private func drawWaveform(_ clip: Clip, asset: MediaAsset, x0: CGFloat, x1: CGFloat, top: Float, bottom: Float, clip region: SIMD4<Float>,
                              color: SIMD4<Float>, input: SceneInput, scene: inout TimelineScene) {
        guard asset.hasAudio, bottom - top >= 4 else { return }
        let layout = input.layout
        let s = Float(input.scale)
        let visibleX0 = max(x0, 0)
        let visibleX1 = min(x1, layout.size.width)
        guard visibleX1 > visibleX0 else { return }
        let pixelsPerSecond = layout.pointsPerSecond * Double(input.scale) / max(clip.speed, 0.0001)
        let level = WaveformCache.level(forPixelsPerSecond: pixelsPerSecond)
        let perSecond = WaveformCache.columnsPerSecond(level: level)
        let sourceA = clip.sourceTime(at: layout.time(atX: visibleX0)).seconds
        let sourceB = clip.sourceTime(at: layout.time(atX: visibleX1)).seconds
        let first = Int(floor(min(sourceA, sourceB) * perSecond))
        let last = Int(ceil(max(sourceA, sourceB) * perSecond))
        let count = min(max(last - first, 1), 16_384)
        let offset = scene.columns.count
        renderer.waveforms.append(asset, level: level, first: first, count: count, into: &scene.columns)
        let columnTime = MediaTime(seconds: Double(first) / perSecond)
        let anchorX = Float(layout.x(for: clip.timelineTime(ofSourceTime: columnTime))) * s
        let columnWidth = Float(pixelsPerSecond / perSecond) * (clip.isReversed ? -1 : 1)
        let gain = Float(min(Decibels.toLinear(clip.volume.base.number ?? 0), 2))
        let wave = color.mixed(input.palette.isDark ? SIMD4(1, 1, 1, 1) : SIMD4(0, 0, 0, 1), input.palette.isDark ? 0.62 : 0.55)
        let height = bottom - top
        scene.waves.append(WaveInstance(rect: SIMD4(Float(visibleX0) * s, top, Float(visibleX1) * s, bottom), clip: region,
                                        color: wave.premultiplied(clip.isEnabled ? 0.95 : 0.4), x0: anchorX, columnWidth: columnWidth,
                                        offset: Int32(offset), count: Int32(count), midY: top + height / 2,
                                        halfHeight: height / 2 * 0.92 * gain))
    }

    private func drawFades(_ clip: Clip, x0: Float, x1: Float, top: Float, bottom: Float, clip region: SIMD4<Float>,
                           input: SceneInput, scene: inout TimelineScene) {
        let s = Float(input.scale)
        let layout = input.layout
        let palette = input.palette
        let shade = SIMD4<Float>(0, 0, 0, palette.isDark ? 0.45 : 0.25)
        let lineColor = palette.fg.premultiplied(0.75)
        let fadeIn = Float(layout.width(of: clip.fadeIn)) * s
        let fadeOut = Float(layout.width(of: clip.fadeOut)) * s
        if fadeIn > 0.5 {
            let a = SIMD2(max(x0, -8 * s), bottom)
            let b = SIMD2(x0 + fadeIn, top)
            scene.over.append(ShapeInstance(rect: SIMD4(a.x, top, b.x, bottom), fill: shade, stroke: .zero, clip: region,
                                            line: SIMD4(a.x, a.y, b.x, b.y), kind: 2))
            scene.over.append(ShapeInstance(rect: SIMD4(min(a.x, b.x), top, max(a.x, b.x), bottom), fill: lineColor, stroke: .zero, clip: region,
                                            line: SIMD4(x0, bottom, b.x, b.y), kind: 1, halfWidth: 0.6 * s))
        }
        if fadeOut > 0.5 {
            let a = SIMD2(x1 - fadeOut, top)
            let b = SIMD2(x1, bottom)
            scene.over.append(ShapeInstance(rect: SIMD4(a.x, top, b.x, bottom), fill: shade, stroke: .zero, clip: region,
                                            line: SIMD4(a.x, a.y, b.x, b.y), kind: 2))
            scene.over.append(ShapeInstance(rect: SIMD4(a.x, top, b.x, bottom), fill: lineColor, stroke: .zero, clip: region,
                                            line: SIMD4(a.x, a.y, b.x, b.y), kind: 1, halfWidth: 0.6 * s))
        }
        // Handles at the top corners (or at the fade's end), once the clip is wide enough to grab them.
        guard x1 - x0 >= Float(Theme.Timeline.handleSize * 4) * s else { return }
        let size = Float(Theme.Timeline.handleSize) * s
        let handleTop = top - Float(Theme.Timeline.clipNameHeight) * s + 1 * s
        for x in [x0 + fadeIn, x1 - fadeOut] {
            let cx = min(max(x, x0 + size / 2 + s), x1 - size / 2 - s)
            scene.over.append(ShapeInstance(rect: SIMD4(cx - size / 2, handleTop, cx + size / 2, handleTop + size),
                                            fill: palette.clipText.premultiplied(0.9), stroke: SIMD4(0, 0, 0, 0.5),
                                            clip: Self.intersect(SIMD4(x0, handleTop, x1, bottom), region), radius: 1.5 * s, strokeWidth: s))
        }
    }

    private func drawRubberBand(_ band: RubberBand, clip region: SIMD4<Float>, input: SceneInput, scene: inout TimelineScene) {
        let s = Float(input.scale)
        let color = input.palette.rubberBand.premultiplied(input.showsVideoRubberBands || band.value.isAnimated ? 0.95 : 0.6)
        let layout = input.layout
        let clip = band.clip
        let visibleX0 = max(band.rect.minX, -4)
        let visibleX1 = min(band.rect.maxX, layout.size.width + 4)
        guard visibleX1 > visibleX0 else { return }
        var points: [SIMD2<Float>] = []
        points.append(SIMD2(Float(visibleX0) * s, Float(band.y(at: layout.time(atX: visibleX0))) * s))
        var keyframePoints: [SIMD2<Float>] = []
        for keyframe in band.value.keyframes {
            let p = band.point(for: keyframe)
            guard p.x > visibleX0, p.x < visibleX1 else { continue }
            let device = SIMD2(Float(p.x) * s, Float(p.y) * s)
            points.append(device)
            keyframePoints.append(device)
        }
        points.sort { $0.x < $1.x }
        points.append(SIMD2(Float(visibleX1) * s, Float(band.y(at: layout.time(atX: visibleX1))) * s))
        let half = 0.75 * s
        for index in 0..<(points.count - 1) {
            let a = points[index]
            let b = points[index + 1]
            scene.over.append(ShapeInstance(rect: SIMD4(min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y)), fill: color, stroke: .zero,
                                            clip: region, line: SIMD4(a.x, a.y, b.x, b.y), kind: 1, halfWidth: half))
        }
        let size = 4.5 * s
        for p in keyframePoints {
            scene.over.append(ShapeInstance(rect: SIMD4(p.x - size, p.y - size, p.x + size, p.y + size), fill: color,
                                            stroke: SIMD4(0, 0, 0, 0.6), clip: region, kind: 3))
        }
        _ = clip
    }

    private func drawTransition(_ transition: ClipTransition, row: CGRect, region: SIMD4<Float>, input: SceneInput, scene: inout TimelineScene) {
        let s = Float(input.scale)
        let layout = input.layout
        let palette = input.palette
        let x0 = max(Float(layout.x(for: transition.range.start)) * s, -8 * s)
        let x1 = min(Float(layout.x(for: transition.range.end)) * s, Float(layout.size.width) * s + 8 * s)
        guard x1 - x0 >= 1 else { return }
        let top = Float(row.minY + 1) * s + (row.height >= 40 ? Float(Theme.Timeline.clipNameHeight) * s : 0)
        let bottom = Float(row.maxY - 2) * s
        let rect = SIMD4(x0, top, x1, bottom)
        let selected = input.selectedTransition == transition.id
        scene.over.append(ShapeInstance(rect: rect, fill: palette.transition.premultiplied(0.92),
                                        stroke: selected ? palette.selected.premultiplied() : SIMD4(0, 0, 0, 0.45), clip: region,
                                        radius: 2 * s, strokeWidth: (selected ? 1.5 : 1) * s))
        // The diagonal reads as "one picture into the next".
        scene.over.append(ShapeInstance(rect: rect, fill: SIMD4(0, 0, 0, 0.35), stroke: .zero, clip: Self.intersect(rect, region),
                                        line: SIMD4(x0, bottom, x1, top), kind: 1, halfWidth: 0.6 * s))
        let cut = Float(layout.x(for: transition.cut)) * s
        scene.over.append(Self.rect(SIMD4(cut - 0.5 * s, top, cut + 0.5 * s, bottom), fill: SIMD4(0, 0, 0, 0.35), clip: Self.intersect(rect, region)))
    }

    // MARK: Overlay

    private func drawOverlay(_ input: SceneInput, width: Float, height: Float, videoClip: SIMD4<Float>, audioClip: SIMD4<Float>,
                             rate: FrameRate, scene: inout TimelineScene) {
        let s = Float(input.scale)
        let layout = input.layout
        let palette = input.palette
        let overlay = input.overlay
        let all = SIMD4<Float>(0, 0, width, height)
        func region(_ address: TrackAddress) -> SIMD4<Float> { address.kind == .video ? videoClip : audioClip }

        for item in overlay.dropPreview {
            let rect = Self.device(layout.clipRect(start: item.range.start, end: item.range.end, on: item.address), s)
            scene.top.append(ShapeInstance(rect: rect, fill: palette.accent.premultiplied(0.28), stroke: palette.accent.premultiplied(),
                                           clip: region(item.address), radius: Float(Theme.Timeline.clipRadius) * s, strokeWidth: 1.5 * s))
        }
        if let time = overlay.insertTime {
            let x = Float(layout.x(for: time)) * s
            scene.top.append(Self.rect(SIMD4(x - s, 0, x + s, height), fill: palette.accent.premultiplied(), clip: all))
        }
        if let id = overlay.highlightClip, let found = input.timeline.locate(id), let clip = input.timeline.clip(id) {
            let rect = Self.device(layout.clipRect(start: clip.start, end: clip.end, on: found.address), s)
            scene.top.append(ShapeInstance(rect: rect, fill: palette.accent.premultiplied(0.18), stroke: palette.accent.premultiplied(),
                                           clip: region(found.address), radius: Float(Theme.Timeline.clipRadius) * s, strokeWidth: 2 * s))
        }
        // Edit points picked for a multi-edit trim: a bracket on the side of the cut that will move.
        for point in input.selectedEdits {
            guard let found = input.timeline.locate(point.clipID), let edited = input.timeline.clip(point.clipID) else { continue }
            let row = Self.device(layout.rowRect(for: found.address), s)
            let x = Float(layout.x(for: point.edge == .head ? edited.start : edited.end)) * s
            let arm = Float(6) * s
            let color = palette.accent.premultiplied()
            let clip = region(found.address)
            let inward: Float = point.edge == .head ? 1 : -1
            scene.top.append(Self.rect(SIMD4(min(x, x + inward * 2 * s), row.y + s, max(x, x + inward * 2 * s), row.w - 2 * s), fill: color, clip: clip))
            scene.top.append(Self.rect(SIMD4(min(x, x + inward * arm), row.y + s, max(x, x + inward * arm), row.y + 3 * s), fill: color, clip: clip))
            scene.top.append(Self.rect(SIMD4(min(x, x + inward * arm), row.w - 4 * s, max(x, x + inward * arm), row.w - 2 * s), fill: color, clip: clip))
        }
        if let cut = overlay.highlightCut {
            let row = Self.device(layout.rowRect(for: cut.address), s)
            let x = Float(layout.x(for: cut.time)) * s
            let arm = Float(5) * s
            let color = palette.snap.premultiplied()
            let clip = region(cut.address)
            scene.top.append(Self.rect(SIMD4(x - s, row.y + s, x + s, row.w - 2 * s), fill: color, clip: clip))
            // Brackets open toward the side(s) that will change.
            if cut.outgoing != nil {
                scene.top.append(Self.rect(SIMD4(x - arm, row.y + s, x, row.y + 3 * s), fill: color, clip: clip))
                scene.top.append(Self.rect(SIMD4(x - arm, row.w - 4 * s, x, row.w - 2 * s), fill: color, clip: clip))
            }
            if cut.incoming != nil {
                scene.top.append(Self.rect(SIMD4(x, row.y + s, x + arm, row.y + 3 * s), fill: color, clip: clip))
                scene.top.append(Self.rect(SIMD4(x, row.w - 4 * s, x + arm, row.w - 2 * s), fill: color, clip: clip))
            }
        }
        if let razor = overlay.razor {
            let x = Float(layout.x(for: razor.time)) * s
            for address in razor.addresses {
                let row = Self.device(layout.rowRect(for: address), s)
                scene.top.append(Self.rect(SIMD4(x - 0.5 * s, row.y, x + 0.5 * s, row.w - s), fill: palette.fg.premultiplied(0.9), clip: region(address)))
            }
        }
        if let time = overlay.snapTime {
            let x = Float(layout.x(for: time)) * s
            scene.top.append(Self.rect(SIMD4(x - 0.5 * s, 0, x + 0.5 * s, height), fill: palette.snap.premultiplied(), clip: all))
        }
        if let marquee = overlay.marquee {
            let rect = Self.device(marquee, s)
            scene.top.append(ShapeInstance(rect: rect, fill: palette.marquee.premultiplied(0.12), stroke: palette.marquee.premultiplied(0.9),
                                           clip: all, radius: 0, strokeWidth: s))
        }
        if let hud = overlay.hud { drawHUD(hud, input: input, clip: all, scene: &scene) }
    }

    /// The drag readout: a small box with the change in timecode, its characters from the atlas one by one
    /// (rasterized once each), so a readout that changes on every mouse move lays out and rasterizes nothing.
    private func drawHUD(_ hud: TimelineHUD.Shown, input: SceneInput, clip: SIMD4<Float>, scene: inout TimelineScene) {
        let s = Float(input.scale)
        let palette = input.palette
        let box = Self.device(hud.frame, s)
        scene.hud.append(ShapeInstance(rect: box, fill: palette.surface.premultiplied(0.96), stroke: palette.lineStrong.premultiplied(),
                                       clip: clip, radius: Float(Theme.radiusSmall) * s, strokeWidth: s))
        let atlas = renderer.labels
        // Entries carry a pixel of padding either side: overlap them so the advance is the glyph's own.
        var cursor = box.x + Float(Theme.space2) * s - 1
        for character in hud.text {
            guard let entry = atlas.entry(String(character), style: .readout, scale: input.scale) else { continue }
            let y = ((box.y + box.w - entry.height) / 2).rounded()
            scene.hudLabels.append(SpriteInstance(rect: SIMD4(cursor, y, cursor + entry.width, y + entry.height), uv: entry.uv,
                                                  color: palette.fg.premultiplied(), clip: box))
            cursor += entry.width - 2
        }
    }

    // MARK: Helpers

    static func device(_ rect: CGRect, _ scale: Float) -> SIMD4<Float> {
        SIMD4(Float(rect.minX) * scale, Float(rect.minY) * scale, Float(rect.maxX) * scale, Float(rect.maxY) * scale)
    }

    static func rect(_ rect: SIMD4<Float>, fill: SIMD4<Float>, clip: SIMD4<Float>) -> ShapeInstance {
        ShapeInstance(rect: rect, fill: fill, stroke: .zero, clip: clip)
    }

    static func intersect(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4(max(a.x, b.x), max(a.y, b.y), min(a.z, b.z), min(a.w, b.w))
    }
}
