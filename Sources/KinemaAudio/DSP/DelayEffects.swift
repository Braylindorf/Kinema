import Foundation
import KinemaCore

protocol DelayMode {
    static var typeID: String { get }
    static var name: String { get }
    static var delay: Double { get }
    static var excursion: Double { get }
}
enum EchoMode: DelayMode {
    static let typeID = "audio.delay", name = "Delay", delay = 250.0, excursion = 0.0
}
enum ChorusMode: DelayMode {
    static let typeID = "audio.chorus", name = "Chorus", delay = 18.0, excursion = 8.0
}
enum FlangerMode: DelayMode {
    static let typeID = "audio.flanger", name = "Flanger", delay = 3.0, excursion = 2.9
}
typealias Echo = DelayEffect<EchoMode>
typealias ChorusEffect = DelayEffect<ChorusMode>
typealias FlangerEffect = DelayEffect<FlangerMode>

final class DelayEffect<Mode: DelayMode>: AudioEffect {
    static var descriptor: EffectDescriptor {
        let timing: ParameterSpec = Mode.excursion == 0 ? .ms("delay", "Delay", 1...2000, Mode.delay) : .hz("rate", "Rate", 0.05...12, 0.45)
        var controls: [ParameterSpec] = [timing, .init(id: "feedback", name: "Feedback", unit: "%", range: -90...90, defaultValue: 30),
                         .init(id: "mix", name: "Wet Mix", unit: "%", range: 0...100, defaultValue: 30)]
        if Mode.excursion > 0 {
            controls.append(.init(id: "depth", name: "Depth", unit: "%", range: 0...100, defaultValue: 100))
        }
        if Mode.typeID == ChorusMode.typeID {
            controls.append(.choice(id: "voices", name: "Voices", options: ["One", "Two", "Three"]))
        }
        return EffectDescriptor(id: Mode.typeID, name: Mode.name, category: "Delay & Modulation", kind: .audio, parameters: controls)
    }
    private var lines: [FractionalDelay] = []
    private var rate = 48_000.0, delay = Mode.delay, frequency = 0.45, phase = 0.0
    private var voices = 1, depth = 1.0
    private let excursion = Mode.excursion
    private var feedback: Float = 0.3, wet: Float = 0.3
    func prepare(sampleRate: Double, channelCount: Int, maxFrames: Int) {
        rate = sampleRate
        let maximum = Mode.excursion == 0 ? 2000 : Mode.delay + Mode.excursion
        lines = (0..<channelCount).map { _ in FractionalDelay(maxDelay: Int(ceil(maximum * rate / 1000)) + 2) }
    }
    func setParameter(_ id: String, value: Double) {
        switch id {
        case "delay": delay = value
        case "rate": frequency = value
        case "voices": voices = 1 + Int(bounded(value, 0...2))
        case "depth": depth = bounded(value / 100, 0...1)
        case "feedback": feedback = Float(value / 100)
        default: wet = Float(value / 100)
        }
    }
    func reset() {
        phase = 0
        for line in lines { line.reset() }
    }
    func process(_ buffers: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        for i in 0..<frameCount {
            for c in lines.indices {
                var echo: Float = 0
                for voice in 0..<voices {
                    let position = phase + Double(c % 2) * 0.25 + Double(voice) / Double(voices)
                    let offset = excursion == 0 ? 0 : excursion * depth * sin(2 * .pi * position)
                    echo += lines[c].read(Float((delay + offset) * rate / 1000))
                }
                echo /= Float(voices)
                let dry = buffers[c][i]
                lines[c].push(dry + echo * feedback)
                buffers[c][i] = dry + wet * (echo - dry)
            }
            phase += frequency / rate
            if phase >= 1 { phase -= 1 }
        }
    }
}
