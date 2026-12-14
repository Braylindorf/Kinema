// OWNER: W1 (Core)
import Foundation

// CMX 3600 edit decision lists, written from the CMX 3600 format as documented by CMX and in common use
// (Avid, Premiere, Resolve). Each event line reads
//
//     001  REELNAME V     C        01:00:00:00 01:00:04:00 01:00:00:00 01:00:04:00
//
// event number, reel (up to 8 characters), channels (V, A, A2, AA, B = V+A1, AA/V), transition (C cut,
// D dissolve, W### wipe, K key) and its length in frames, then source in/out and record in/out.
// A dissolve is two lines with one event number: a zero-length cut of the outgoing source at the
// dissolve's start, then the D line for the incoming source. The reel "BL" is black, for fades.
// "* FROM CLIP NAME:" / "* TO CLIP NAME:" / "* SOURCE FILE:" comments name the clips and files, and an
// "M2" line gives a speed change in frames per second (negative = reverse).
//
// What round-trips: cuts, gaps, clip names, source in/out (with the file's own timecode), speed and
// reverse, dissolves and fades, V1 and up to four audio channels. A dissolve comes back as "start at cut"
// (the EDL places the edit at the dissolve's start); the picture is the same.

extension Timeline {
    // MARK: Export

    /// A CMX 3600 EDL of one video track and some audio tracks (CMX 3600 has one picture channel and up
    /// to four sound channels: A, A2, A3, A4). Record timecode starts at `recordStart`.
    public func cmx3600EDL(project: Project, videoTrack: Int? = 0, audioTracks: [Int] = [0, 1],
                           recordStart: MediaTime = .zero, title: String? = nil) -> String {
        let rate = settings.frameRate
        let drop = rate.usesDropFrameTimecode
        var lines: [(record: MediaTime, order: Int, text: [String])] = []
        var tracks: [(address: TrackAddress, channel: String)] = []
        if let videoTrack, videoTracks.indices.contains(videoTrack) { tracks.append((.video(videoTrack), "V")) }
        for (index, audio) in audioTracks.prefix(4).enumerated() where self.audioTracks.indices.contains(audio) {
            tracks.append((.audio(audio), index == 0 ? "A" : "A\(index + 1)"))
        }
        func tc(_ time: MediaTime) -> String { Timecode.string(forFrame: rate.frames(time), rate: rate, dropFrame: drop).replacingOccurrences(of: ";", with: ":") }
        func reel(_ clip: Clip) -> String {
            guard let asset = clip.assetID.flatMap({ project.asset($0) }) else { return "AX" }
            let base = (asset.name as NSString).deletingPathExtension.uppercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
            return String((base.isEmpty ? "AX" : base).prefix(8))
        }
        func sourceTC(_ clip: Clip, at time: MediaTime) -> String {
            let start = clip.assetID.flatMap { project.asset($0)?.info.startTimecode } ?? .zero
            return tc(start + max(clip.sourceTime(at: time), .zero))
        }
        func pad(_ text: String, _ width: Int) -> String { text.count >= width ? text : text + String(repeating: " ", count: width - text.count) }
        func eventLine(_ reelName: String, _ channel: String, _ kind: String, _ srcIn: String, _ srcOut: String,
                       _ recIn: MediaTime, _ recOut: MediaTime) -> String {
            "\(pad(reelName, 8)) \(pad(channel, 5)) \(pad(kind, 8)) \(srcIn) \(srcOut) \(tc(recordStart + recIn)) \(tc(recordStart + recOut))"
        }
        func comments(_ clip: Clip, prefix: String = "FROM") -> [String] {
            var result = ["* \(prefix) CLIP NAME: \(clip.name)"]
            if let asset = clip.assetID.flatMap({ project.asset($0) }), asset.url.isFileURL { result.append("* SOURCE FILE: \(asset.url.path)") }
            return result
        }
        func motion(_ clip: Clip, reelName: String, at time: MediaTime) -> [String] {
            guard clip.speed != 1 || clip.isReversed else { return [] }
            let fps = clip.speed * rate.fps * (clip.isReversed ? -1 : 1)
            return ["M2   \(pad(reelName, 8))       \(String(format: "%05.1f", fps))                \(sourceTC(clip, at: time))"]
        }

        for (address, channel) in tracks {
            guard let track = self[address] else { continue }
            for (index, clip) in track.clips.enumerated() where clip.isEnabled {
                let head = track.transitions.first { $0.cut == clip.start }
                let tail = track.transitions.first { $0.cut == clip.end }
                let previous = index > 0 && track.clips[index - 1].end == clip.start ? track.clips[index - 1] : nil
                let next = index + 1 < track.clips.count && track.clips[index + 1].start == clip.end ? track.clips[index + 1] : nil
                let name = reel(clip)
                let recIn = head?.range.start ?? clip.start
                // The event ends where the next dissolve (or this clip's fade-out) begins.
                let recOut = tail.map { $0.range.start } ?? clip.end
                var text: [String] = []
                if let head {
                    let duration = rate.frames(head.range.duration)
                    let fromReel = previous.map(reel) ?? "BL"
                    let fromSource = previous.map { sourceTC($0, at: head.range.start) } ?? tc(.zero)
                    text.append(eventLine(fromReel, channel, "C", fromSource, fromSource, recIn, recIn))
                    text.append(eventLine(name, channel, "D    " + String(format: "%03d", duration), sourceTC(clip, at: recIn),
                                          sourceTC(clip, at: recOut), recIn, recOut))
                    if let previous { text += comments(previous) + comments(clip, prefix: "TO") } else { text += comments(clip, prefix: "TO") }
                } else {
                    guard recOut > recIn else { continue }
                    text.append(eventLine(name, channel, "C", sourceTC(clip, at: recIn), sourceTC(clip, at: recOut), recIn, recOut))
                    text += comments(clip)
                }
                text += motion(clip, reelName: name, at: recIn)
                if recOut > recIn || head != nil { lines.append((recIn, lines.count, text)) }
                if let tail, next == nil {
                    // A fade to black at a free tail: the clip dissolves into the black reel.
                    let duration = rate.frames(tail.range.duration)
                    let source = sourceTC(clip, at: tail.range.start)
                    var fade = [eventLine(name, channel, "C", source, source, tail.range.start, tail.range.start)]
                    fade.append(eventLine("BL", channel, "D    " + String(format: "%03d", duration), tc(.zero), tc(tail.range.duration),
                                          tail.range.start, tail.range.end))
                    fade += comments(clip)
                    lines.append((tail.range.start, lines.count, fade))
                }
            }
        }
        lines.sort { $0.record != $1.record ? $0.record < $1.record : $0.order < $1.order }
        var output = "TITLE: \(title ?? name)\nFCM: \(drop ? "DROP FRAME" : "NON-DROP FRAME")\n\n"
        for (number, entry) in lines.enumerated() {
            let event = String(format: "%03d", (number % 999) + 1)
            for line in entry.text {
                // A motion line is "M2 reel fps timecode" (four fields, the third a number). An event
                // line for a reel that happens to be named M2 has eight fields and still needs its number.
                let fields = line.split(separator: " ")
                let isMotion = fields.count == 4 && fields[0] == "M2" && Double(fields[2]) != nil
                output += line.hasPrefix("*") || isMotion ? line + "\n" : "\(event)  \(line)\n"
            }
            output += "\n"
        }
        return output
    }

    // MARK: Import

    /// Reads a CMX 3600 EDL into a timeline with `settings`. Record times are taken relative to
    /// `recordStart` (by default the hour the first event starts in, so 01:00:00:00 becomes zero). Media
    /// is matched to `assets` by source file, clip name or reel; the rest become offline stand-ins.
    public static func importCMX3600EDL(_ text: String, settings: TimelineSettings = TimelineSettings(),
                                        assets: [MediaAsset] = [], recordStart: MediaTime? = nil) throws -> InterchangeImport {
        var reader = EDLReader(settings: settings, assets: assets)
        return try reader.read(text, recordStart: recordStart)
    }
}

private struct EDLReader {
    let settings: TimelineSettings
    var resolver: InterchangeAssetResolver
    var warnings: [String] = []

    init(settings: TimelineSettings, assets: [MediaAsset]) {
        self.settings = settings
        resolver = InterchangeAssetResolver(assets: assets)
    }

    struct Event {
        var number: String
        var reel: String
        var channels: [TrackAddress]
        var kind: String
        var duration: Int
        var sourceIn: Int
        var sourceOut: Int
        var recordIn: Int
        var recordOut: Int
        var fromName: String?
        var toName: String?
        var sourceFile: String?
        var speed: Double?
    }

    func channels(_ field: String) -> [TrackAddress]? {
        switch field.uppercased() {
        case "V": [.video(0)]
        case "A", "A1": [.audio(0)]
        case "A2": [.audio(1)]
        case "A3": [.audio(2)]
        case "A4": [.audio(3)]
        case "AA", "A12": [.audio(0), .audio(1)]
        case "B", "A/V", "V/A": [.video(0), .audio(0)]
        case "AA/V", "V/AA": [.video(0), .audio(0), .audio(1)]
        default: nil
        }
    }

    mutating func read(_ text: String, recordStart: MediaTime?) throws -> InterchangeImport {
        let rate = settings.frameRate
        var title = "Imported EDL"
        var drop = false
        var events: [Event] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let upper = line.uppercased()
            if upper.hasPrefix("TITLE:") { title = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces); continue }
            if upper.hasPrefix("FCM:") { drop = upper.contains("DROP") && !upper.contains("NON"); continue }
            if line.hasPrefix("*") {
                let comment = line.dropFirst().trimmingCharacters(in: .whitespaces)
                let commentUpper = comment.uppercased()
                guard !events.isEmpty else { continue }
                if commentUpper.hasPrefix("FROM CLIP NAME:") { events[events.count - 1].fromName = String(comment.dropFirst(15)).trimmingCharacters(in: .whitespaces) }
                else if commentUpper.hasPrefix("TO CLIP NAME:") { events[events.count - 1].toName = String(comment.dropFirst(13)).trimmingCharacters(in: .whitespaces) }
                else if commentUpper.hasPrefix("SOURCE FILE:") { events[events.count - 1].sourceFile = String(comment.dropFirst(12)).trimmingCharacters(in: .whitespaces) }
                continue
            }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if fields.first?.uppercased() == "M2" {
                guard fields.count >= 3, let fps = Double(fields[2]) else { continue }
                // Applies to the latest event of this reel.
                if let index = events.lastIndex(where: { $0.reel == fields[1] }) { events[index].speed = fps / rate.fps }
                continue
            }
            guard fields.count >= 8, fields[0].allSatisfy(\.isNumber), let channel = channels(fields[2]) else { continue }
            let kind = fields[3].uppercased()
            var cursor = 4
            var duration = 0
            if kind != "C" {
                guard fields.count >= 9, let value = Int(fields[4]) else { continue }
                duration = value
                cursor = 5
            }
            guard fields.count >= cursor + 4 else { continue }
            let times = fields[cursor..<cursor + 4].map { Self.frame($0, rate: rate, drop: drop) }
            guard times.allSatisfy({ $0 != nil }) else { throw KinemaError("The EDL has a timecode Kinema can't read: “\(line)”.") }
            events.append(Event(number: fields[0], reel: fields[1], channels: channel, kind: kind, duration: duration,
                                sourceIn: times[0]!, sourceOut: times[1]!, recordIn: times[2]!, recordOut: times[3]!))
        }
        guard !events.isEmpty else { throw KinemaError("The EDL has no events.") }

        let earliest = events.map(\.recordIn).min() ?? 0
        let earliestHour = Timecode.components(forFrame: earliest, rate: rate, dropFrame: drop).hours
        let hourFrame = Timecode.frameIndex(of: Timecode.Components(hours: earliestHour, minutes: 0, seconds: 0, frames: 0, isDropFrame: drop),
                                            rate: rate) ?? 0
        let originFrame = recordStart.map { rate.frameIndex(at: $0) } ?? hourFrame
        let maxVideo = events.flatMap(\.channels).filter { $0.kind == .video }.map(\.index).max() ?? 0
        let maxAudio = events.flatMap(\.channels).filter { $0.kind == .audio }.map(\.index).max() ?? 0
        var timeline = Timeline(name: title, settings: settings, videoTrackCount: maxVideo + 1, audioTrackCount: maxAudio + 1)

        struct PendingTransition { var address: TrackAddress; var range: TimeRange; var cut: MediaTime; var fadeOut: Bool }
        var transitions: [PendingTransition] = []
        var placed: [PlacedClip] = []
        // A dissolve's first line (a zero-length cut) names the outgoing source; keep it for the D line.
        var outgoing: [String: Event] = [:]
        for event in events {
            let recordIn = rate.time(ofFrame: event.recordIn - originFrame)
            let recordOut = rate.time(ofFrame: event.recordOut - originFrame)
            if event.kind == "C" && event.recordOut == event.recordIn {
                outgoing[event.number] = event
                continue
            }
            if event.kind.hasPrefix("W") { warnings.append("Wipe \(event.kind) in event \(event.number) was read as a dissolve.") }
            if event.kind.hasPrefix("K") { warnings.append("Key in event \(event.number) was read as a cut.") }
            let isTransition = event.kind == "D" || event.kind.hasPrefix("W")
            guard recordOut > recordIn else { continue }
            let from = outgoing.removeValue(forKey: event.number)
            if event.reel.uppercased() == "BL" {
                // A fade to black: the outgoing clip runs on under the dissolve and fades out at its end.
                if isTransition, let from, from.reel.uppercased() != "BL" {
                    for address in event.channels {
                        if let index = placed.lastIndex(where: { $0.address == address && $0.clip.end == recordIn }) {
                            placed[index].clip.duration = recordOut - placed[index].clip.start
                        }
                        transitions.append(PendingTransition(address: address, range: TimeRange(start: recordIn, end: recordOut),
                                                             cut: recordOut, fadeOut: true))
                    }
                }
                continue
            }
            let name = event.toName ?? event.fromName ?? event.reel
            let fileURL = event.sourceFile.map { URL(fileURLWithPath: $0) }
            let asset = resolver.resolve(name: name, url: fileURL, reel: event.reel, kind: event.channels.contains { $0.kind == .video } ? .video : .audio,
                                         info: MediaInfo(duration: .zero,
                                                         video: VideoStreamInfo(encodedSize: settings.size, displaySize: settings.size, frameRate: rate),
                                                         audio: AudioStreamInfo(sampleRate: settings.audioSampleRate, channelCount: 2)))
            let known = resolver.created.contains { $0.id == asset.id } == false
            let timecodeStart = asset.info.startTimecode.map { rate.frameIndex(at: $0) } ?? 0
            let speed = abs(event.speed ?? 1)
            let reversed = (event.speed ?? 1) < 0
            let link: UUID? = event.channels.count > 1 ? UUID() : nil
            for address in event.channels {
                var clip = Clip(name: name, content: .media(assetID: asset.id), start: recordIn, duration: recordOut - recordIn,
                                sourceStart: rate.time(ofFrame: event.sourceIn - timecodeStart),
                                sourceLimit: known ? asset.sourceLimit : nil)
                clip.speed = speed > 0 ? speed : 1
                clip.isReversed = reversed
                clip.linkID = link
                placed.append(PlacedClip(clip, on: address))
                if isTransition && event.duration > 0 {
                    let length = rate.time(ofFrame: event.duration)
                    transitions.append(PendingTransition(address: address, range: TimeRange(start: recordIn, duration: min(length, recordOut - recordIn)),
                                                         cut: recordIn, fadeOut: false))
                }
            }
        }
        for item in placed { timeline.place([item], mode: .overwrite) }
        for pending in transitions {
            let typeID = pending.address.kind == .audio ? BuiltIn.constantPowerCrossfade : BuiltIn.crossDissolve
            timeline.insertTransitionFitting(ClipTransition(typeID: typeID, cut: pending.cut, range: pending.range), on: pending.address)
        }
        return InterchangeImport(timeline: timeline, newAssets: resolver.created, warnings: warnings)
    }

    /// A timecode field as a frame count.
    static func frame(_ text: String, rate: FrameRate, drop: Bool) -> Int? {
        let parts = text.split(whereSeparator: { ":;.".contains($0) }).compactMap { Int($0) }
        guard parts.count == 4 else { return nil }
        return Timecode.frameIndex(of: Timecode.Components(hours: parts[0], minutes: parts[1], seconds: parts[2], frames: parts[3],
                                                           isDropFrame: drop || text.contains(";")), rate: rate)
            ?? Timecode.frameIndex(of: Timecode.Components(hours: parts[0], minutes: parts[1], seconds: parts[2], frames: parts[3],
                                                           isDropFrame: false), rate: rate)
    }
}
