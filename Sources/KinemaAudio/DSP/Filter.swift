// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation

struct Biquad: Equatable {
    var b0: Double = 1
    var b1: Double = 0
    var b2: Double = 0
    var a1: Double = 0
    var a2: Double = 0

    static let identity = Biquad()

    enum Shape { case bell, lowShelf, highShelf, notch, lowPass, highPass, bandPass, allPass }

    /// Bilinear-transform sections from the W3C Audio EQ Cookbook. For shelves, Q controls
    /// the damping of the squared characteristic, including a resonant shelf when Q > 1/√2.
    static func design(_ shape: Shape, rate: Double, hz: Double, q: Double, gain: Double = 0) -> Self {
        let angle = 2 * Double.pi * bounded(hz, 0.01...(rate * 0.499)) / rate
        let cosine = cos(angle)
        let alpha = sin(angle) / (2 * q)
        let a = linearGain(gain / 2)
        let low = sin(angle / 2)
        let high = cos(angle / 2)
        switch shape {
        case .bell:
            guard gain != 0 else { return .identity }
            return Self.normalized(1 + alpha * a, -2 * cosine, 1 - alpha * a,
                                   1 + alpha / a, -2 * cosine, 1 - alpha / a)
        case .lowShelf, .highShelf:
            guard gain != 0 else { return .identity }
            let sign: Double = shape == .lowShelf ? 1 : -1
            let plus = a + 1
            let minus = a - 1
            let beta = 2 * sqrt(a) * alpha
            return Self.normalized(a * (plus - sign * minus * cosine + beta),
                                   sign * 2 * a * (minus - sign * plus * cosine),
                                   a * (plus - sign * minus * cosine - beta),
                                   plus + sign * minus * cosine + beta,
                                   -sign * 2 * (minus + sign * plus * cosine),
                                   plus + sign * minus * cosine - beta)
        case .lowPass:
            return Self.normalized(low * low, 2 * low * low, low * low, 1 + alpha, -2 * cosine, 1 - alpha)
        case .highPass:
            return Self.normalized(high * high, -2 * high * high, high * high, 1 + alpha, -2 * cosine, 1 - alpha)
        case .notch:
            return Self.normalized(1, -2 * cosine, 1, 1 + alpha, -2 * cosine, 1 - alpha)
        case .bandPass:
            return Self.normalized(alpha, 0, -alpha, 1 + alpha, -2 * cosine, 1 - alpha)
        case .allPass:
            return Self.normalized(1 - alpha, -2 * cosine, 1 + alpha, 1 + alpha, -2 * cosine, 1 - alpha)
        }
    }

    static func normalized(_ b0: Double, _ b1: Double, _ b2: Double,
                           _ a0: Double, _ a1: Double, _ a2: Double) -> Self {
        Self(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    func mixed(dry: Double) -> Self {
        let wet = 1 - dry
        return Self(b0: dry + b0 * wet, b1: dry * a1 + b1 * wet, b2: dry * a2 + b2 * wet, a1: a1, a2: a2)
    }

    func interpolated(to end: Self, at t: Double) -> Self {
        Self(b0: b0 + (end.b0 - b0) * t, b1: b1 + (end.b1 - b1) * t,
             b2: b2 + (end.b2 - b2) * t, a1: a1 + (end.a1 - a1) * t, a2: a2 + (end.a2 - a2) * t)
    }

}

struct BiquadMemory {
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    @inline(__always) mutating func tick(_ input: Double, _ c: Biquad) -> Double {
        let output = flushTiny(c.b0 * input + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2)
        x2 = x1
        x1 = flushTiny(input)
        y2 = y1
        y1 = output
        return output
    }
}

/// A fixed-size cascade. Coefficient ramps traverse the convex region of stable biquad denominators.
final class FilterBank {
    private struct Section {
        var start = Biquad.identity
        var end = Biquad.identity
        var position = 128

        var current: Biquad { position == 128 ? end : start.interpolated(to: end, at: Double(position) / 128) }
    }

    private let capacity: Int
    private let sections: UnsafeMutablePointer<Section>
    private var memory: UnsafeMutablePointer<BiquadMemory>?
    private var channels = 0

    init(_ capacity: Int) {
        self.capacity = capacity
        sections = .allocate(capacity: capacity)
        sections.initialize(repeating: Section(), count: capacity)
    }

    deinit { sections.deallocate(); memory?.deallocate() }

    func prepare(channels: Int) {
        memory?.deallocate()
        self.channels = channels
        memory = .allocate(capacity: max(channels * capacity, 1))
        reset()
    }

    func set(_ index: Int, _ coefficients: Biquad) {
        guard sections[index].end != coefficients else { return }
        sections[index] = Section(start: sections[index].current, end: coefficients, position: 0)
    }

    func reset() {
        memory?.update(repeating: BiquadMemory(), count: channels * capacity)
        for index in 0..<capacity { sections[index].position = 128 }
    }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        guard let memory, frames > 0 else { return }
        for index in 0..<capacity {
            let section = sections[index]
            for channel in 0..<channels {
                let buffer = buffers[channel]
                let state = memory + index * channels + channel
                if section.position == 128, section.end == .identity {
                    state.pointee = BiquadMemory(x1: Double(buffer[frames - 1]),
                                                 x2: frames > 1 ? Double(buffer[frames - 2]) : state.pointee.x1,
                                                 y1: Double(buffer[frames - 1]),
                                                 y2: frames > 1 ? Double(buffer[frames - 2]) : state.pointee.y1)
                    continue
                }
                var history = state.pointee
                let ramp = min(frames, 128 - section.position)
                for sample in 0..<ramp {
                    let t = Double(section.position + sample + 1) / 128
                    let c = section.start.interpolated(to: section.end, at: t)
                    buffer[sample] = Float(history.tick(Double(buffer[sample]), c))
                }
                for sample in ramp..<frames {
                    buffer[sample] = Float(history.tick(Double(buffer[sample]), section.end))
                }
                state.pointee = history
            }
            sections[index].position = min(128, section.position + frames)
        }
    }
}
