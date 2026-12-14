// OWNER: App workstream (A1). Final Cut Pro 7 XML and CMX 3600 EDL in and out, through Core's readers and
// writers (`Timeline.fcp7XML`, `cmx3600EDL`, `importFCP7XML`, `importCMX3600EDL`).
import Foundation
import KinemaCore

extension SessionCommands {
    /// The active sequence written as `format`, or nil with no sequence.
    public func interchangeText(_ format: InterchangeFormat) -> String? {
        guard let timeline else { return nil }
        switch format {
        case .fcpXML: return timeline.fcp7XML(project: session.project)
        case .edl:
            let audio = Array(timeline.audioTracks.indices.prefix(4))
            return timeline.cmx3600EDL(project: session.project, videoTrack: timeline.videoTracks.isEmpty ? nil : 0, audioTracks: audio,
                                       title: timeline.name)
        }
    }

    /// The file extension for `format`.
    public static func fileExtension(_ format: InterchangeFormat) -> String { format == .fcpXML ? "xml" : "edl" }

    /// Reads a sequence from an FCP 7 XML or EDL file (by extension) into the project as one undo step,
    /// with offline stand-ins for media the project doesn't have, and opens it. What was read only
    /// approximately is reported in the status bar. Returns the new sequence's id.
    @discardableResult
    public func importInterchange(from url: URL) throws -> UUID {
        let data = try Data(contentsOf: url)
        let read: InterchangeImport
        if url.pathExtension.lowercased() == "edl" {
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw KinemaError("“\(url.lastPathComponent)” isn't a text file.")
            }
            read = try Timeline.importCMX3600EDL(text, settings: timeline?.settings ?? TimelineSettings(), assets: session.project.assets)
        } else {
            read = try Timeline.importFCP7XML(data, assets: session.project.assets)
        }
        var imported = read.timeline
        if imported.name.isEmpty { imported.name = url.deletingPathExtension().lastPathComponent }
        let sequence = imported
        session.edit("Import Sequence") { project in
            project.assets.append(contentsOf: read.newAssets)
            project.timelines.append(sequence)
        }
        session.activateTimeline(sequence.id)
        let offline = read.newAssets.count
        var message = "Imported \(sequence.name)"
        if offline > 0 { message += " with \(offline) offline \(offline == 1 ? "clip" : "clips") to relink" }
        if let warning = read.warnings.first { message += ". \(warning)" }
        session.statusMessage = message
        return sequence.id
    }
}
