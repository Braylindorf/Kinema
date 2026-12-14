import Foundation
import KinemaCore

/// Reading and writing project files. A project is a package (a folder that looks like one file):
/// `Name.kinema/project.json`, with room beside it for caches.
public enum ProjectFile {
    public static let fileExtension = "kinema"
    public static let typeIdentifier = "com.bsuite.kinema.project"

    private static let saves = NSLock()

    /// Rotates the last successfully saved document into project.previous.json.
    public static func write(_ project: Project, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(project)
            try saves.withLock {
                let current = url.appending(path: "project.json")
                if FileManager.default.fileExists(atPath: current.path) {
                    try Data(contentsOf: current).write(to: url.appending(path: "project.previous.json"), options: .atomic)
                }
                try bytes.write(to: current, options: .atomic)
            }
        } catch {
            throw KinemaError("Couldn't save “\(url.lastPathComponent)”: \(error.localizedDescription)")
        }
    }

    /// Replaces the recovery snapshot inside the package without rotating or changing the manual save.
    public static func autosave(_ project: Project, to url: URL) throws {
        do {
            let directory = url.appending(path: "Autosave")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(project).write(to: directory.appending(path: "project.json"), options: .atomic)
        } catch { throw KinemaError("Couldn’t autosave “\(url.lastPathComponent)”: \(error.localizedDescription)") }
    }

    private struct Version: Decodable { let formatVersion: Int }

    public static func read(from url: URL) throws -> Project {
        guard url.isFileURL else { throw KinemaError("Open a Kinema project from a folder on disk.") }
        do {
            let data = try Data(contentsOf: url.appendingPathComponent("project.json"))
            let decoder = JSONDecoder()
            let version = try decoder.decode(Version.self, from: data).formatVersion
            switch version {
            case Project.currentFormatVersion:
                var project = try decoder.decode(Project.self, from: data)
                try validate(project)
                for index in project.assets.indices {
                    guard let prior = project.assets[index].proxyURL,
                          prior.deletingLastPathComponent().lastPathComponent == "Proxies" else { continue }
                    let local = url.appending(path: "Proxies").appending(path: prior.lastPathComponent)
                    if FileManager.default.fileExists(atPath: local.path) { project.assets[index].proxyURL = local }
                }
                return project
            case (Project.currentFormatVersion + 1)...:
                throw KinemaError("“\(url.lastPathComponent)” was saved by a newer version of Kinema.")
            default:
                // Add historical schema migrations here before decoding the current model.
                throw KinemaError("“\(url.lastPathComponent)” uses an unknown project format.")
            }
        } catch let error as KinemaError {
            throw error
        } catch {
            throw KinemaError("Couldn't open “\(url.lastPathComponent)”: \(error.localizedDescription)")
        }
    }

    // Synthesized Decodable bypasses FrameRate's initializer. Reject invalid
    // divisors and overflowing tick scales before playback or the timeline uses them.
    private static func validate(_ project: Project) throws {
        func validateRate(_ rate: FrameRate) throws {
            guard rate.numerator > 0, rate.denominator > 0,
                  rate.denominator <= Int64.max / MediaTime.ticksPerSecond,
                  rate.fps >= 0.5, rate.fps < Double(MediaTime.ticksPerSecond) else {
                throw KinemaError("The project contains an invalid frame rate.")
            }
        }
        for timeline in project.timelines {
            try validateRate(timeline.frameRate)
            let settings = timeline.settings
            guard settings.audioSampleRate.rounded() > 0, settings.audioSampleRate < Double(Int64.max),
                  settings.audioChannelCount > 0 else {
                throw KinemaError("The project contains invalid sequence audio settings.")
            }
            guard (1...16_384).contains(settings.size.width), (1...16_384).contains(settings.size.height) else {
                throw KinemaError("The project contains an unsupported sequence size.")
            }
        }
        for asset in project.assets {
            guard asset.url.isFileURL, asset.proxyURL?.isFileURL != false else {
                throw KinemaError("Project media and proxies must point to files on disk.")
            }
            if let video = asset.info.video { try validateRate(video.frameRate) }
        }
    }
}
