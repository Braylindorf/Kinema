import CoreAudio
import Synchronization
import KinemaCore

final class MonitorLevel: Sendable { let value = Atomic<Double>(1) }

/// Serial control writer, arbitrary readers. The callback publishes the predicted presentation
/// host time of transport frame zero. A generation-tagged high water mark rejects backwards
/// timestamp jitter without allowing readers of an old transport to advance a new one.
final class PresentationClock: Sendable {
    private let sequence = Atomic<UInt64>(0)
    private let startTicks = Atomic<Int64>(0)
    private let speed = Atomic<Double>(0)
    let running = Atomic<Bool>(false)
    let originNS = Atomic<UInt64>(.max)
    let renderedNS = Atomic<UInt64>(0)
    private let reached = Atomic<UInt128>(0)

    func set(_ time: MediaTime, _ rate: Double, running active: Bool, device: Bool) {
        let writing = sequence.wrappingAdd(1, ordering: .sequentiallyConsistent).newValue
        startTicks.store(time.ticks, ordering: .sequentiallyConsistent)
        speed.store(rate, ordering: .sequentiallyConsistent)
        running.store(active, ordering: .sequentiallyConsistent)
        originNS.store(device ? .max : AudioConvertHostTimeToNanos(mach_absolute_time()), ordering: .sequentiallyConsistent)
        renderedNS.store(device ? 0 : .max, ordering: .sequentiallyConsistent)
        reached.store(UInt128(writing + 1) << 64, ordering: .sequentiallyConsistent)
        sequence.store(writing + 1, ordering: .sequentiallyConsistent)
    }

    func time() -> MediaTime { time(atNanoseconds: AudioConvertHostTimeToNanos(mach_absolute_time())) }

    func time(atNanoseconds now: UInt64) -> MediaTime {
        while true {
            let seq = sequence.load(ordering: .sequentiallyConsistent)
            if !seq.isMultiple(of: 2) { continue }
            let base = startTicks.load(ordering: .sequentiallyConsistent)
            let rate = speed.load(ordering: .sequentiallyConsistent)
            let origin = originNS.load(ordering: .acquiring)
            let elapsed = min(renderedNS.load(ordering: .acquiring), now >= origin ? now - origin : 0)
            let mark = (UInt128(seq) << 64) | UInt128(elapsed)
            let latest = reached.max(mark, ordering: .sequentiallyConsistent).newValue
            if seq == sequence.load(ordering: .sequentiallyConsistent) {
                return MediaTime(ticks: base) + MediaTime(seconds: Double(UInt64(truncatingIfNeeded: latest)) * 1e-9 * rate)
            }
        }
    }
}
