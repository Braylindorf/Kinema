import Accelerate
import KinemaCore

/// Each graph has exactly one rendering owner. A mixer prepares a fresh graph even when given
/// the same value snapshot as another mixer, so export and playback never share filter history.
final class MixGraph {
    let tracks: [TrackVoice]
    let output: Planes
    private let bus: Planes, clip: Planes
    private let reader = FloatScratch(Planes.quantum + 64)
    private let extra = FloatScratch(Planes.quantum)
    private var next: Int64?, generation: UInt64 = 0
    init(_ program: AudioProgram, channels: Int) {
        output = Planes(channels)
        bus = Planes(channels)
        clip = Planes(channels)
        var kernels: [Double: SampleKernel] = [:]
        tracks = program.tracks.map { TrackVoice($0, rate: program.sampleRate, channels: channels, kernels: &kernels) }
    }
    func render(_ frame: Int64, _ count: Int) {
        if next != frame {
            generation &+= 1
            for track in tracks { for level in track.meter.levels { level.reset() } }
        }
        next = frame + Int64(count)
        output.clear(count)
        for track in tracks {
            track.render(frame, count, bus, clip, reader, extra, generation: generation)
            for c in 0..<output.channels {
                track.peaks.observe(bus[c], count, c)
                track.meter.levels[c].observe(bus[c], count)
                vDSP_vadd(output[c], 1, bus[c], 1, output[c], 1, vDSP_Length(count))
            }
        }
    }
}

/// Feeds a chain its future input for lookahead effects. Seek pre-roll is bounded by the chain
/// latency. Per-clip histories reset lazily when the clip next becomes audible.
final class Chain {
    let rack: EffectRack
    private var next: Int64?, owner: Int = -1, lastGeneration: UInt64 = 0
    init(_ effects: [EffectInstance], _ rate: Double, _ channels: Int) {
        rack = EffectRack(effects, rate: rate, channels: channels)
    }
    func render(_ frame: Int64, _ count: Int, _ planes: Planes, owner: Int = 0, generation: UInt64, input: (Int64, Int) -> Void) {
        if next != frame || owner != self.owner || generation != lastGeneration {
            self.owner = owner
            lastGeneration = generation
            if next != nil { rack.reset() }
            var warm = 0
            while warm < rack.latency {
                let n = min(Planes.quantum, rack.latency - warm)
                input(frame + Int64(warm), n)
                rack.process(planes, n)
                warm += n
            }
        }
        input(frame + Int64(rack.latency), count)
        rack.process(planes, count)
        next = frame + Int64(count)
    }
}

/// Clip IDs do not affect DSP. Non-overlapping clips with identical settings can use the
/// same prepared delay lines and FFT storage. The owner change clears their histories.
private struct InsertKey: Hashable {
    let type: String
    let parameters: [String: AnimatedValue]
}

final class TrackVoice {
    let plan: TrackPlan, peaks: PeakBank
    let meter: AudioTrackMeter
    let voices: [ClipVoice]
    let chain: Chain
    init(_ plan: TrackPlan, rate: Double, channels: Int, kernels: inout [Double: SampleKernel]) {
        self.plan = plan
        peaks = PeakBank(channels)
        meter = AudioTrackMeter(channels: channels)
        chain = Chain(plan.effects, rate, channels)
        var slots: [[InsertKey]: [(end: Int64, chain: Chain)]] = [:]
        voices = plan.items.enumerated().map { index, item in
            let key = item.effects.filter(\.isEnabled).map { InsertKey(type: $0.typeID, parameters: $0.params) }
            let chain: Chain
            if let slot = slots[key]?.firstIndex(where: { $0.end <= item.first }),
               let available = slots[key]?[slot].chain {
                chain = available
                slots[key]?[slot].end = item.end
            } else {
                chain = Chain(item.effects, rate, channels)
                slots[key, default: []].append((item.end, chain))
            }
            return ClipVoice(item, index, chain, channels, kernels: &kernels)
        }
    }
    func render(_ frame: Int64, _ count: Int, _ bus: Planes, _ scratch: Planes, _ reader: FloatScratch, _ extra: FloatScratch, generation: UInt64) {
        chain.render(frame, count, bus, generation: generation) { first, n in
            bus.clear(n)
            var lo = 0, hi = voices.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if plan.ends[mid] <= first { lo = mid + 1 } else { hi = mid }
            }
            let end = first + Int64(n)
            while lo < voices.count {
                let voice = voices[lo]
                if voice.plan.first >= end { break }
                let begin = max(first, voice.plan.first), stop = min(end, voice.plan.end)
                if begin < stop { voice.add(begin, Int(stop - begin), bus, Int(begin - first), scratch, reader, extra, generation: generation) }
                lo += 1
            }
        }
        for c in 0..<bus.channels {
            var g = plan.gain * balance(c, bus.channels, plan.pan, mono: false)
            if g != 1 { vDSP_vsmul(bus[c], 1, &g, bus[c], 1, vDSP_Length(count)) }
        }
    }
}

private func balance(_ c: Int, _ count: Int, _ pan: Float, mono: Bool) -> Float {
    guard count > 1, c < 2 else { return 1 }
    if mono {
        if pan <= -1 { return c == 0 ? 1 : 0 }
        if pan >= 1 { return c == 0 ? 0 : 1 }
        return sinf((1 + (c == 0 ? -pan : pan)) * (.pi / 4))
    }
    return min(1, 1 + (c == 0 ? -pan : pan))
}

/// Tabulated Kaiser-windowed sinc; the cutoff follows the lower Nyquist rate during varispeed.
final class SampleKernel {
    let radius = 16, phases = 256
    let taps: Int, table: [Float]
    init(speed: Double) {
        let k = SincPhases(radius: radius, phases: phases, cutoff: 0.5 / max(1, speed), beta: 7.5)
        taps = k.taps
        table = k.coefficients.map(Float.init)
    }
}

/// A nested sequence is rendered on demand. Adjacent planes share a rendered input window.
final class NestedReader: AudioSampleSource, @unchecked Sendable {
    let graph: MixGraph
    let sampleRate: Double, frameCount: Int64, channelCount: Int
    private var cached: Planes, prior: Planes
    private var first = Int64.min, previous = Int64.min
    init(_ program: AudioProgram, _ channels: Int) {
        graph = MixGraph(program, channels: channels)
        sampleRate = program.sampleRate; frameCount = program.frameCount; channelCount = channels
        cached = Planes(channels)
        prior = Planes(channels)
    }
    func read(channel: Int, from frame: Int64, count: Int, into destination: UnsafeMutablePointer<Float>) {
        destination.update(repeating: 0, count: count)
        let end = min(frameCount, frame + Int64(count))
        var position = max(0, frame)
        while position < end {
            let page = position & ~Int64(Planes.quantum - 1)
            if page != previous && page != first {
                swap(&prior, &cached)
                previous = first
                first = page
                graph.render(page, Planes.quantum)
                for c in 0..<channelCount {
                    cached[c].update(from: graph.output[c], count: Planes.quantum)
                }
            }
            let offset = Int(position - page)
            let n = min(Planes.quantum - offset, Int(end - position))
            let buffer = page == first ? cached : prior
            (destination + Int(position - frame)).update(from: buffer[channel] + offset, count: n)
            position += Int64(n)
        }
    }

}

final class ClipVoice {
    let plan: ItemPlan, source: any AudioSampleSource, chain: Chain
    let kernel: SampleKernel?
    let index: Int
    let staticGain: Float
    let sides: [Float]
    init(_ p: ItemPlan, _ index: Int, _ chain: Chain, _ channels: Int, kernels: inout [Double: SampleKernel]) {
        plan = p
        switch p.input {
        case let .asset(asset): source = asset
        case let .nested(program, count): source = NestedReader(program, count)
        }
        let speed = abs(p.step)
        if speed == 1 { kernel = nil }
        else {
            let k = kernels[speed] ?? SampleKernel(speed: speed)
            kernels[speed] = k
            kernel = k
        }
        self.chain = chain
        self.index = index
        staticGain = Float(Decibels.toLinear(p.gain.base))
        let mono = source.channelCount == 1
        sides = (0..<channels).map { balance($0, channels, Float(bounded(p.pan.base, -1...1)), mono: mono) }
    }

    func add(_ frame: Int64, _ count: Int, _ bus: Planes, _ offset: Int, _ clip: Planes, _ reader: FloatScratch, _ extra: FloatScratch, generation: UInt64) {
        chain.render(frame, count, clip, owner: index, generation: generation) { first, n in
            let available = Int(min(Int64(n), max(0, plan.end - first)))
            clip.clear(n)
            guard available > 0 else { return }
            let inputs = source.channelCount
            for c in 0..<min(clip.channels, inputs) { read(c, first, available, clip[c], reader) }
            if inputs == 1, clip.channels >= 2 {
                clip[1].update(from: clip[0], count: available)
            } else if clip.channels == 1, inputs > 1 {
                read(1, first, available, extra.pointer, reader)
                vDSP_vadd(clip[0], 1, extra.pointer, 1, clip[0], 1, vDSP_Length(available))
                var half: Float = 0.5
                vDSP_vsmul(clip[0], 1, &half, clip[0], 1, vDSP_Length(available))
            }
            // Conventional quad is L,R,Ls,Rs; 5.0 adds C; 5.1/7.1 place LFE after C.
            // ITU-R BS.775 stereo fold-down: -3 dB for centre and surround, omit LFE.
            if clip.channels <= 2, inputs > 2 {
                for i in 2..<inputs {
                    if inputs >= 6 && i == 3 { continue }
                    read(i, first, available, extra.pointer, reader)
                    let center = i == 2 && inputs != 4
                    let firstSurround = inputs >= 6 ? 4 : inputs == 4 ? 2 : 3
                    let side = (i - firstSurround) & 1
                    var scale: Float = sqrt(0.5)
                    if clip.channels == 1 && !center { scale *= 0.5 }
                    for c in 0..<clip.channels where clip.channels == 1 || center || c == side {
                        vDSP_vsma(extra.pointer, 1, &scale, clip[c], 1, clip[c], 1, vDSP_Length(available))
                    }
                }
            }
        }
        for c in 0..<clip.channels {
            if plan.gain.points.isEmpty && plan.pan.points.isEmpty && plan.fades.isEmpty {
                var g = staticGain * sides[c]
                vDSP_vsma(clip[c], 1, &g, bus[c] + offset, 1, bus[c] + offset, 1, vDSP_Length(count))
            } else {
                for i in 0..<count {
                    let f = frame + Int64(i), s = sourceFrame(f)
                    var g = plan.gain.points.isEmpty ? staticGain : Float(Decibels.toLinear(plan.gain.value(s)))
                    for fade in plan.fades { g *= fade.scale(f) }
                    let side = plan.pan.points.isEmpty ? sides[c] : balance(c, clip.channels, Float(bounded(plan.pan.value(s), -1...1)), mono: source.channelCount == 1)
                    bus[c][offset + i] += clip[c][i] * (g * side)
                }
            }
        }
    }

    private func readSource(_ channel: Int, _ first: Int64, _ count: Int, _ out: UnsafeMutablePointer<Float>) {
        guard let bounds = plan.sourceLimit else {
            source.read(channel: channel, from: first, count: count, into: out)
            return
        }
        let start = max(first, bounds.lowerBound), end = min(first + Int64(count), bounds.upperBound)
        guard start < end else { out.update(repeating: 0, count: count); return }
        let leading = Int(start - first), n = Int(end - start)
        if leading > 0 { out.update(repeating: 0, count: leading) }
        source.read(channel: channel, from: start, count: n, into: out + leading)
        if leading + n < count { (out + leading + n).update(repeating: 0, count: count - leading - n) }
    }

    private func sourceFrame(_ frame: Int64) -> Double {
        Double(plan.sourceOrigin) + Double(frame - plan.origin) * plan.step
    }
    private func read(_ channel: Int, _ frame: Int64, _ count: Int, _ out: UnsafeMutablePointer<Float>, _ scratch: FloatScratch) {
        if plan.step == 1 {
            readSource(channel, plan.sourceOrigin + frame - plan.origin, count, out)
        } else if plan.step == -1 {
            let first = plan.sourceOrigin - (frame - plan.origin) - Int64(count - 1)
            readSource(channel, first, count, out)
            vDSP_vrvrs(out, 1, vDSP_Length(count))
        } else if let kernel {
            // Keep the footprint bounded even for very fast clips. Source reads are contiguous in either direction.
            let room = Double(Planes.quantum - kernel.taps - 1)
            let batch = max(1, Int(min(Double(count), room / abs(plan.step))))
            var offset = 0
            kernel.table.withUnsafeBufferPointer { table in
                while offset < count {
                    let n = min(batch, count - offset)
                    let f = frame + Int64(offset)
                    let a = sourceFrame(f), b = sourceFrame(f + Int64(n - 1))
                    guard abs(a) < Double(Int64.max / 2), abs(b) < Double(Int64.max / 2) else {
                        out.advanced(by: offset).update(repeating: 0, count: n)
                        offset += n
                        continue
                    }
                    let lo = Int64(floor(min(a, b))) - Int64(kernel.radius)
                    let length = Int(Int64(floor(max(a, b))) - lo) + kernel.radius + 1
                    readSource(channel, lo, length, scratch.pointer)
                    for i in 0..<n {
                        let position = sourceFrame(f + Int64(i)), integer = floor(position)
                        let phase = Int(((position - integer) * Double(kernel.phases)).rounded())
                        vDSP_dotpr(scratch.pointer + Int(Int64(integer) - lo) - kernel.radius, 1,
                                   table.baseAddress! + phase * kernel.taps, 1, out + offset + i, vDSP_Length(kernel.taps))
                    }
                    offset += n
                }
            }
        }
    }
}
