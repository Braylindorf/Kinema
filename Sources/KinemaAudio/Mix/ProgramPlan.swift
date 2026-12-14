import Foundation
import KinemaCore

enum ClipInput: Sendable {
    case asset(any AudioSampleSource)
    case nested(AudioProgram, Int)
    var rate: Double {
        switch self {
        case let .asset(source): source.sampleRate
        case let .nested(program, _): program.sampleRate
        }
    }
}

struct Envelope: Sendable {
    struct Point: Sendable { let frame: Double, value: Double, curve: Interpolation }
    let base: Double
    let points: [Point]
    init(_ value: AnimatedValue, rate: Double) {
        base = value.base.number ?? 0
        points = value.keyframes.compactMap { k in
            k.value.number.map { Point(frame: k.time.seconds * rate, value: $0, curve: k.interpolation) }
        }
    }
    func value(_ frame: Double) -> Double {
        guard let first = points.first else { return base }
        guard frame >= first.frame else { return first.value }
        var lo = 0, hi = points.count
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if points[mid].frame <= frame { lo = mid } else { hi = mid }
        }
        let left = points[lo]
        guard hi < points.count else { return left.value }
        let right = points[hi]
        let fraction = (frame - left.frame) / (right.frame - left.frame)
        return left.value + (right.value - left.value) * (left.curve.progress(fraction) ?? 0)
    }
}

struct Fade: Sendable {
    enum Shape { case gain, power, exponential }
    let start: Int64, end: Int64, incoming: Bool, shape: Shape
    init(_ start: Int64, _ end: Int64, _ incoming: Bool, _ shape: Shape) {
        self.start = start; self.end = end; self.incoming = incoming; self.shape = shape
    }
    func scale(_ frame: Int64) -> Float {
        if frame >= end { return incoming ? 1 : 0 }
        if frame <= start { return incoming ? 0 : 1 }
        let x = Float(incoming ? frame - start : end - frame) / Float(end - start)
        switch shape {
        case .gain: return x
        case .power: return sinf(x * .pi / 2)
        case .exponential: return expm1f(5 * x) / expm1f(5)
        }
    }
}

struct ItemPlan: Sendable {
    let origin: Int64, first: Int64, end: Int64, sourceOrigin: Int64
    let sourceLimit: Range<Int64>?
    let step: Double, gain: Envelope, pan: Envelope, fades: [Fade]
    let input: ClipInput, effects: [EffectInstance]
}

struct TrackPlan: Sendable {
    let id: UUID, gain: Float, pan: Float, effects: [EffectInstance]
    let items: [ItemPlan]
    /// Prefix maximum ends support binary lookup even with overlapping transition handles.
    let ends: [Int64]
    init(_ track: Track, rate: Double, input: (Clip) -> ClipInput?) {
        id = track.id
        gain = Float(Decibels.toLinear(track.volume))
        pan = Float(bounded(track.pan, -1...1))
        effects = track.effects
        var cuts: [MediaTime: ClipTransition] = [:]
        for t in track.transitions where t.range.duration > .zero { cuts[t.cut] = t }
        items = track.clips.compactMap { clip -> ItemPlan? in
            guard clip.isEnabled, clip.frameHold == nil, clip.speed.isFinite, clip.speed > 0, let source = input(clip),
                  source.rate.isFinite, (1...768_000).contains(source.rate) else { return nil }
            let start = clip.start.sampleIndex(at: rate), stop = clip.end.sampleIndex(at: rate)
            var first = start, end = stop
            var fades: [Fade] = []
            for incoming in [true, false] {
                if let t = cuts[incoming ? clip.start : clip.end] {
                    let shape: Fade.Shape
                    switch t.typeID {
                    case BuiltIn.constantPowerCrossfade: shape = .power
                    case "audio.constantGain": shape = .gain
                    case "audio.exponential": shape = .exponential
                    default: continue
                    }
                    let a = t.range.start.sampleIndex(at: rate), b = t.range.end.sampleIndex(at: rate)
                    fades.append(Fade(a, b, incoming, shape))
                    if incoming { first = min(first, a) } else { end = max(end, b) }
                }
            }
            let up = clip.fadeIn.sampleIndex(at: rate), down = clip.fadeOut.sampleIndex(at: rate)
            if up > 0 { fades.append(Fade(start, min(stop, start + up), true, .power)) }
            if down > 0 { fades.append(Fade(max(start, stop - down), stop, false, .power)) }
            guard first < end else { return nil }
            return ItemPlan(origin: start, first: first, end: end, sourceOrigin: clip.sourceStart.sampleIndex(at: source.rate),
                sourceLimit: clip.sourceLimit.map { $0.start.sampleIndex(at: source.rate)..<$0.end.sampleIndex(at: source.rate) },
                step: clip.speed * (clip.isReversed ? -1 : 1) * source.rate / rate,
                gain: Envelope(clip.volume, rate: source.rate), pan: Envelope(clip.pan, rate: source.rate),
                fades: fades, input: source, effects: clip.effects)
        }.sorted { $0.first < $1.first }
        var latest = Int64.min
        ends = items.map { latest = max(latest, $0.end); return latest }
    }
}
