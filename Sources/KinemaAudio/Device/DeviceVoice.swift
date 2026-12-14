import Accelerate
import AudioToolbox
import Synchronization
import KinemaCore

/// Callback-owned sample position, fractional-delay history, and monitor ramp.
final class DeviceVoice {
    let mixer: AudioMixer, clock: PresentationClock, level: MonitorLevel
    let deviceRate: Double, speed: Double, startFrame: Int64
    let latencyNS: UInt64
    let fadingForSwitch = Atomic<Bool>(false)
    let fadingOut = Atomic<Bool>(false)
    private let native: Planes, staging: Planes
    private let kernel: SampleKernel?
    private var emitted: Int64 = 0
    private var gain: Float = 0
    private let rampStep: Float
    private let step: Double
    private var cacheStart = Int64.min, previousStart = Int64.min
    private var cache: Planes, previous: Planes

    init(_ mixer: AudioMixer, _ clock: PresentationClock, _ level: MonitorLevel,
         rate: Double, speed: Double, start: MediaTime, latency: Double) {
        self.mixer = mixer; self.clock = clock; self.level = level
        deviceRate = rate; self.speed = speed; startFrame = start.sampleIndex(at: mixer.sampleRate)
        latencyNS = UInt64(max(0, latency * 1e9))
        step = speed * mixer.sampleRate / rate
        rampStep = Float(1 / max(1, rate * 0.003))
        native = Planes(mixer.channelCount)
        staging = Planes(mixer.channelCount)
        cache = Planes(mixer.channelCount)
        previous = Planes(mixer.channelCount)
        kernel = abs(speed) <= 2 && speed != 0 && abs(step) != 1 ? SampleKernel(speed: abs(step)) : nil
    }

    func render(_ host: UInt64, _ frames: Int, _ output: UnsafeMutableAudioBufferListPointer) {
        let stop = fadingOut.load(ordering: .acquiring)
        if !stop, host != 0 {
            // HAL's timestamp is for the first frame in this slice, already accounting for its I/O buffer.
            let heard = AudioConvertHostTimeToNanos(host) + latencyNS
            let offset = UInt64(Double(emitted) / deviceRate * 1e9)
            clock.renderedNS.store(UInt64(Double(emitted + Int64(frames)) / deviceRate * 1e9), ordering: .releasing)
            clock.originNS.store(heard > offset ? heard - offset : 0, ordering: .releasing)
        }
        let target = stop || fadingForSwitch.load(ordering: .acquiring) ? 0 : Float(level.value.load(ordering: .relaxed))
        var offset = 0
        while offset < frames {
            let count = min(Planes.quantum, frames - offset)
            if speed == 0 || abs(speed) > 2 { staging.clear(count) }
            else if step == 1 {
                mixer.render(from: startFrame + emitted, frameCount: count, into: staging.buffers)
            } else if step == -1 {
                mixer.renderShuttle(startFrame - emitted - Int64(count - 1), count, staging.buffers)
                for c in 0..<staging.channels { vDSP_vrvrs(staging[c], 1, vDSP_Length(count)) }
            } else if let kernel { convert(count, kernel) }
            for i in 0..<count {
                gain += min(rampStep, max(-rampStep, target - gain))
                for c in 0..<output.count {
                    guard let dest = output[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    var sample: Float = 0
                    if output.count == 1 && staging.channels > 1 { sample = 0.5 * (staging[0][i] + staging[1][i]) }
                    else if c < staging.channels { sample = staging[c][i] }
                    else if staging.channels == 1 && c == 1 { sample = staging[0][i] }
                    dest[offset + i] = sample * gain
                }
            }
            emitted += Int64(count); offset += count
        }
    }

    private func page(_ frame: Int64) -> Planes {
        let start = frame & ~Int64(Planes.quantum - 1)
        if cacheStart == start { return cache }
        if previousStart == start { return previous }
        swap(&cache, &previous)
        previousStart = cacheStart
        cacheStart = start
        mixer.renderShuttle(start, Planes.quantum, cache.buffers)
        return cache
    }

    private func convert(_ n: Int, _ kernel: SampleKernel) {
        kernel.table.withUnsafeBufferPointer { table in
            for i in 0..<n {
                let position = Double(emitted + Int64(i)) * step
                let base = floor(position)
                let first = startFrame + Int64(base) - Int64(kernel.radius)
                let phase = Int(((position - base) * Double(kernel.phases)).rounded())
                var copied = 0
                while copied < kernel.taps {
                    let frame = first + Int64(copied)
                    let offset = Int(frame & Int64(Planes.quantum - 1))
                    let k = min(kernel.taps - copied, Planes.quantum - offset)
                    let data = page(frame)
                    for c in 0..<native.channels { (native[c] + copied).update(from: data[c] + offset, count: k) }
                    copied += k
                }
                for c in 0..<native.channels {
                    vDSP_dotpr(native[c], 1, table.baseAddress! + phase * kernel.taps, 1, staging[c] + i, vDSP_Length(kernel.taps))
                }
            }
        }
    }
}
