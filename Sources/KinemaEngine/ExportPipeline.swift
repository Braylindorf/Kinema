@preconcurrency import AVFoundation
import Foundation
import KinemaAudio
import KinemaCore
import KinemaMedia
import KinemaRender

protocol ExportSink: Sendable {
    func append(_ frame: VideoFrame, at time: MediaTime) async throws
    func append(audio channels: [[Float]]) async throws
    func finish() async throws
    func cancel()
}

extension MovieWriter: ExportSink {}

/// One producer, one consumer. A permit precedes the work, so both buffering and prefetch have a fixed bound.
private struct ExportBuffer<Element: Sendable>: Sendable {
    let values: AsyncStream<Element>
    let permits: AsyncStream<Void>
    private let output: AsyncStream<Element>.Continuation
    private let demand: AsyncStream<Void>.Continuation

    init(capacity: Int) {
        (values, output) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        (permits, demand) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        for _ in 0..<capacity { demand.yield(()) }
    }

    func yield(_ value: Element) throws {
        guard case .enqueued = output.yield(value) else { throw CancellationError() }
    }

    func consumed() { demand.yield(()) }
    func finish() { output.finish() }

    func cancel() {
        output.finish()
        demand.finish()
    }
}

struct ExportPlan: Sendable {
    let timeline: Timeline
    let project: Project
    private let frames: FramePipeline.ProjectFrames
    var settings: ExportSettings
    let range: TimeRange
    let frameRate: FrameRate
    let size: PixelSize
    let frameCount: Int
    let audioStart: Int64
    let audioEnd: Int64

    var sampleRate: Double { timeline.settings.audioSampleRate }
    var channels: Int { timeline.settings.audioChannelCount }

    init(timeline: Timeline, project: Project, range: TimeRange?, settings: ExportSettings) throws {
        self.timeline = timeline
        self.project = project
        frames = FramePipeline.ProjectFrames(project)
        self.settings = settings
        let whole = TimeRange(start: .zero, end: timeline.duration)
        let marked = timeline.inPoint.flatMap { start in
            timeline.outPoint.flatMap { $0 > start ? TimeRange(start: start, end: $0) : nil }
        }
        guard let range = (range ?? marked ?? whole).intersection(whole) else {
            throw KinemaError("There is nothing to export in the selected range.")
        }
        self.range = range
        frameRate = settings.frameRate ?? timeline.frameRate
        size = settings.size ?? timeline.settings.size
        guard settings.includeVideo || settings.includeAudio else {
            throw KinemaError("Enable picture or sound to export the sequence.")
        }
        let sampleRate = timeline.settings.audioSampleRate
        guard sampleRate.isFinite, sampleRate >= 1, sampleRate <= Double(Int32.max), timeline.settings.audioChannelCount > 0 else {
            throw KinemaError("The sequence has an invalid audio format.")
        }
        if settings.container == .mp4 {
            if settings.includeVideo && ![VideoCodec.h264, .hevc, .hevc10].contains(settings.videoCodec) {
                throw KinemaError("Choose the QuickTime container to export ProRes.")
            }
            if settings.includeAudio && settings.audioCodec != .aac {
                throw KinemaError("Choose the QuickTime container or WAV preset to export PCM audio.")
            }
        }
        if settings.includeVideo {
            guard !size.isEmpty, !timeline.settings.size.isEmpty else {
                throw KinemaError("The export needs a positive frame size.")
            }
            // The compositor's render scale and delivery encoders use even frame dimensions.
            guard size.width.isMultiple(of: 2), size.height.isMultiple(of: 2) else {
                throw KinemaError("The export frame width and height must be even numbers.")
            }
        }
        frameCount = settings.includeVideo ? frameRate.frameIndex(at: range.duration - MediaTime(ticks: 1)) + 1 : 0
        audioStart = range.start.sampleIndex(at: timeline.settings.audioSampleRate)
        audioEnd = range.end.sampleIndex(at: timeline.settings.audioSampleRate)
        if audioEnd <= audioStart {
            guard settings.includeVideo else { throw KinemaError("The export range contains no audio samples.") }
            self.settings.includeAudio = false
        }
    }

    func request(at index: Int) -> FramePipeline.Request {
        let offset = frameRate.time(ofFrame: index)
        let last = timeline.frameRate.floor(timeline.duration - MediaTime(ticks: 1))
        let time = min(last, timeline.frameRate.round(range.start + offset))
        var composition = frames.resolver.composition(timeline: timeline, time: time)
        if settings.videoCodec == .proRes4444 { composition.background = .clear }
        let scale = Double(size.width) / Double(composition.size.width)
        let precision = settings.videoCodec != .h264 && settings.videoCodec != .hevc
        if composition.size.scaled(by: scale) == size {
            return frames.request(composition,
                                         options: RenderOptions(scale: scale, highPrecision: precision), originalsOnly: true)
        }

        // Fit the entire sequence picture, including its adjustments and transitions, inside the
        // requested canvas. A nested composition keeps its coordinate space and crops at its edges.
        let fit = min(scale, Double(size.height) / Double(composition.size.height))
        var geometry = LayerGeometry.identity
        geometry.scaleX = fit
        geometry.scaleY = fit
        let layer = CompositionLayer(clipID: timeline.id, source: .nested(composition),
                                     sourceSize: composition.size, geometry: geometry)
        let fitted = FrameComposition(time: time, size: size, background: composition.background, items: [.layer(layer)])
        return frames.request(fitted,
                                     options: RenderOptions(highPrecision: precision), originalsOnly: true)
    }
}

extension Exporter {
    static func write(timeline: Timeline, project: Project, range: TimeRange?, settings: ExportSettings,
                      to url: URL, pipeline: FramePipeline, media: MediaLibrary, context: WorkContext) async throws {
        try context.checkCancelled()
        let plan = try ExportPlan(timeline: timeline, project: project, range: range, settings: settings)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".kinema-\(UUID().uuidString)")
            .appendingPathExtension(url.pathExtension)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let sink: any ExportSink
        do {
            if url.pathExtension.lowercased() == "wav" {
                guard !plan.settings.includeVideo, plan.settings.audioCodec != .aac else {
                    throw KinemaError("A WAV export needs audio only and a PCM codec.")
                }
                sink = try WaveWriter(url: temporary, plan: plan)
            } else {
                sink = try MovieWriter(url: temporary, settings: plan.settings, size: plan.size, frameRate: plan.frameRate,
                                       audioSampleRate: plan.sampleRate, audioChannelCount: plan.channels)
            }
            do {
                try await run(plan, pipeline: pipeline, sink: sink, media: media, context: context)
                try context.checkCancelled()
                // An atomic rename preserves an earlier export at this path if the new job fails.
                guard rename(temporary.path, url.path) == 0 else {
                    throw KinemaError("Couldn't save the finished export to “\(url.lastPathComponent)”: \(String(cString: strerror(errno)))")
                }
            } catch {
                sink.cancel()
                throw error
            }
        } catch {
            try context.checkCancelled()
            if error is CancellationError { throw CancellationError() }
            let detail = error.localizedDescription.replacingOccurrences(of: temporary.lastPathComponent,
                                                                        with: url.lastPathComponent)
            throw KinemaError(error is KinemaError ? detail : "Couldn't export “\(url.lastPathComponent)”: \(detail)")
        }
        context.progress(1)
    }

    static func run(_ plan: ExportPlan, pipeline: FramePipeline, sink: any ExportSink,
                    media: MediaLibrary, context: WorkContext) async throws {
        let decoded = ExportBuffer<FramePipeline.Decoded>(capacity: 2)
        let pictures = ExportBuffer<VideoFrame>(capacity: 2)
        let audio = ExportBuffer<[[Float]]>(capacity: 2)
        let block = 4096
        context.progress(0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { decoded.finish() }
                var demand = decoded.permits.makeAsyncIterator()
                for index in 0..<plan.frameCount {
                    try context.checkCancelled()
                    guard await demand.next() != nil else { throw CancellationError() }
                    try await decoded.yield(pipeline.decode(plan.request(at: index), access: .exact, strict: true))
                }
            }
            group.addTask {
                defer { pictures.finish() }
                var demand = pictures.permits.makeAsyncIterator()
                for await frame in decoded.values {
                    decoded.consumed()
                    try context.checkCancelled()
                    guard await demand.next() != nil else { throw CancellationError() }
                    try await pictures.yield(pipeline.compositeForExport(frame, codec: plan.settings.videoCodec))
                }
            }
            group.addTask {
                defer { audio.finish() }
                guard plan.settings.includeAudio else { return }
                let mixer = try await makeMixer(plan, media: media, context: context)
                let scratch = AudioScratch(channels: plan.channels, frames: block)
                var demand = audio.permits.makeAsyncIterator()
                var position = plan.audioStart
                while position < plan.audioEnd {
                    try context.checkCancelled()
                    guard await demand.next() != nil else { throw CancellationError() }
                    let count = Int(min(Int64(block), plan.audioEnd - position))
                    try audio.yield(scratch.mix(mixer, from: position, count: count))
                    position += Int64(count)
                }
            }
            group.addTask {
                var sound = audio.values.makeAsyncIterator()
                var samples = plan.audioStart
                var index = 0
                for await frame in pictures.values {
                    try context.checkCancelled()
                    let offset = plan.frameRate.time(ofFrame: index)
                    if plan.settings.includeAudio {
                        let lead = Int64(plan.sampleRate / 4)
                        let target = min(plan.audioEnd, plan.audioStart + offset.sampleIndex(at: plan.sampleRate) + lead)
                        while samples < target, let channels = await sound.next() {
                            audio.consumed()
                            try await sink.append(audio: channels)
                            samples += Int64(channels.first?.count ?? 0)
                        }
                    }
                    try await sink.append(frame, at: offset)
                    pictures.consumed()
                    index += 1
                    context.progress(0.99 * Double(index) / Double(plan.frameCount))
                }
                while plan.settings.includeAudio, let channels = await sound.next() {
                    audio.consumed()
                    try context.checkCancelled()
                    try await sink.append(audio: channels)
                    samples += Int64(channels.first?.count ?? 0)
                    if plan.frameCount == 0 {
                        context.progress(0.99 * Double(samples - plan.audioStart) / Double(plan.audioEnd - plan.audioStart))
                    }
                }
                try context.checkCancelled()
                // A closed stage is also how an upstream error winds down. Let that error reach the
                // group before attempting to finish a short file.
                let expectedSamples = plan.settings.includeAudio ? plan.audioEnd : plan.audioStart
                guard index == plan.frameCount, samples == expectedSamples else { return }
                try await sink.finish()
            }
            group.addTask {
                // WorkContext also supports UI cancellation flags that are independent of Task cancellation.
                while true {
                    try context.checkCancelled()
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            defer {
                decoded.cancel()
                pictures.cancel()
                audio.cancel()
                group.cancelAll()
            }
            for _ in 0..<4 { _ = try await group.next() }
        }
    }

    private static func makeMixer(_ plan: ExportPlan, media: MediaLibrary, context: WorkContext) async throws -> AudioMixer {
        let mixer = AudioMixer(sampleRate: plan.sampleRate, channelCount: plan.channels)
        var sources: [UUID: any AudioSampleSource] = [:]
        for id in AudioProgram.assetIDs(in: plan.timeline, project: plan.project) {
            try context.checkCancelled()
            guard let asset = plan.project.asset(id), asset.hasAudio else { continue }
            var conform = context
            conform.progress = { _ in }
            var original = asset
            original.proxyURL = nil
            let source = try await media.audio(for: original, sampleRate: plan.sampleRate, context: conform)
            guard source.sampleRate == plan.sampleRate else {
                throw KinemaError("Sound for “\(asset.name)” isn't available at the sequence sample rate.")
            }
            sources[id] = source
        }
        mixer.setProgram(AudioProgram(timeline: plan.timeline, project: plan.project, sources: sources))
        return mixer
    }
}

private final class AudioScratch {
    let channels: [UnsafeMutablePointer<Float>]

    init(channels: Int, frames: Int) {
        self.channels = (0..<channels).map { _ in .allocate(capacity: frames) }
    }

    deinit { for channel in channels { channel.deallocate() } }

    func mix(_ mixer: AudioMixer, from start: Int64, count: Int) -> [[Float]] {
        channels.withUnsafeBufferPointer { mixer.render(from: start, frameCount: count, into: $0) }
        return channels.map { Array(UnsafeBufferPointer(start: $0, count: count)) }
    }
}

/// Single-writer PCM sink for WAV. AVAudioFile finalizes the RIFF header when the file is released.
private final class WaveWriter: ExportSink, @unchecked Sendable {
    private var file: AVAudioFile?
    private let buffer: AVAudioPCMBuffer

    init(url: URL, plan: ExportPlan) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: plan.sampleRate,
            AVNumberOfChannelsKey: plan.channels,
            AVLinearPCMBitDepthKey: plan.settings.audioCodec == .pcm24 ? 24 : 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
            throw KinemaError("Couldn't allocate the WAV export buffer.")
        }
        self.file = file
        self.buffer = buffer
    }

    func append(_ frame: VideoFrame, at time: MediaTime) async throws {
        throw KinemaError("A WAV file cannot contain picture.")
    }

    func append(audio channels: [[Float]]) async throws {
        guard let file, let pointers = buffer.floatChannelData, let count = channels.first?.count else {
            throw KinemaError("Couldn't prepare samples for WAV export.")
        }
        buffer.frameLength = AVAudioFrameCount(count)
        for (channel, samples) in channels.enumerated() {
            samples.withUnsafeBufferPointer { source in
                if let address = source.baseAddress { pointers[channel].update(from: address, count: count) }
            }
        }
        try file.write(from: buffer)
    }

    func finish() async throws { file = nil }
    func cancel() { file = nil }
}
