import Foundation
import Synchronization
import KinemaCore

private final class Revision {
    let graph: MixGraph, serial: UInt64
    init(_ graph: MixGraph, _ serial: UInt64) { self.graph = graph; self.serial = serial }
}

/// Multiple publishers serialize only with one another. The render consumer borrows retained
/// revisions, takes the latest mailbox entry, and acknowledges the last revision it has finished.
/// Superseded mailbox entries and acknowledged revisions are destroyed on the publishing thread.
final class MixerState {
    let loudness: LiveLoudness
    let peaks: PeakBank
    private let channels: Int, rampLength: Int
    private let control = NSLock()
    private var owners: [UInt64: Revision] = [:], serial: UInt64 = 0
    private let pending = Atomic<UnsafeRawPointer?>(nil)
    private let retired = Atomic<UInt64>(0)
    private var current: UnsafeRawPointer?, previous: UnsafeRawPointer?
    private var nextFrame: Int64?, remaining = 0
    private var fromHeldSample = false
    private let last: FloatScratch, held: FloatScratch

    init(rate: Double, channels: Int) {
        self.channels = channels
        loudness = LiveLoudness(rate, channels)
        peaks = PeakBank(channels)
        rampLength = max(1, Int(rate * 0.005))
        last = FloatScratch(channels); held = FloatScratch(channels)
    }

    func publish(_ program: AudioProgram) {
        let graph = MixGraph(program, channels: channels)
        control.withLock {
            serial += 1
            let revision = Revision(graph, serial)
            owners[serial] = revision
            let pointer = UnsafeRawPointer(Unmanaged.passUnretained(revision).toOpaque())
            if let displaced = pending.exchange(pointer, ordering: .acquiringAndReleasing) {
                owners.removeValue(forKey: borrow(displaced).serial)
            }
            let done = retired.load(ordering: .acquiring)
            owners = owners.filter { $0.key > done }
        }
    }
    func trackPeaks() -> [UUID: [Float]] {
        control.withLock {
            var result: [UUID: [Float]] = [:]
            for track in owners[serial]?.graph.tracks ?? [] { result[track.plan.id] = track.peaks.take() }
            return result
        }
    }
    func trackMeters() -> [UUID: AudioTrackMeter] {
        control.withLock {
            var result: [UUID: AudioTrackMeter] = [:]
            for track in owners[serial]?.graph.tracks ?? [] { result[track.plan.id] = track.meter }
            return result
        }
    }
    private func borrow(_ ptr: UnsafeRawPointer) -> Revision {
        Unmanaged<Revision>.fromOpaque(ptr).takeUnretainedValue()
    }
    private func finishPrevious() {
        if let previous {
            let serial = borrow(previous).serial
            self.previous = nil
            retired.store(serial, ordering: .releasing)
        }
    }
    func render(_ start: Int64, _ count: Int, _ out: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, fadeSeek: Bool = true) {
        guard count > 0 else { return }
        let seek = nextFrame != nil && start != nextFrame
        if let incoming = pending.exchange(nil, ordering: .acquiringAndReleasing) {
            let interrupted = remaining > 0
            finishPrevious()
            previous = current
            current = incoming
            remaining = nextFrame == nil || (seek && fadeSeek) ? 0 : rampLength
            fromHeldSample = (interrupted || previous == nil) && remaining > 0
            if fromHeldSample { held.pointer.update(from: last.pointer, count: channels) }
            if remaining == 0 || fromHeldSample { finishPrevious() }
        }
        if seek { loudness.reset() }
        if seek && fadeSeek {
            finishPrevious()
            remaining = rampLength
            fromHeldSample = true
            held.clear()
        }
        nextFrame = start + Int64(count)
        var offset = 0
        while offset < count {
            let n = min(Planes.quantum, count - offset)
            let fade = min(n, remaining)
            mixQuantum(start + Int64(offset), n, fade, out, offset)
            loudness.observe(out, offset: offset, count: n)
            remaining -= fade
            if remaining == 0 { finishPrevious() }
            offset += n
        }
    }

    // End all strong borrows before acknowledging retirement. A publisher may be waiting
    // to destroy the entire graph as soon as it sees that acknowledgement.
    @inline(never)
    private func mixQuantum(_ f: Int64, _ n: Int, _ fade: Int,
                            _ out: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, _ offset: Int) {
        let graph = current.map { borrow($0).graph }
        graph?.render(f, n)
        let old = previous.map { borrow($0).graph }
        if fade > 0 { old?.render(f, fade) }
        for c in 0..<out.count {
            let dest = out[c] + offset
            guard c < channels, let graph else { dest.update(repeating: 0, count: n); continue }
            dest.update(from: graph.output[c], count: n)
            for i in 0..<fade {
                let a = Float(rampLength - remaining + i) / Float(rampLength)
                let b = fromHeldSample ? held[c] : old?.output[c][i] ?? 0
                dest[i] = b + a * (dest[i] - b)
            }
            last[c] = dest[n - 1]
            peaks.observe(dest, n, c)
        }
    }
}
