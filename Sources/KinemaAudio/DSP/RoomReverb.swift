// Adapted from the BSuite Spectra DSP library.
import KinemaCore
import Foundation

/// Room reflections followed by an eight-line feedback delay network with a Householder mixer.
/// The per-line decay follows Jot and Chaigne, "Digital Delay Networks for Designing Artificial Reverberators" (1991).
final class RoomReverbEffect: AudioEffect {
    static let descriptor = EffectDescriptor(
        id: "audio.reverb", name: "Room Reverb", category: "Reverb", kind: .audio,
        parameters: [
            .init(id: "size", name: "Room Size", unit: "%", range: 0...100, defaultValue: 55),
            .init(id: "decay", name: "Decay", unit: "s", range: 0.15...15, defaultValue: 2.1),
            .init(id: "predelay", name: "Pre-delay", unit: "ms", range: 0...250, defaultValue: 16),
            .init(id: "damping", name: "Damping", unit: "%", range: 0...100, defaultValue: 55),
            .init(id: "diffusion", name: "Diffusion", unit: "%", range: 0...100, defaultValue: 85),
            .init(id: "width", name: "Stereo Width", unit: "%", range: 0...100, defaultValue: 90),
            .init(id: "lowCut", name: "Low Cut", unit: "Hz", range: 20...2000, defaultValue: 80),
            .init(id: "highCut", name: "High Cut", unit: "Hz", range: 500...20_000, defaultValue: 12_000),
            .init(id: "dry", name: "Dry Level", unit: "%", range: 0...100, defaultValue: 100),
            .init(id: "wet", name: "Wet Level", unit: "%", range: 0...100, defaultValue: 28),
        ])

    private let milliseconds: [Double] = [29.3, 32.9, 37.1, 41.1, 43.7, 47.9, 53.3, 59.9]
    private var rate = 48_000.0
    private var channels = 0
    private var rooms: [ReverbRoom] = []
    private var roomSize: Float = 0.55
    private var decay = 2.1
    private var predelay = 16.0
    private var damping: Float = 0.55
    private var diffusion: Float = 0.85
    private var width: Float = 0.9
    private var lowCut = 80.0
    private var highCut = 12_000.0
    private var dry: Float = 1
    private var wet: Float = 0.28
    private var dampingPole: Float = 0
    private var lowPole: Float = 0
    private var highPole: Float = 0
    private var preFrames: Float = 0
    private let delays = FloatScratch(8)
    private let gains = FloatScratch(8)

    init() {}

    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRateForDelay(sampleRate)
        channels = channelCount
        rooms = (0..<(channels + 1) / 2).map { _ in ReverbRoom(rate: rate) }
        coefficients()
    }

    func setParameter(_ id: String, value: Double) {
        switch id {
        case "size": roomSize = percent(value)
        case "decay": decay = bounded(value, 0.15...15)
        case "predelay": predelay = bounded(value, 0...250)
        case "damping": damping = percent(value)
        case "diffusion": diffusion = percent(value)
        case "width": width = percent(value)
        case "lowCut": lowCut = bounded(value, 20...2000)
        case "highCut": highCut = bounded(value, 500...20_000)
        case "dry": dry = percent(value)
        case "wet": wet = percent(value)
        default: return
        }
        coefficients()
    }

    private func coefficients() {
        for index in milliseconds.indices {
            let seconds = milliseconds[index] * Double(0.50 + 0.9 * roomSize) / 1000
            // Each line loses 60dB across a round trip of total duration decay.
            delays[index] = Float(max(1, (seconds * rate).rounded())) + 0.37
            gains[index] = Float(pow(10, -3 * seconds / decay))
        }
        preFrames = Float(predelay * rate / 1000)
        dampingPole = poleCoefficient(hertz: 17_000 * pow(0.035, Double(damping)), sampleRate: rate)
        lowPole = poleCoefficient(hertz: lowCut, sampleRate: rate)
        highPole = poleCoefficient(hertz: highCut, sampleRate: rate)
    }

    func reset() { for room in rooms { room.reset() } }

    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        let samplePerMS = Float(rate * 0.001)
        let earlyScale = samplePerMS * (0.45 + roomSize * 0.85)
        for (index, room) in rooms.enumerated() {
            let left = buffers[index * 2]
            let right = index * 2 + 1 < channels ? buffers[index * 2 + 1] : nil
            for i in 0..<frameCount {
                let a = left[i]
                let b = right?[i] ?? a
                let first = room.filter(a, channel: 0, low: lowPole, high: highPole)
                let second = room.filter(b, channel: 1, low: lowPole, high: highPole)
                let l = preFrames >= 1 ? room.preLeft.read(preFrames) : first
                let r = preFrames >= 1 ? room.preRight.read(preFrames) : second
                room.preLeft.push(first)
                room.preRight.push(second)
                let earlyLeft = room.earlyLeft.read(7.3 * earlyScale) * 0.62
                    + room.earlyRight.read(13.1 * earlyScale) * 0.33 + room.earlyLeft.read(23.9 * earlyScale) * 0.22
                let earlyRight = room.earlyRight.read(9.7 * earlyScale) * 0.62
                    + room.earlyLeft.read(17.7 * earlyScale) * 0.33 + room.earlyRight.read(29.1 * earlyScale) * 0.22
                room.earlyLeft.push(l)
                room.earlyRight.push(r)
                var sum: Float = 0
                var projectionL: Float = 0
                var projectionR: Float = 0
                for line in 0..<8 {
                    let tap = room.tail[line].read(delays[line])
                    let filtered = flushTiny(room.damped[line] + dampingPole * (tap - room.damped[line]))
                    room.damped[line] = filtered
                    sum += filtered
                    projectionL += tap * (line & 1 == 0 ? 1 : -1)
                    projectionR += tap * (line & 2 == 0 ? 1 : -1)
                }
                let mean = sum * 0.25 * diffusion
                for line in 0..<8 {
                    let aSign: Float = line & 1 == 0 ? 1 : -1
                    let bSign: Float = line & 2 == 0 ? 1 : -1
                    let excitation = (l * aSign + r * bSign) * 0.22
                    room.tail[line].push(excitation + (room.damped[line] - mean) * gains[line])
                }
                let wetL = earlyLeft * 0.55 + projectionL * 0.24
                let wetR = earlyRight * 0.55 + projectionR * 0.24
                let mid = (wetL + wetR) * 0.5
                let side = (wetL - wetR) * 0.5 * width
                left[i] = a * dry + (mid + (right == nil ? 0 : side)) * wet
                right?[i] = b * dry + (mid - side) * wet
            }
        }
    }
}

private final class ReverbRoom {
    let preLeft: FractionalDelay
    let preRight: FractionalDelay
    let earlyLeft: FractionalDelay
    let earlyRight: FractionalDelay
    let tail: [FractionalDelay]
    let damped = FloatScratch(8)
    private let lowPass = FloatScratch(2)
    private let highPass = FloatScratch(2)

    init(rate: Double) {
        preLeft = FractionalDelay(maxDelay: Int(rate * 0.25) + 4)
        preRight = FractionalDelay(maxDelay: Int(rate * 0.25) + 4)
        earlyLeft = FractionalDelay(maxDelay: Int(rate * 0.04) + 4)
        earlyRight = FractionalDelay(maxDelay: Int(rate * 0.04) + 4)
        tail = (0..<8).map { _ in FractionalDelay(maxDelay: Int(rate * 0.09) + 4) }
    }

    func filter(_ input: Float, channel: Int, low: Float, high: Float) -> Float {
        let lowBand = flushTiny(highPass[channel] + low * (input - highPass[channel]))
        highPass[channel] = lowBand
        let highBand = flushTiny(lowPass[channel] + high * (input - lowBand - lowPass[channel]))
        lowPass[channel] = highBand
        return highBand
    }

    func reset() {
        preLeft.reset(); preRight.reset(); earlyLeft.reset(); earlyRight.reset()
        for line in tail { line.reset() }
        damped.clear(); lowPass.clear(); highPass.clear()
    }
}
