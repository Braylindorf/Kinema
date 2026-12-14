import Accelerate
import Synchronization

final class Planes {
    static let quantum = 256
    let channels: Int, capacity: Int
    let pointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    let samples: UnsafeMutablePointer<Float>
    init(_ channels: Int, capacity: Int = quantum) {
        self.channels = channels
        self.capacity = capacity
        samples = .allocate(capacity: max(1, channels * capacity))
        samples.initialize(repeating: 0, count: channels * capacity)
        pointers = .allocate(capacity: max(1, channels))
        for c in 0..<channels { (pointers + c).initialize(to: samples + c * capacity) }
    }
    subscript(_ c: Int) -> UnsafeMutablePointer<Float> { pointers[c] }
    var buffers: UnsafeBufferPointer<UnsafeMutablePointer<Float>> { .init(start: pointers, count: channels) }
    func clear(_ count: Int) {
        for c in 0..<channels { vDSP_vclr(pointers[c], 1, vDSP_Length(count)) }
    }
    deinit { samples.deallocate(); pointers.deallocate() }
}

final class PeakBank: Sendable {
    final class Meter: Sendable { let bits = Atomic<UInt32>(0) }
    let meters: [Meter]
    init(_ count: Int) { meters = (0..<count).map { _ in Meter() } }
    func observe(_ plane: UnsafePointer<Float>, _ count: Int, _ c: Int) {
        var peak: Float = 0
        vDSP_maxmgv(plane, 1, &peak, vDSP_Length(count))
        meters[c].bits.max(peak.bitPattern, ordering: .relaxed)
    }
    func take() -> [Float] { meters.map { Float(bitPattern: $0.bits.exchange(0, ordering: .relaxed)) } }
}
