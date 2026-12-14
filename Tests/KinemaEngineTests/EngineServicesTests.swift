import Foundation
import KinemaAudio
import KinemaCore
import Testing
@testable import KinemaEngine

struct EngineServicesTests {
    @Test func exportQueueReordersWaitingJobsAndWaitsForCancellationCleanup() async throws {
        let h = try EngineHarness()
        let calls = EngineBox<[String]>([])
        let queue = ExportQueue { _, url, context in
            let name = url.lastPathComponent
            calls.withValue { $0.append(name) }
            if name == "first" {
                context.progress(0.5)
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    calls.withValue { $0.append("cleanup") }
                    throw error
                }
            }
        }
        let updates = await queue.updates()
        let observed = EngineBox<[ExportQueue.Job]>([])
        let observer = Task {
            for await jobs in updates { observed.withValue { $0 = jobs } }
        }
        defer { observer.cancel() }
        func enqueue(_ name: String) async -> UUID {
            await queue.enqueue(timeline: h.timeline, project: h.project, settings: ExportSettings(),
                                to: URL(filePath: "/\(name)"))
        }
        let first = await enqueue("first")
        let second = await enqueue("second")
        let third = await enqueue("third")
        let fourth = await enqueue("fourth")
        try await waitForEngine { observed.snapshot.first?.state == .exporting(progress: 0.5) }
        await queue.move(third, before: second)
        await queue.cancel(fourth)
        await queue.cancel(first)
        try await waitForEngine {
            observed.snapshot.filter { $0.state == .completed }.count == 2
        }
        #expect(calls.snapshot == ["first", "cleanup", "third", "second"])
        #expect(observed.snapshot.map(\.id) == [first, third, second, fourth])
        #expect(observed.snapshot.map(\.state) == [.cancelled, .completed, .completed, .cancelled])
    }

    @Test func audioConformsAtTheSequenceRateAndSwapsInTheReadyProgram() async throws {
        let asset = MediaAsset(name: "Conform", url: URL(filePath: "/engine-test-tone"), kind: .audio,
                               info: MediaInfo(duration: MediaTime(seconds: 1),
                                               audio: AudioStreamInfo(sampleRate: 44_100, channelCount: 1)))
        var project = Project()
        project.assets = [asset]
        var timeline = Timeline(previewing: asset)
        timeline.settings.audioSampleRate = 96_000
        let input = GatedAudio()
        let audio = PlaybackAudio(media: input)
        let mixer = AudioMixer(sampleRate: 96_000, channelCount: 1)
        let changes = EngineBox<[[UUID: Double]]>([])
        let observation = audio.observe { progress in changes.withValue { $0.append(progress) } }
        defer { observation.cancel() }
        audio.setTimeline(timeline, project: project, mixer: mixer) { error in Issue.record(Comment(rawValue: error.description)) }
        try await waitForEngine { audio.progress[asset.id] == 0.25 }
        #expect(input.rate.snapshot == 96_000)
        #expect(mixedSample(mixer) == 0)
        input.completed.withValue { $0 = true }
        try await waitForEngine { changes.snapshot.last == [:] }
        var readPosition: Int64 = 0
        try await waitForEngine {
            defer { readPosition += 128 }
            return mixedSample(mixer, from: readPosition) > 0.1
        }
        #expect(changes.snapshot.contains([asset.id: 0]))
        #expect(audio.progress.isEmpty)
    }

    private func mixedSample(_ mixer: AudioMixer, from position: Int64 = 0) -> Float {
        var samples = [Float](repeating: 0, count: 128)
        samples.withUnsafeMutableBufferPointer { samples in
            if let pointer = samples.baseAddress {
                [pointer].withUnsafeBufferPointer { mixer.render(from: position, frameCount: samples.count, into: $0) }
            }
        }
        return samples.max() ?? 0
    }
}

private struct GatedAudio: AudioProvider {
    let completed = EngineBox(false)
    let rate = EngineBox<Double?>(nil)

    func cachedAudio(for asset: MediaAsset) -> (any AudioSampleSource)? { nil }

    func audio(for asset: MediaAsset, sampleRate: Double, context: WorkContext) async throws -> any AudioSampleSource {
        rate.withValue { $0 = sampleRate }
        context.progress(0.25)
        while !completed.snapshot { try await Task.sleep(for: .milliseconds(1)) }
        return MemoryAudioSource(sampleRate: sampleRate, channels: [[Float](repeating: 0.5, count: Int(sampleRate))])
    }
}
