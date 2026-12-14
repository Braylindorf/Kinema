// OWNER: lead (contract). W5 owns the mixer, DSP and device implementations.
import Foundation
import KinemaCore

/// Everything the mixer needs to play a timeline's sound: an immutable snapshot, built off the audio
/// thread whenever the timeline changes and handed over in one step.
public struct AudioProgram: Sendable {
    var tracks: [TrackPlan] = []
    public private(set) var sampleRate: Double = 48_000
    /// The end of the last clip, in frames at `sampleRate`.
    public private(set) var frameCount: Int64 = 0

    /// Silence.
    public init() {}

    /// The sound of `timeline`. `sources` holds the conformed audio of each asset by asset id (at the
    /// timeline's sample rate); clips whose asset isn't in it yet are silent until a later program includes it.
    /// Honours track mute and solo, clip enablement, clip and track volume and pan, speed, fades,
    /// audio transitions, clip and track effects, and nested timelines.
    public init(timeline: Timeline, project: Project, sources: [UUID: any AudioSampleSource]) {
        self.init(timeline, project, sources, ancestors: [])
    }

    init(_ timeline: Timeline, _ project: Project, _ sources: [UUID: any AudioSampleSource], ancestors: Set<UUID>) {
        guard !ancestors.contains(timeline.id) else { return }
        let rate = timeline.settings.audioSampleRate
        guard rate.isFinite, (1...768_000).contains(rate) else { return }
        sampleRate = rate
        frameCount = timeline.duration.sampleIndex(at: sampleRate)
        let solo = timeline.audioTracks.contains { $0.isSolo }
        tracks = timeline.audioTracks.compactMap { track in
            guard track.isEnabled, !solo || track.isSolo else { return nil }
            return TrackPlan(track, rate: timeline.settings.audioSampleRate) { clip in
                switch clip.content {
                case let .media(id): return sources[id].map { .asset($0) }
                case let .nested(id):
                    guard let child = project.timeline(id), id != timeline.id, !ancestors.contains(id) else { return nil }
                    return .nested(AudioProgram(child, project, sources, ancestors: ancestors.union([timeline.id])),
                                   max(1, child.settings.audioChannelCount))
                default: return nil
                }
            }
        }
    }

    /// The asset ids whose sound `timeline` uses (so the caller knows what to conform).
    public static func assetIDs(in timeline: Timeline, project: Project) -> Set<UUID> {
        var result = Set<UUID>(), visited = Set<UUID>()
        func visit(_ sequence: Timeline) {
            guard visited.insert(sequence.id).inserted else { return }
            for track in sequence.audioTracks {
                for clip in track.clips where clip.frameHold == nil {
                    if let id = clip.assetID { result.insert(id) }
                    if case let .nested(id) = clip.content, let child = project.timeline(id) { visit(child) }
                }
            }
        }
        visit(timeline)
        return result
    }
}

/// Mixes a timeline's sound: reads the clips' samples, applies gain, pan, fades and effects, and sums
/// the tracks. The same mixer serves live playback (called by `AudioOutput` on the audio thread) and
/// export (called directly, faster than realtime).
public final class AudioMixer: @unchecked Sendable {
    public let sampleRate: Double
    public let channelCount: Int

    private let state: MixerState

    public init(sampleRate: Double = 48_000, channelCount: Int = 2) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        state = MixerState(rate: sampleRate, channels: channelCount)
    }

    /// Replaces the graph at the next render boundary. Preparation and reclamation run on the caller.
    public func setProgram(_ program: AudioProgram) { state.publish(program) }

    /// Replaces planar output for this timeline range. One render consumer per mixer. A jump resets DSP state.
    public func render(from startFrame: Int64, frameCount: Int, into channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>) {
        state.render(startFrame, frameCount, channels)
    }

    func renderShuttle(_ frame: Int64, _ count: Int, _ out: UnsafeBufferPointer<UnsafeMutablePointer<Float>>) {
        state.render(frame, count, out, fadeSeek: false)
    }

    /// The highest output level per channel since the last call, in linear amplitude.
    public func takePeakLevels() -> [Float] { state.peaks.take() }

    /// Capture once per program revision for lock-free polling on a display timer.
    public func trackMeters() -> [UUID: AudioTrackMeter] { state.trackMeters() }

    /// RMS and held intersample peak for every active track, in output channel order.
    public func takeTrackLevels() -> [UUID: [AudioChannelLevel]] { trackMeters().mapValues { $0.takeLevels() } }

    /// Current master loudness, updated every 100 ms.
    public func loudnessLevels() -> MasterLoudnessLevels { state.loudness.read() }

    /// Post-fader peak levels since the previous reading, by track ID and output channel.
    public func takeTrackPeakLevels() -> [UUID: [Float]] { state.trackPeaks() }
}

/// Plays a mixer through the Mac's sound output, and keeps the clock everything else follows.
///
/// Sound can't be stretched to wait for pictures, so playback is slaved to the audio device:
/// `currentTime` is the timeline time being heard right now, and the engine shows the picture for it.
public final class AudioOutput: @unchecked Sendable {
    public let mixer: AudioMixer

    private let transport: OutputTransport

    /// Silent mode never opens a device and uses the host clock.
    public init(mixer: AudioMixer, usesDevice: Bool = true) {
        self.mixer = mixer
        transport = OutputTransport(mixer, usesDevice)
    }

    /// Starts at a timeline time and signed shuttle rate. Sound follows speeds through ±2×.
    public func start(at time: MediaTime, rate: Double = 1) throws { try transport.start(time, rate) }

    /// Stops at the current presentation time.
    public func stop() { transport.stop() }
    public var isRunning: Bool { transport.clock.running.load(ordering: .acquiring) }

    /// The timeline time being heard now. Lock-free from any thread.
    public var currentTime: MediaTime { transport.clock.time() }

    /// Monitor level after the mix, from zero to one.
    public var volume: Double {
        get { transport.level.value.load(ordering: .relaxed) }
        set { transport.level.value.store(bounded(newValue, 0...1), ordering: .relaxed) }
    }
}

/// Every audio effect and audio transition Kinema has.
public enum AudioEffects {
    public static let descriptors: [EffectDescriptor] = EffectRack.types.map { $0.descriptor }

    public static let transitionDescriptors: [TransitionDescriptor] = [
        TransitionDescriptor(id: BuiltIn.constantPowerCrossfade, name: "Constant Power", category: "Crossfade", kind: .audio),
        TransitionDescriptor(id: "audio.constantGain", name: "Constant Gain", category: "Crossfade", kind: .audio),
        TransitionDescriptor(id: "audio.exponential", name: "Exponential Fade", category: "Crossfade", kind: .audio),
    ]

    public static func descriptor(for typeID: String) -> EffectDescriptor? { descriptors.first { $0.id == typeID } }
}
