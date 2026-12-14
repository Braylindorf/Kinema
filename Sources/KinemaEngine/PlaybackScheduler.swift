import Foundation
import KinemaAudio
import KinemaCore
import KinemaMedia
import KinemaRender
import Synchronization

/// Timings for the frame selected at a refresh, and the pipeline's state at that refresh.
public struct PlaybackStatistics: Sendable {
    public let time: MediaTime
    public let decodeTime: Duration
    public let compositeTime: Duration
    /// CPU encoding wall time and Metal command-buffer GPU time, in seconds when measured.
    public let compositeCPUTime: Double?
    public let compositeGPUTime: Double?
    public let totalTime: Duration
    public let schedulingTime: Duration
    public let queueDepth: Int
    public let droppedFrameCount: Int
    public let quality: PlaybackQuality
    public let displayClockTime: MediaTime
}

/// Plays a timeline against the audio clock and delivers frames on display refreshes.
/// Public methods publish intent under a short lock. The worker owns the clock, presentation,
/// lookahead jobs and cache. Media, composition and observer callbacks never run under the lock.
public final class PlaybackEngine: @unchecked Sendable {
    public let services: EngineServices

    private enum Mode: Equatable {
        case paused
        case seek(FrameAccess)
        case playing(Double)

        var rate: Double {
            if case .playing(let rate) = self { return rate }
            return 0
        }
    }

    private struct Intent {
        var serial = 0
        var transport = 0
        var content = 0
        var timeline: Timeline?
        var project = Project()
        var duration = MediaTime.zero
        var time = MediaTime.zero
        var mode = Mode.paused
        var loops = false
        var playRange: TimeRange?
        var aroundRange: TimeRange?
        var quality = PlaybackQuality.full
        var adaptive = false
        var dropped = 0
        var volume = 1.0

        var frameRate: FrameRate { timeline?.frameRate ?? .fps30 }
        var bounds: TimeRange {
            let whole = TimeRange(start: .zero, end: duration)
            return (aroundRange ?? playRange).map { $0.intersection(whole) ?? .zero } ?? whole
        }
    }

    private struct Rendered: Sendable {
        var frame: VideoFrame?
        var exact = false
        var failures: [UUID: KinemaError] = [:]
        var error: KinemaError?
        var decode: Duration = .zero
        var composite: Duration = .zero
        var compositeCPU: Double?
        var compositeGPU: Double?
        var total: Duration = .zero
    }

    private struct Job {
        let id: Int
        let key: FramePipeline.Request
        let task: Task<Void, Never>
    }

    private let lock = NSLock()
    private var intent = Intent()
    private var frameObservers: [UUID: @Sendable (VideoFrame) -> Void] = [:]
    private var timeObservers: [UUID: @Sendable (MediaTime) -> Void] = [:]
    private var stateObservers: [UUID: @Sendable () -> Void] = [:]
    private var errorObservers: [UUID: @Sendable (KinemaError) -> Void] = [:]
    private var statsObservers: [UUID: @Sendable (PlaybackStatistics) -> Void] = [:]
    private var wakeQueued = false
    private var tickQueued = false
    private var tickTimestamp: CFTimeInterval?
    private var monitor: Monitor

    private struct Monitor: Sendable {
        let mixer: AudioMixer
        let clock: any PlaybackClock
    }

    private let worker = DispatchQueue(label: "Kinema.Playback", qos: .userInitiated)
    private let pipeline: FramePipeline
    private let refresh: any PlaybackRefresh
    private let usesAudioDevice: Bool
    private let injectedClock: (any PlaybackClock)?
    private let audio: PlaybackAudio
    private let pressure: DispatchSourceMemoryPressure

    // Worker-owned state.
    private var applied = Intent(serial: -1)
    private var frameProject = FramePipeline.ProjectFrames(Project())
    private var clockStarted = false
    private var refreshStarted = false
    private var playbackHead = 0
    private var window: [(index: Int, key: FramePipeline.Request)] = []
    private var ready: [Int: (key: FramePipeline.Request, value: Rendered)] = [:]
    private var jobs: [Int: Job] = [:]
    private var retired: [Int: Task<Void, Never>] = [:]
    private var nextJob = 0
    private var preview: Job?
    private var previewSerial = -1
    private var previewAccess = FrameAccess.exact
    private var scrubStage = FrameAccess.exact
    private var settleTimer: DispatchSourceTimer?
    private var lastDue: (index: Int, delivered: Bool)?
    private var lastPrediction: MediaTime?
    private var shown: FramePipeline.Request?
    private var shownExact = false
    private var reportedTime = MediaTime.zero
    private var cache = RenderedFrameCache()
    private var errors = Set<UUID>()
    private var compositorFailed = false
    private var dropStreak = 0
    private var smoothStreak = 0

    /// `usesAudioDevice: false` plays without opening a sound device (tests, and engines that should be silent).
    public convenience init(services: EngineServices, usesAudioDevice: Bool = true) {
        self.init(services: services, pipeline: FramePipeline(services), usesAudioDevice: usesAudioDevice,
                  clock: nil, refresh: DisplayRefresh())
    }

    init(services: EngineServices, pipeline: FramePipeline, usesAudioDevice: Bool = false,
         clock: (any PlaybackClock)?, refresh: any PlaybackRefresh) {
        self.services = services
        self.pipeline = pipeline
        self.refresh = refresh
        self.usesAudioDevice = usesAudioDevice
        injectedClock = clock
        let mixer = AudioMixer()
        monitor = Monitor(mixer: mixer, clock: clock ?? AudioOutput(mixer: mixer, usesDevice: usesAudioDevice))
        audio = PlaybackAudio(media: services.media)
        pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: worker)
        pressure.setEventHandler { [weak self] in self?.cache.removeAll() }
        pressure.resume()
    }

    deinit {
        pressure.cancel()
        settleTimer?.cancel()
        refresh.stop()
        monitor.clock.stop()
        preview?.task.cancel()
        for job in jobs.values { job.task.cancel() }
        for task in retired.values { task.cancel() }
    }

    /// Sets the content after an edit. Playback continues, and pictures with unchanged compositions stay valid.
    /// Nil shows nothing.
    public func setTimeline(_ timeline: Timeline?, project: Project) {
        let duration = timeline?.duration ?? .zero
        change {
            $0.timeline = timeline
            $0.project = project
            $0.duration = duration
            $0.content &+= 1
            if timeline == nil {
                $0.mode = .paused
                $0.transport &+= 1
            }
            $0.time = $0.frameRate.floor(min($0.time, duration))
        }
    }

    /// The timeline time of the frame being shown. While playing, this follows the audio clock.
    public var currentTime: MediaTime { lock.withLock { intent.time } }
    public var isPlaying: Bool { rate != 0 }
    /// The current speed: 1 normal, 2 double, −1 backward. Zero when paused.
    public var rate: Double { lock.withLock { intent.mode.rate } }
    /// The end of the timeline (zero when there is none).
    public var duration: MediaTime { lock.withLock { intent.duration } }

    /// Starts (or changes the speed of) playback from the current time. Stops at the end of the timeline
    /// or of `playRange`, or wraps around when `loops` is on.
    public func play(rate: Double = 1) {
        guard rate.isFinite, rate != 0 else { pause(); return }
        change {
            $0.aroundRange = nil
            Self.start(&$0, rate: rate)
        }
    }

    public func pause() {
        change {
            $0.aroundRange = nil
            $0.mode = .paused
            $0.transport &+= 1
        }
    }

    public func togglePlayback() {
        change {
            $0.aroundRange = nil
            if $0.mode.rate == 0 {
                Self.start(&$0, rate: 1)
            } else {
                $0.mode = .paused
                $0.transport &+= 1
            }
        }
    }

    /// Moves and snaps the playhead. A drag coalesces requests and follows its quick preview with an exact frame.
    public func seek(to newTime: MediaTime, access: FrameAccess = .exact) {
        change { Self.seek(&$0, to: newTime, access: access) }
    }

    /// Steps by whole frames (negative = backward). Pauses first.
    public func step(frames: Int) {
        change {
            let rate = $0.frameRate
            let current = rate.frameIndex(at: $0.time)
            let (index, overflow) = current.addingReportingOverflow(frames)
            let upper = rate.frameIndex(at: $0.duration)
            let target = overflow ? (frames < 0 ? 0 : upper) : min(max(0, index), upper)
            Self.seek(&$0, to: rate.time(ofFrame: target), access: .exact)
        }
    }

    public var loops: Bool {
        get { lock.withLock { intent.loops } }
        set { change { $0.loops = newValue } }
    }

    /// Limits playback to a range (play In to Out). Nil = the whole timeline.
    public var playRange: TimeRange? {
        get { lock.withLock { intent.playRange } }
        set { change {
            $0.aroundRange = nil
            $0.playRange = newValue
        } }
    }

    /// Plays a temporary range around the current playhead and preserves the selected In/Out range.
    public func playAround(before: MediaTime = MediaTime(seconds: 2), after: MediaTime = MediaTime(seconds: 2)) {
        change {
            let start = max(.zero, $0.time - max(.zero, before))
            let end = min($0.duration, $0.time + max(.zero, after))
            $0.aroundRange = TimeRange(start: start, end: end)
            $0.time = $0.frameRate.floor(start)
            Self.start(&$0, rate: 1)
        }
    }

    /// The resolution frames are rendered at for playback and scrubbing. Paused frames are always full.
    public var quality: PlaybackQuality {
        get { lock.withLock { intent.quality } }
        set { change { $0.quality = newValue } }
    }

    /// Sustained misses during normal or slower playback can reduce render resolution and recover it later.
    public var adaptiveQualityEnabled: Bool {
        get { lock.withLock { intent.adaptive } }
        set { change { $0.adaptive = newValue } }
    }

    /// Frames that were due but skipped to stay in sync. Resets on `play`.
    public var droppedFrameCount: Int { lock.withLock { intent.dropped } }

    /// The output level per channel (linear, 1.0 = 0 dBFS) since the last call. For meters.
    public func takeAudioLevels() -> [Float] { lock.withLock { monitor.mixer }.takePeakLevels() }

    /// The monitor volume, 0…1.
    public var volume: Double {
        get { lock.withLock { intent.volume } }
        set { change { $0.volume = min(max(newValue, 0), 1) } }
    }

    /// Asset ids and their progress, from zero to one, while sound is being conformed.
    public var conformingAudio: [UUID: Double] { audio.progress }

    /// Registers for updates to the assets that are conforming and their progress.
    public func observeAudioConform(_ handler: @escaping @Sendable ([UUID: Double]) -> Void) -> EngineObservation {
        audio.observe(handler)
    }

    /// Called with each frame to show, on the engine's worker.
    public func observeFrames(_ handler: @escaping @Sendable (VideoFrame) -> Void) -> EngineObservation {
        observe(handler, in: \.frameObservers)
    }

    /// Called whenever the published playhead position changes, on the engine's worker.
    public func observeTime(_ handler: @escaping @Sendable (MediaTime) -> Void) -> EngineObservation {
        observe(handler, in: \.timeObservers)
    }

    /// Called when playback starts, stops or changes speed, on the engine's worker.
    public func observeState(_ handler: @escaping @Sendable () -> Void) -> EngineObservation {
        observe(handler, in: \.stateObservers)
    }

    /// Reports the first decode error per asset and the first in each consecutive run of compositor errors.
    public func observeErrors(_ handler: @escaping @Sendable (KinemaError) -> Void) -> EngineObservation {
        observe(handler, in: \.errorObservers)
    }

    /// Reports per-frame timing and drop accounting, on the engine's worker.
    public func observeStatistics(_ handler: @escaping @Sendable (PlaybackStatistics) -> Void) -> EngineObservation {
        observe(handler, in: \.statsObservers)
    }

    /// Renders one exact picture independently of the transport, at the given fraction of timeline size.
    public func renderFrame(at time: MediaTime, scale: Double = 1) async throws -> VideoFrame {
        let input = lock.withLock { intent }
        guard let timeline = input.timeline else { throw KinemaError("There is no sequence to render.") }
        guard scale.isFinite, scale > 0, scale <= 1 else { throw KinemaError("The frame scale must be greater than zero and at most one.") }
        let time = timeline.frameRate.floor(min(max(.zero, time), max(.zero, input.duration - MediaTime(ticks: 1))))
        let key = Self.request(timeline, input.project, time: time, scale: scale, originalsOnly: true)
        let decoded = try await pipeline.decode(key, access: .exact, strict: true)
        return try await pipeline.composite(decoded)
    }

    private func observe<Handler: Sendable>(_ handler: Handler,
                                            in path: ReferenceWritableKeyPath<PlaybackEngine, [UUID: Handler]> & Sendable)
        -> EngineObservation {
        let id = UUID()
        lock.withLock { self[keyPath: path][id] = handler }
        return EngineObservation { [weak self] in
            guard let self else { return }
            self.lock.withLock { self[keyPath: path][id] = nil }
        }
    }

    private static func seek(_ input: inout Intent, to time: MediaTime, access: FrameAccess) {
        input.time = input.frameRate.floor(min(max(time, .zero), input.duration))
        input.aroundRange = nil
        input.mode = .seek(access)
        input.transport &+= 1
    }

    private static func start(_ input: inout Intent, rate: Double) {
        let bounds = input.bounds
        guard !bounds.isEmpty else {
            input.mode = .paused
            input.transport &+= 1
            return
        }
        if !bounds.contains(input.time) || (rate < 0 && input.time <= bounds.start) {
            input.time = rate > 0 ? bounds.start : input.frameRate.floor(bounds.end - MediaTime(ticks: 1))
        }
        input.mode = .playing(rate)
        input.dropped = 0
        input.transport &+= 1
    }

    private func change(_ update: (inout Intent) -> Void) {
        let needsWake = lock.withLock {
            update(&intent)
            intent.serial &+= 1
            if wakeQueued { return false }
            wakeQueued = true
            return true
        }
        if needsWake {
            worker.async { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.wakeQueued = false }
                self.reconcile()
            }
        }
    }

    private func reconcile() {
        let next = lock.withLock { intent }
        guard next.serial != applied.serial else { return }
        let previous = applied
        applied = next
        if next.content != previous.content || previous.serial < 0 {
            frameProject = FramePipeline.ProjectFrames(next.project)
            updateAudio(next)
            if previous.timeline?.id != next.timeline?.id {
                errors.removeAll()
                compositorFailed = false
            }
        }
        if next.volume != previous.volume {
            var clock = lock.withLock { monitor.clock }
            clock.volume = next.volume
        }
        let newTransport = next.transport != previous.transport || previous.serial < 0
        if newTransport {
            stopClock()
            settleTimer?.cancel()
            settleTimer = nil
            retireJobs()
            if next.mode.rate != 0 {
                preview?.task.cancel()
                shown = nil
                lastDue = nil
                lastPrediction = nil
                dropStreak = 0
                smoothStreak = 0
                playbackHead = next.frameRate.frameIndex(at: next.time)
                refreshStarted = true
                refresh.start { [weak self] timestamp in self?.queueTick(timestamp) }
                fillWindow(around: playbackHead, preroll: true)
            } else {
                scrubStage = next.mode == .seek(.scrub) ? .scrub : .exact
                if scrubStage == .scrub { scheduleSettle() }
                if scrubStage == .exact || previewAccess == .exact { preview?.task.cancel() }
            }
            publishTime(next.time)
        }
        if next.mode.rate != 0 {
            if next.bounds != previous.bounds || next.frameRate != previous.frameRate {
                lastPrediction = nil
                lastDue = nil
            }
            if next.content != previous.content || next.quality != previous.quality || next.bounds != previous.bounds {
                // A changed edit is compared with the jobs and frames already in the current window.
                fillWindow(around: next.frameRate.frameIndex(at: reportedTime), force: true)
            }
        } else {
            if newTransport || next.content != previous.content || next.quality != previous.quality {
                requestPreview()
            }
        }
        if next.mode.rate != previous.mode.rate || (newTransport && next.mode.rate != 0) {
            for observer in lock.withLock({ Array(stateObservers.values) }) { observer() }
        }
    }

    private func queueTick(_ timestamp: CFTimeInterval?) {
        let enqueue = lock.withLock {
            if !tickQueued || timestamp != nil { tickTimestamp = timestamp }
            if tickQueued { return false }
            tickQueued = true
            return true
        }
        if enqueue {
            worker.async { [weak self] in
                guard let self else { return }
                let timestamp = self.lock.withLock {
                    self.tickQueued = false
                    return self.tickTimestamp
                }
                self.reconcile()
                self.tick(displayLead: DisplayRefresh.timeUntilDisplay(timestamp))
            }
        }
    }

    private func stopClock() {
        if refreshStarted { refresh.stop() }
        if clockStarted { lock.withLock { monitor.clock }.stop() }
        refreshStarted = false
        clockStarted = false
    }

    private func startClock(at time: MediaTime) -> Bool {
        do {
            try lock.withLock { monitor.clock }.start(at: time, rate: applied.mode.rate)
            clockStarted = true
            return true
        } catch {
            report(error as? KinemaError ?? KinemaError("Couldn't start playback: \(error.localizedDescription)"))
            stop(at: time)
            return false
        }
    }

    private func tick(displayLead: MediaTime) {
        let started = ContinuousClock.now
        let speed = applied.mode.rate
        guard speed != 0 else { return }
        let bounds = applied.bounds
        let frameRate = applied.frameRate
        guard !bounds.isEmpty else { stop(at: .zero); return }
        let clock = lock.withLock { monitor.clock }
        var now: MediaTime
        if !clockStarted {
            // A seek can return a cached first picture while the decoder is
            // still walking a long GOP. Start sound only once the first three
            // results (or the rest of a short range) are contiguous. Failed
            // renders are results too, so an offline clip cannot stall preroll.
            guard !window.isEmpty, window.prefix(3).allSatisfy({ ready[$0.index] != nil }) else { return }
            now = min(max(applied.time, bounds.start), bounds.end - MediaTime(ticks: 1))
            guard startClock(at: now) else { return }
        } else {
            // End and loop against sound itself. Presentation predicts the upcoming display timestamp.
            let audible = clock.currentTime
            now = audible + displayLead.scaled(by: speed)
            let wrapped = speed > 0 ? audible >= bounds.end : audible < bounds.start
            if wrapped {
                let first = frameRate.floor(bounds.start)
                let last = frameRate.floor(bounds.end - MediaTime(ticks: 1))
                if let lastDue {
                    let terminal = frameRate.frameIndex(at: speed > 0 ? last : first)
                    let skipped = abs(terminal - lastDue.index) + (lastDue.delivered ? 0 : 1)
                    if skipped > 0 { recordDrops(skipped) }
                }
                if !applied.loops {
                    stop(at: speed > 0 ? last : first)
                    return
                }
                let period = bounds.duration.ticks
                let remainder = (audible - bounds.start).ticks % period
                now = bounds.start + MediaTime(ticks: remainder < 0 ? remainder + period : remainder)
                guard startClock(at: now) else { return }
                lastDue = nil
                lastPrediction = nil
            } else {
                now = min(max(now, bounds.start), bounds.end - MediaTime(ticks: 1))
            }
        }
        // A refresh that arrived late can have an older prediction than the one already delivered.
        if let lastPrediction, speed > 0 ? now < lastPrediction : now > lastPrediction { return }
        lastPrediction = now
        let index = frameRate.frameIndex(at: now)
        let delta = lastDue.map { abs(index - $0.index) } ?? 0
        if delta > 0 {
            let skipped = (lastDue?.delivered == true ? 0 : 1) + max(delta - 1, 0)
            if skipped > 0 { recordDrops(skipped) }
            updateAdaptiveQuality(missed: skipped > 0)
            lastDue = nil
        }
        fillWindow(around: index, preroll: delta > 6)
        let time = frameRate.time(ofFrame: index)
        let scheduling = started.duration(to: .now)
        publishTime(time)
        if let item = ready[index], let frame = item.value.frame {
            let changed = shown != item.key
            if changed, publishFrame(frame) {
                shown = item.key
                shownExact = item.value.exact
            }
            let delivered = shown == item.key
            if lastDue == nil || changed {
                publishStats(time: time, clock: now, scheduling: scheduling, result: item.value)
            }
            lastDue = (index, delivered)
        } else if lastDue == nil {
            lastDue = (index, false)
            publishStats(time: time, clock: now, scheduling: scheduling, result: Rendered())
        }
    }

    private func stop(at time: MediaTime) {
        let accepted = lock.withLock {
            guard intent.serial == applied.serial else { return false }
            intent.time = time
            intent.aroundRange = nil
            intent.mode = .paused
            intent.transport &+= 1
            intent.serial &+= 1
            return true
        }
        if accepted { reconcile() }
    }

    private func recordDrops(_ count: Int) {
        lock.withLock {
            guard intent.transport == applied.transport else { return }
            intent.dropped += count
            applied.dropped = intent.dropped
        }
    }

    private func updateAdaptiveQuality(missed: Bool) {
        guard applied.adaptive, abs(applied.mode.rate) <= 1 else { return }
        dropStreak = missed ? dropStreak + 1 : 0
        smoothStreak = missed ? 0 : smoothStreak + 1
        let levels: [PlaybackQuality] = [.full, .half, .quarter]
        guard let level = levels.firstIndex(of: applied.quality) else { return }
        let target = dropStreak >= 3 ? min(level + 1, 2) : smoothStreak >= 90 ? max(level - 1, 0) : level
        guard target != level else { return }
        let updated = lock.withLock {
            guard intent.serial == applied.serial else { return false }
            intent.quality = levels[target]
            return true
        }
        if updated {
            applied.quality = levels[target]
            dropStreak = 0
            smoothStreak = 0
            window.removeAll()
        }
    }

    private static func request(_ timeline: Timeline, _ project: Project, time: MediaTime,
                                scale: Double, originalsOnly: Bool = false) -> FramePipeline.Request {
        FramePipeline.Request(FrameComposition(timeline: timeline, project: project, time: time),
                              project: project, options: RenderOptions(scale: scale), originalsOnly: originalsOnly)
    }

    private func fillWindow(around index: Int, force: Bool = false, preroll: Bool = false) {
        guard let timeline = applied.timeline, !applied.bounds.isEmpty else { retireJobs(); return }
        if !force, !window.isEmpty, index == playbackHead { scheduleJobs(); return }
        playbackHead = index
        let bounds = applied.bounds
        let rate = applied.mode.rate
        let first = timeline.frameRate.frameIndex(at: bounds.start)
        let last = timeline.frameRate.frameIndex(at: bounds.end - MediaTime(ticks: 1))
        let direction = rate > 0 ? 1 : -1
        var keys = Dictionary(uniqueKeysWithValues: window.map { ($0.index, $0.key) })
        if force { keys.removeAll() }
        window.removeAll(keepingCapacity: true)
        var used = Set<Int>()
        let span = last - first + 1
        let head = min(max(index, first), last)
        for offset in 0..<min(8, span) {
            var candidate = head + offset * direction
            if candidate < first || candidate > last {
                guard applied.loops else { break }
                candidate = candidate < first ? candidate + span : candidate - span
            }
            used.insert(candidate)
            let time = timeline.frameRate.time(ofFrame: candidate)
            let key = keys[candidate] ?? frameProject.request(timeline, time: time, options: .init(scale: applied.quality.rawValue))
            window.append((candidate, key))
            if ready[candidate]?.key != key { ready[candidate] = nil }
            if let job = jobs[candidate], job.key != key { retire(job, at: candidate) }
        }
        for old in Array(ready.keys) where !used.contains(old) { ready[old] = nil }
        for (old, job) in jobs where !used.contains(old) { retire(job, at: old) }
        if preroll, let key = window.first?.key, ready[head] == nil {
            pipeline.preroll(key, rate: rate)
        }
        scheduleJobs()
    }

    private func scheduleJobs() {
        for (index, key) in window where ready[index] == nil && jobs[index] == nil {
            if let frame = cache.frame(for: key) {
                ready[index] = (key, Rendered(frame: frame, exact: true))
            } else {
                guard jobs.count + retired.count < 6 else { break }
                nextJob &+= 1
                let id = nextJob
                let task = render(key, access: .playback(rate: applied.mode.rate)) { [weak self] result in
                    self?.playbackFinished(index: index, id: id, key: key, result: result)
                }
                jobs[index] = Job(id: id, key: key, task: task)
            }
        }
    }

    private func retire(_ job: Job, at index: Int) {
        job.task.cancel()
        retired[job.id] = job.task
        jobs[index] = nil
    }

    private func retireJobs() {
        for (index, job) in jobs { retire(job, at: index) }
        ready.removeAll()
        window.removeAll()
    }

    private func playbackFinished(index: Int, id: Int, key: FramePipeline.Request, result: Rendered?) {
        reconcile()
        if jobs[index]?.id == id {
            jobs[index] = nil
            if let result {
                accept(result, key: key)
                ready[index] = (key, result)
            }
        }
        retired[id] = nil
        scheduleJobs()
    }

    private func scheduleSettle() {
        let generation = applied.transport
        let timer = DispatchSource.makeTimerSource(queue: worker)
        // Keep coalescing consecutive pointer events while leaving time for a long GOP to settle.
        timer.schedule(deadline: .now() + .milliseconds(45))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.reconcile()
            guard self.applied.transport == generation else { return }
            self.settleTimer?.cancel()
            self.settleTimer = nil
            self.scrubStage = .exact
            self.requestPreview()
        }
        settleTimer = timer
        timer.resume()
    }

    private func requestPreview() {
        guard applied.mode.rate == 0 else { return }
        guard let timeline = applied.timeline else { shown = nil; return }
        let access = scrubStage
        let time = applied.time
        let scale = access == .scrub ? applied.quality.rawValue : 1
        let options = RenderOptions(scale: scale)
        let key = frameProject.request(timeline, time: time, options: options)
        guard shown != key || !shownExact else { return }
        if let frame = cache.frame(for: key) {
            if publishFrame(frame) {
                shown = key
                shownExact = true
            }
            return
        }
        guard preview == nil, previewSerial != applied.serial || access == .exact else { return }
        nextJob &+= 1
        let id = nextJob
        let transport = applied.transport
        previewSerial = applied.serial
        previewAccess = access
        let task = render(key, access: access) { [weak self] result in
            guard let self else { return }
            self.reconcile()
            guard self.preview?.id == id else { return }
            self.preview = nil
            let sameTarget = self.applied.mode.rate == 0 && self.applied.transport == transport &&
                self.applied.timeline.map {
                    self.frameProject.request($0, time: self.applied.time, options: options) == key
                } == true
            // Keep approximate pictures out of the cache and out of the exact-frame identity.
            if sameTarget, let result {
                self.accept(result, key: key)
                if let frame = result.frame, self.publishFrame(frame) {
                    self.shown = key
                    self.shownExact = result.exact
                }
            }
            if !sameTarget || (access == .scrub && self.scrubStage == .exact) { self.requestPreview() }
        }
        preview = Job(id: id, key: key, task: task)
    }

    private func render(_ key: FramePipeline.Request, access: FrameAccess,
                        completion: @escaping @Sendable (Rendered?) -> Void) -> Task<Void, Never> {
        let pipeline = pipeline
        let worker = worker
        let measuring = lock.withLock { !statsObservers.isEmpty }
        return Task.detached(priority: .userInitiated) {
            let start = ContinuousClock.now
            var result = Rendered()
            do {
                let decoded = try await pipeline.decode(key, access: access, strict: false)
                result.decode = decoded.elapsed
                result.failures = decoded.failures
                if decoded.failures.isEmpty {
                    switch access {
                    case .exact: result.exact = true
                    case .playback(let rate): result.exact = abs(rate) <= 1
                    case .scrub: break
                    }
                }
                let compositeStart = ContinuousClock.now
                defer { result.composite = compositeStart.duration(to: .now) }
                if measuring {
                    let timing = Mutex<(Double, Double)?>(nil)
                    result.frame = try await pipeline.composite(decoded) { cpu, gpu in
                        timing.withLock { $0 = (cpu, gpu) }
                    }
                    let sample = timing.withLock { $0 }
                    result.compositeCPU = sample?.0
                    result.compositeGPU = sample?.1
                } else {
                    result.frame = try await pipeline.composite(decoded)
                }
            } catch is CancellationError {
                worker.async { completion(nil) }
                return
            } catch {
                result.error = error as? KinemaError ?? KinemaError("Couldn't render a frame: \(error.localizedDescription)")
            }
            result.total = start.duration(to: .now)
            let finished = Task.isCancelled ? nil : result
            worker.async { completion(finished) }
        }
    }

    private func accept(_ result: Rendered, key: FramePipeline.Request) {
        for (asset, error) in result.failures where errors.insert(asset).inserted { report(error) }
        if let error = result.error {
            if !compositorFailed { report(error) }
            compositorFailed = true
        } else {
            compositorFailed = false
        }
        if result.exact, let frame = result.frame { cache.insert(frame, for: key) }
    }

    private func publishTime(_ time: MediaTime) {
        let handlers = lock.withLock { () -> [@Sendable (MediaTime) -> Void]? in
            guard intent.transport == applied.transport, intent.content == applied.content else { return nil }
            intent.time = time
            return reportedTime == time ? [] : Array(timeObservers.values)
        }
        guard let handlers else { return }
        reportedTime = time
        for handler in handlers { handler(time) }
    }

    private func publishFrame(_ frame: VideoFrame) -> Bool {
        let handlers = lock.withLock { () -> [@Sendable (VideoFrame) -> Void]? in
            guard intent.serial == applied.serial else { return nil }
            return Array(frameObservers.values)
        }
        guard let handlers else { return false }
        for handler in handlers { handler(frame) }
        return true
    }

    private func publishStats(time: MediaTime, clock: MediaTime, scheduling: Duration, result: Rendered) {
        let observers = lock.withLock { Array(statsObservers.values) }
        guard !observers.isEmpty else { return }
        let values = PlaybackStatistics(time: time, decodeTime: result.decode, compositeTime: result.composite,
                                        compositeCPUTime: result.compositeCPU, compositeGPUTime: result.compositeGPU,
                                        totalTime: result.total, schedulingTime: scheduling, queueDepth: ready.count, droppedFrameCount: applied.dropped,
                                        quality: applied.quality, displayClockTime: clock)
        for observer in observers { observer(values) }
    }

    private func report(_ error: KinemaError) {
        for observer in lock.withLock({ Array(errorObservers.values) }) { observer(error) }
    }

    private func updateAudio(_ input: Intent) {
        var monitor = lock.withLock { self.monitor }
        if let settings = input.timeline?.settings,
           settings.audioSampleRate != monitor.mixer.sampleRate || settings.audioChannelCount != monitor.mixer.channelCount {
            let resume = clockStarted ? monitor.clock.currentTime : nil
            if clockStarted { monitor.clock.stop(); clockStarted = false }
            let mixer = AudioMixer(sampleRate: settings.audioSampleRate, channelCount: settings.audioChannelCount)
            monitor = Monitor(mixer: mixer, clock: injectedClock ?? AudioOutput(mixer: mixer, usesDevice: usesAudioDevice))
            var clock = monitor.clock
            clock.volume = input.volume
            lock.withLock { self.monitor = monitor }
            if let resume, applied.mode.rate != 0 && refreshStarted { _ = startClock(at: resume) }
        }
        audio.setTimeline(input.timeline, project: input.project, mixer: monitor.mixer) { [weak self] error in
            guard let self else { return }
            self.worker.async { [weak self] in self?.report(error) }
        }
    }
}
