// OWNER: W1 (Core)
import Foundation

// Final Cut Pro 7 XML ("xmeml", version 5): the interchange format Premiere Pro, DaVinci Resolve, Avid
// and others import. Written from Apple's published "Final Cut Pro XML Interchange Format" reference:
// a <sequence> holds <media><video>/<audio> <track>s of <clipitem>s (start/end on the sequence, in/out in
// the source, both in frames of the item's <rate>) and <transitionitem>s; each <file> is defined once and
// referred to by id after that; <link> elements tie a clip's picture and sound together.
//
// What round-trips: tracks, cuts, gaps, clip names, source in/out, media files, enabled state, links,
// speed and reverse (as the "timeremap" filter), dissolves and fades (cross dissolve / cross fade).
// Titles, solids, adjustment layers and nested sequences are written as named slug generators and read
// back as black solids; effects and keyframes are not carried.

extension Timeline {
    // MARK: Export

    /// This timeline as a Final Cut Pro 7 XML document, with the project's assets as its files.
    public func fcp7XML(project: Project) -> String {
        FCP7XMLWriter(timeline: self, project: project).document()
    }

    // MARK: Import

    /// Reads the first sequence of a Final Cut Pro 7 XML document. Media is matched to `assets` by path,
    /// then by name; the rest come back as offline stand-ins in `newAssets`.
    public static func importFCP7XML(_ data: Data, assets: [MediaAsset] = []) throws -> InterchangeImport {
        var reader = FCP7XMLReader(data: data, assets: assets)
        return try reader.read()
    }
}

// MARK: - Writer

private struct FCP7XMLWriter {
    let timeline: Timeline
    let project: Project
    var rate: FrameRate { timeline.settings.frameRate }

    func rateXML(_ rate: FrameRate) -> String {
        let ntsc = rate.denominator == 1001
        return "<rate><timebase>\(rate.timecodeBase)</timebase><ntsc>\(ntsc ? "TRUE" : "FALSE")</ntsc></rate>"
    }

    func document() -> String {
        // Ids for every clip first, so links can refer forward.
        var itemIDs: [UUID: String] = [:]
        var counter = 0
        for address in timeline.trackAddresses {
            for clip in timeline[address]?.clips ?? [] {
                counter += 1
                itemIDs[clip.id] = "clipitem-\(counter)"
            }
        }
        var linkMembers: [UUID: [(id: String, kind: TrackKind, track: Int, index: Int)]] = [:]
        for address in timeline.trackAddresses {
            for (index, clip) in (timeline[address]?.clips ?? []).enumerated() {
                if let link = clip.linkID { linkMembers[link, default: []].append((itemIDs[clip.id]!, address.kind, address.index + 1, index + 1)) }
            }
        }
        var writtenFiles = Set<UUID>()
        var fileIDs: [UUID: String] = [:]
        for (index, asset) in project.assets.enumerated() { fileIDs[asset.id] = "file-\(index + 1)" }

        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE xmeml>\n<xmeml version=\"5\">\n"
        xml += "<sequence id=\"sequence-1\">\n<uuid>\(timeline.id.uuidString)</uuid>\n<name>\(timeline.name.xmlEscaped)</name>\n"
        xml += "<duration>\(rate.frames(timeline.duration))</duration>\n\(rateXML(rate))\n"
        xml += "<timecode>\(rateXML(rate))<string>\(Timecode.string(forFrame: 0, rate: rate))</string><frame>0</frame>"
        xml += "<displayformat>\(rate.usesDropFrameTimecode ? "DF" : "NDF")</displayformat></timecode>\n"
        if let inPoint = timeline.inPoint { xml += "<in>\(rate.frames(inPoint))</in>\n" }
        if let outPoint = timeline.outPoint { xml += "<out>\(rate.frames(outPoint))</out>\n" }
        xml += "<media>\n<video>\n<format><samplecharacteristics>\(rateXML(rate))<width>\(timeline.settings.size.width)</width>"
        xml += "<height>\(timeline.settings.size.height)</height><pixelaspectratio>square</pixelaspectratio></samplecharacteristics></format>\n"
        for (index, track) in timeline.videoTracks.enumerated() {
            xml += trackXML(track, address: .video(index), itemIDs: itemIDs, linkMembers: linkMembers, fileIDs: fileIDs, written: &writtenFiles)
        }
        xml += "</video>\n<audio>\n<format><samplecharacteristics><depth>16</depth><samplerate>\(Int(timeline.settings.audioSampleRate))</samplerate>"
        xml += "</samplecharacteristics></format>\n"
        for (index, track) in timeline.audioTracks.enumerated() {
            xml += trackXML(track, address: .audio(index), itemIDs: itemIDs, linkMembers: linkMembers, fileIDs: fileIDs, written: &writtenFiles)
        }
        xml += "</audio>\n</media>\n"
        for marker in timeline.markers {
            xml += "<marker><name>\(marker.name.xmlEscaped)</name><comment>\(marker.comment.xmlEscaped)</comment>"
            xml += "<in>\(rate.frames(marker.time))</in><out>\(marker.duration > .zero ? rate.frames(marker.time + marker.duration) : -1)</out></marker>\n"
        }
        xml += "</sequence>\n</xmeml>\n"
        return xml
    }

    private func trackXML(_ track: Track, address: TrackAddress, itemIDs: [UUID: String],
                          linkMembers: [UUID: [(id: String, kind: TrackKind, track: Int, index: Int)]],
                          fileIDs: [UUID: String], written: inout Set<UUID>) -> String {
        var entries: [(MediaTime, Int, String)] = []
        for (order, clip) in track.clips.enumerated() {
            entries.append((clip.start, 1, itemXML(clip, address: address, id: itemIDs[clip.id]!, linkMembers: linkMembers,
                                                     fileIDs: fileIDs, written: &written, order: order)))
        }
        for transition in track.transitions {
            entries.append((transition.range.start, 0, transitionXML(transition, track: track, kind: address.kind)))
        }
        entries.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        var xml = "<track>\n<enabled>\(track.isEnabled ? "TRUE" : "FALSE")</enabled><locked>\(track.isLocked ? "TRUE" : "FALSE")</locked>\n"
        for entry in entries { xml += entry.2 }
        return xml + "</track>\n"
    }

    private func itemXML(_ clip: Clip, address: TrackAddress, id: String,
                         linkMembers: [UUID: [(id: String, kind: TrackKind, track: Int, index: Int)]],
                         fileIDs: [UUID: String], written: inout Set<UUID>, order: Int) -> String {
        let start = rate.frames(clip.start)
        let end = rate.frames(clip.end)
        let range = clip.sourceRange
        let inFrame = rate.frames(range.start)
        let outFrame = max(rate.frames(range.end), inFrame + 1)
        guard let assetID = clip.assetID, let asset = project.asset(assetID) else {
            // Titles, solids, adjustment layers, nests and offline clips: a named slug keeps the timing.
            var xml = "<generatoritem id=\"\(id)\">\n<name>\(clip.name.xmlEscaped)</name><enabled>\(clip.isEnabled ? "TRUE" : "FALSE")</enabled>"
            xml += "<duration>\(end - start)</duration>\(rateXML(rate))<start>\(start)</start><end>\(end)</end><in>0</in><out>\(end - start)</out>\n"
            xml += "<effect><name>Slug</name><effectid>slug</effectid><effectcategory>Matte</effectcategory><effecttype>generator</effecttype>"
            xml += "<mediatype>\(address.kind == .video ? "video" : "audio")</mediatype></effect>\n</generatoritem>\n"
            return xml
        }
        var xml = "<clipitem id=\"\(id)\">\n<masterclipid>masterclip-\(fileIDs[assetID]!)</masterclipid>\n"
        xml += "<name>\(clip.name.xmlEscaped)</name><enabled>\(clip.isEnabled ? "TRUE" : "FALSE")</enabled>"
        xml += "<duration>\(max(rate.frames(asset.info.duration), outFrame))</duration>\(rateXML(rate))\n"
        xml += "<start>\(start)</start><end>\(end)</end><in>\(inFrame)</in><out>\(outFrame)</out>\n"
        xml += fileXML(asset, id: fileIDs[assetID]!, written: &written)
        if address.kind == .audio {
            xml += "<sourcetrack><mediatype>audio</mediatype><trackindex>1</trackindex></sourcetrack>\n"
        }
        if clip.speed != 1 || clip.isReversed {
            xml += "<filter><effect><name>Time Remap</name><effectid>timeremap</effectid><effectcategory>motion</effectcategory>"
            xml += "<effecttype>motion</effecttype><mediatype>video</mediatype>"
            xml += "<parameter><parameterid>speed</parameterid><name>speed</name><value>\(clip.speed * 100)</value></parameter>"
            xml += "<parameter><parameterid>reverse</parameterid><name>reverse</name><value>\(clip.isReversed ? "TRUE" : "FALSE")</value></parameter>"
            xml += "<parameter><parameterid>variablespeed</parameterid><name>variablespeed</name><value>0</value></parameter>"
            xml += "</effect></filter>\n"
        }
        if let link = clip.linkID, let members = linkMembers[link] {
            for member in members {
                xml += "<link><linkclipref>\(member.id)</linkclipref><mediatype>\(member.kind == .video ? "video" : "audio")</mediatype>"
                xml += "<trackindex>\(member.track)</trackindex><clipindex>\(member.index)</clipindex></link>\n"
            }
        }
        return xml + "</clipitem>\n"
    }

    private func fileXML(_ asset: MediaAsset, id: String, written: inout Set<UUID>) -> String {
        guard written.insert(asset.id).inserted else { return "<file id=\"\(id)\"/>\n" }
        let fileRate = asset.info.video?.frameRate ?? rate
        var xml = "<file id=\"\(id)\">\n<name>\(asset.url.lastPathComponent.xmlEscaped)</name>"
        xml += "<pathurl>\(asset.url.absoluteString.xmlEscaped)</pathurl>\(rateXML(fileRate))"
        xml += "<duration>\(fileRate.frames(asset.info.duration))</duration>\n"
        if let start = asset.info.startTimecode {
            xml += "<timecode>\(rateXML(fileRate))<string>\(Timecode.string(for: start, rate: fileRate))</string>"
            xml += "<frame>\(fileRate.frames(start))</frame></timecode>\n"
        }
        xml += "<media>"
        if let video = asset.info.video {
            xml += "<video><samplecharacteristics>\(rateXML(fileRate))<width>\(video.displaySize.width)</width>"
            xml += "<height>\(video.displaySize.height)</height></samplecharacteristics></video>"
        }
        if let audio = asset.info.audio {
            xml += "<audio><samplecharacteristics><depth>16</depth><samplerate>\(Int(audio.sampleRate))</samplerate></samplecharacteristics>"
            xml += "<channelcount>\(audio.channelCount)</channelcount></audio>"
        }
        return xml + "</media>\n</file>\n"
    }

    private func transitionXML(_ transition: ClipTransition, track: Track, kind: TrackKind) -> String {
        let hasOutgoing = track.clipIndex(endingAt: transition.cut) != nil
        let hasIncoming = track.clipIndex(startingAt: transition.cut) != nil
        let alignment: String
        if !hasOutgoing { alignment = "start-black" }
        else if !hasIncoming { alignment = "end-black" }
        else if transition.range.start == transition.cut { alignment = "start" }
        else if transition.range.end == transition.cut { alignment = "end" }
        else { alignment = "center" }
        let isAudio = kind == .audio
        var xml = "<transitionitem>\n\(rateXML(rate))<start>\(rate.frames(transition.range.start))</start>"
        xml += "<end>\(rate.frames(transition.range.end))</end><alignment>\(alignment)</alignment>\n"
        xml += "<cutPointTicks>\(transition.cut.ticks)</cutPointTicks>\n"
        xml += isAudio
            ? "<effect><name>Cross Fade (+3dB)</name><effectid>KGAudioTransCrossFade3dB</effectid><effectcategory>Audio Transitions</effectcategory>"
            : "<effect><name>Cross Dissolve</name><effectid>Cross Dissolve</effectid><effectcategory>Dissolve</effectcategory>"
        xml += "<effecttype>transition</effecttype><mediatype>\(isAudio ? "audio" : "video")</mediatype>"
        xml += "<parameter><parameterid>kinemaType</parameterid><name>kinemaType</name><value>\(transition.typeID.xmlEscaped)</value></parameter>"
        return xml + "</effect>\n</transitionitem>\n"
    }
}

// MARK: - Reader

private struct FCP7XMLReader {
    let data: Data
    var resolver: InterchangeAssetResolver
    var warnings: [String] = []

    init(data: Data, assets: [MediaAsset]) {
        self.data = data
        resolver = InterchangeAssetResolver(assets: assets)
    }

    struct FileInfo {
        var name: String
        var url: URL?
        var rate: FrameRate
        var durationFrames: Int
        var hasVideo: Bool
        var hasAudio: Bool
        var size: PixelSize?
        var startFrame: Int?
    }

    static func rate(of element: XMLElement?, fallback: FrameRate) -> FrameRate {
        guard let rate = element?.child("rate"), let base = rate.int("timebase"), base > 0 else { return fallback }
        let ntsc = rate.text("ntsc")?.uppercased() == "TRUE"
        return ntsc ? FrameRate(base * 1000, 1001) : FrameRate(base)
    }

    mutating func read() throws -> InterchangeImport {
        let document: XMLDocument
        do { document = try XMLDocument(data: data, options: []) }
        catch { throw KinemaError("The file isn't a readable XML document.") }
        guard let root = document.rootElement(), root.name == "xmeml" else {
            throw KinemaError("The file isn't a Final Cut Pro XML document.")
        }
        guard let sequence = root.child("sequence") ?? root.firstDescendant(named: "sequence") else {
            throw KinemaError("The XML document has no sequence.")
        }
        let rate = Self.rate(of: sequence, fallback: .fps30)
        var settings = TimelineSettings(frameRate: rate)
        let media = sequence.child("media")
        if let characteristics = media?.child("video")?.child("format")?.child("samplecharacteristics"),
           let width = characteristics.int("width"), let height = characteristics.int("height"), width > 0, height > 0 {
            settings.size = PixelSize(width: width, height: height)
        }
        if let sampleRate = media?.child("audio")?.child("format")?.child("samplecharacteristics")?.int("samplerate"), sampleRate > 0 {
            settings.audioSampleRate = Double(sampleRate)
        }
        var timeline = Timeline(name: sequence.text("name") ?? "Imported Sequence", settings: settings, videoTrackCount: 0, audioTrackCount: 0)
        if let uuid = sequence.text("uuid").flatMap(UUID.init(uuidString:)) { timeline.id = uuid }

        var files: [String: FileInfo] = [:]
        var itemClipIDs: [String: UUID] = [:]
        var links: [[String]] = []
        for (kind, element) in [(TrackKind.video, media?.child("video")), (.audio, media?.child("audio"))] {
            for trackElement in element?.children(named: "track") ?? [] {
                let address = timeline.addTrack(kind)
                timeline.mutateTrack(address) { track in
                    track.isEnabled = trackElement.text("enabled")?.uppercased() != "FALSE"
                }
                readTrack(trackElement, into: &timeline, address: address, rate: rate, files: &files,
                          itemClipIDs: &itemClipIDs, links: &links)
                if trackElement.text("locked")?.uppercased() == "TRUE" { timeline.mutateTrack(address) { $0.isLocked = true } }
            }
        }
        if timeline.videoTracks.isEmpty { timeline.addTrack(.video) }
        if timeline.audioTracks.isEmpty { timeline.addTrack(.audio) }
        // Links: every clip item that names another in a <link> shares a link id with it.
        for group in links {
            let ids = Set(group.compactMap { itemClipIDs[$0] })
            if ids.count >= 2 { timeline.link(ids) }
        }
        if let inFrame = sequence.int("in"), inFrame >= 0 { timeline.inPoint = rate.time(ofFrame: inFrame) }
        if let outFrame = sequence.int("out"), outFrame >= 0 { timeline.outPoint = rate.time(ofFrame: outFrame) }
        for marker in sequence.children(named: "marker") {
            guard let inFrame = marker.int("in"), inFrame >= 0 else { continue }
            let outFrame = marker.int("out") ?? -1
            timeline.addMarker(Marker(time: rate.time(ofFrame: inFrame),
                                      duration: outFrame > inFrame ? rate.time(ofFrame: outFrame) - rate.time(ofFrame: inFrame) : .zero,
                                      name: marker.text("name") ?? "", comment: marker.text("comment") ?? ""))
        }
        return InterchangeImport(timeline: timeline, newAssets: resolver.created, warnings: warnings)
    }

    private mutating func readTrack(_ element: XMLElement, into timeline: inout Timeline, address: TrackAddress, rate: FrameRate,
                                    files: inout [String: FileInfo], itemClipIDs: inout [String: UUID], links: inout [[String]]) {
        struct PendingTransition { var start: Int; var end: Int; var alignment: String; var cutTicks: Int64?; var typeID: String }
        var transitions: [PendingTransition] = []
        var items: [(element: XMLElement, isGenerator: Bool)] = []
        for child in element.children ?? [] {
            guard let child = child as? XMLElement else { continue }
            switch child.name {
            case "clipitem": items.append((child, false))
            case "generatoritem": items.append((child, true))
            case "transitionitem":
                guard let start = child.int("start"), let end = child.int("end"), end > start else { continue }
                let effect = child.child("effect")
                let explicit = effect?.children(named: "parameter").first { $0.text("parameterid") == "kinemaType" }?.text("value")
                let isAudio = address.kind == .audio
                if explicit == nil, let name = effect?.text("name"), !["Cross Dissolve", "Cross Fade (+3dB)", "Cross Fade (0dB)"].contains(name) {
                    warnings.append("The transition “\(name)” was read as a \(isAudio ? "cross fade" : "cross dissolve").")
                }
                transitions.append(PendingTransition(start: start, end: end, alignment: child.text("alignment") ?? "center",
                                                     cutTicks: child.text("cutPointTicks").flatMap { Int64($0) },
                                                     typeID: explicit ?? (isAudio ? BuiltIn.constantPowerCrossfade : BuiltIn.crossDissolve)))
            default: break
            }
        }
        func cut(of transition: PendingTransition) -> Int {
            switch transition.alignment {
            case "start", "start-black": transition.start
            case "end", "end-black": transition.end
            default: (transition.start + transition.end) / 2
            }
        }
        var placed: [PlacedClip] = []
        for entry in items {
            let item = entry.element
            let itemRate = Self.rate(of: item, fallback: rate)
            var startFrame = item.int("start") ?? -1
            var endFrame = item.int("end") ?? -1
            // -1 = the edge is set by the neighbouring transition's cut.
            if startFrame < 0 { startFrame = transitions.last { endFrame < 0 || $0.start < endFrame }.map { cut(of: $0) } ?? 0 }
            if endFrame < 0 { endFrame = transitions.first { $0.end > startFrame && cut(of: $0) > startFrame }.map { cut(of: $0) } ?? startFrame }
            guard endFrame > startFrame else { continue }
            let start = itemRate.time(ofFrame: startFrame)
            let duration = itemRate.time(ofFrame: endFrame) - start
            let inFrame = max(item.int("in") ?? 0, 0)
            let outFrame = item.int("out") ?? (inFrame + endFrame - startFrame)
            var clip: Clip
            if entry.isGenerator {
                clip = Clip(name: item.text("name") ?? "Slug", content: .solid(.black), start: start, duration: duration)
            } else {
                let info = fileInfo(item.child("file"), files: &files, rate: itemRate)
                let assetInfo = MediaInfo(duration: info.rate.time(ofFrame: info.durationFrames),
                                          video: info.hasVideo ? VideoStreamInfo(encodedSize: info.size ?? timeline.settings.size,
                                                                                 displaySize: info.size ?? timeline.settings.size, frameRate: info.rate) : nil,
                                          audio: info.hasAudio ? AudioStreamInfo(sampleRate: timeline.settings.audioSampleRate, channelCount: 2) : nil,
                                          startTimecode: info.startFrame.map { info.rate.time(ofFrame: $0) })
                let asset = resolver.resolve(name: info.name, url: info.url, kind: info.hasVideo ? .video : .audio, info: assetInfo)
                clip = Clip(asset: asset, start: start)
                clip.name = item.text("name") ?? asset.name
                clip.duration = duration
                var speed = 1.0
                var reversed = false
                for effect in item.children(named: "filter").compactMap({ $0.child("effect") }) where effect.text("effectid") == "timeremap" {
                    for parameter in effect.children(named: "parameter") {
                        switch parameter.text("parameterid") {
                        case "speed": if let value = parameter.text("value").flatMap(Double.init), value != 0 { speed = abs(value) / 100; reversed = reversed || value < 0 }
                        case "reverse": reversed = reversed || parameter.text("value")?.uppercased() == "TRUE"
                        default: break
                        }
                    }
                }
                clip.speed = speed > 0 && speed.isFinite ? speed : 1
                clip.isReversed = reversed
                clip.sourceStart = reversed ? itemRate.time(ofFrame: max(outFrame, inFrame)) : itemRate.time(ofFrame: inFrame)
            }
            clip.isEnabled = item.text("enabled")?.uppercased() != "FALSE"
            if let id = item.attribute(forName: "id")?.stringValue {
                itemClipIDs[id] = clip.id
                let refs = item.children(named: "link").compactMap { $0.text("linkclipref") }
                if refs.count >= 2 { links.append(refs) }
            }
            placed.append(PlacedClip(clip, on: address))
        }
        timeline.place(placed, mode: .overwrite)
        for pending in transitions {
            let start = rate.time(ofFrame: pending.start)
            let end = rate.time(ofFrame: pending.end)
            guard let track = timeline[address] else { continue }
            // The cut: Kinema's own when it wrote the file, else the clip edge inside the transition.
            var cutTime: MediaTime?
            if let ticks = pending.cutTicks { cutTime = MediaTime(ticks: ticks) }
            if cutTime == nil || (track.clipIndex(startingAt: cutTime!) == nil && track.clipIndex(endingAt: cutTime!) == nil) {
                let range = TimeRange(start: start, end: end + MediaTime(ticks: 1))
                let edges = track.clips.flatMap { [$0.start, $0.end] }.filter { range.contains($0) }
                let wanted = rate.time(ofFrame: cut(of: pending))
                cutTime = edges.min { abs(($0 - wanted).ticks) < abs(($1 - wanted).ticks) }
            }
            guard let cutTime else { warnings.append("A transition at frame \(pending.start) has no cut and was left out."); continue }
            timeline.insertTransitionFitting(ClipTransition(typeID: pending.typeID, cut: cutTime,
                                                            range: TimeRange(start: min(start, cutTime), end: max(end, cutTime))), on: address)
        }
    }

    private func fileInfo(_ element: XMLElement?, files: inout [String: FileInfo], rate: FrameRate) -> FileInfo {
        let id = element?.attribute(forName: "id")?.stringValue ?? UUID().uuidString
        if let known = files[id], element?.childCount ?? 0 == 0 { return known }
        guard let element, element.childCount > 0 else {
            return files[id] ?? FileInfo(name: "Offline", url: nil, rate: rate, durationFrames: 0, hasVideo: true, hasAudio: false)
        }
        let fileRate = Self.rate(of: element, fallback: rate)
        let url = element.text("pathurl").flatMap { URL(string: $0) }
        let mediaElement = element.child("media")
        let video = mediaElement?.child("video")
        let audio = mediaElement?.child("audio")
        var size: PixelSize?
        if let c = video?.child("samplecharacteristics"), let w = c.int("width"), let h = c.int("height"), w > 0, h > 0 { size = PixelSize(width: w, height: h) }
        let info = FileInfo(name: element.text("name") ?? url?.lastPathComponent ?? "Offline", url: url, rate: fileRate,
                            durationFrames: element.int("duration") ?? 0,
                            hasVideo: mediaElement == nil ? true : video != nil, hasAudio: audio != nil, size: size,
                            startFrame: element.child("timecode")?.int("frame"))
        files[id] = info
        return info
    }
}

extension XMLElement {
    func child(_ name: String) -> XMLElement? { elements(forName: name).first }
    func children(named name: String) -> [XMLElement] { elements(forName: name) }
    func text(_ name: String) -> String? { child(name)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
    func int(_ name: String) -> Int? { text(name).flatMap { Int($0) ?? Double($0).map { Int($0.rounded()) } } }
    func firstDescendant(named name: String) -> XMLElement? {
        for case let element as XMLElement in children ?? [] {
            if element.name == name { return element }
            if let found = element.firstDescendant(named: name) { return found }
        }
        return nil
    }
}
