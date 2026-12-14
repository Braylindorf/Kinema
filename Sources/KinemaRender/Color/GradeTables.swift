import Foundation
import KinemaCore
import Metal
import PrismColorCore
import PrismColorMetal

/// Cache immutable bindings. Reusing a mutable coefficient buffer for the next
/// frame while the GPU is still drawing this one would make keyframes flicker.
final class GradeCache: @unchecked Sendable {
    static let shared = GradeCache()

    private struct FileKey: Hashable {
        let url: URL
        let date: Date?
        let size: Int

        init(_ path: String) throws {
            url = URL(fileURLWithPath: path).standardizedFileURL
            guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  info.isRegularFile == true, let bytes = info.fileSize, bytes <= CubeLUT.maximumFileBytes else {
                throw KinemaError("Choose a readable cube file of at most 128 MB.")
            }
            date = info.contentModificationDate
            size = bytes
        }
    }

    private struct Key: Hashable {
        let id: String
        let values: [String: ParamValue]
        let file: FileKey?
    }

    // The lock guards the LRU only. File reads and compilation run outside it.
    private let lock = NSLock()
    private var entries: [(Key, GradeProgram)] = []
    private let budget = Int(min(64 << 20, ProcessInfo.processInfo.physicalMemory / 256))
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))

    private init() {
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            lock.withLock { entries.removeAll() }
        }
        pressure.resume()
    }

    func program(descriptor: EffectDescriptor, stages: [GradeStage], grade: PrismGrade, device: RenderDevice) throws -> GradeProgram {
        let path = grade.values["file"]?.text ?? ""
        let file = try path.isEmpty || grade["intensity"] == 0 ? nil : FileKey(path)
        let key = Key(id: descriptor.id, values: grade.values, file: file)
        if let hit = lock.withLock({ () -> GradeProgram? in
            guard let i = entries.firstIndex(where: { $0.0 == key }) else { return nil }
            let entry = entries.remove(at: i)
            entries.append(entry)
            return entry.1
        }) { return hit }

        let lut: GradeLUT?
        if let file {
            let cached = lock.withLock { entries.last { $0.0.file == file }?.1.lut }
            lut = try cached ?? GradeLUT(file.url, device: device.device)
        } else { lut = nil }
        let program: GradeProgram
        do {
            program = try GradeProgram(descriptor: descriptor, stages: stages, grade: grade, lut: lut, device: device)
        } catch let error as KinemaError { throw error }
        catch { throw KinemaError("Check the settings for “\(descriptor.name)”.") }
        lock.withLock {
            entries.append((key, program))
            while entries.count > 24 || entries.reduce(0, { $0 + $1.1.bytes }) > budget {
                entries.removeFirst()
            }
        }
        return program
    }
}

struct GradeLUT {
    let function: String
    let tables: MetalTables

    init(_ url: URL, device: any MTLDevice) throws {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: CubeLUT.maximumFileBytes + 1) ?? Data()
            let lut = try CubeLUT(data: data)
            let program = try MetalProgram(lut.transformPlan(interpolation: .tetrahedral))
            function = program.function(named: "applyCube")
            tables = try MetalTables(program, device: device)
        } catch {
            throw KinemaError("Couldn't read the LUT “\(url.lastPathComponent)”.")
        }
    }
}
