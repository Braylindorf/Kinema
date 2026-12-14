import AppKit
import Foundation
import KinemaAudio
import KinemaCore
import QuartzCore

protocol PlaybackClock: Sendable {
    var currentTime: MediaTime { get }
    var volume: Double { get set }
    func start(at time: MediaTime, rate: Double) throws
    func stop()
}

extension AudioOutput: PlaybackClock {}

protocol PlaybackRefresh: Sendable {
    /// The callback carries the expected display time on the Core Animation host clock, if known.
    func start(_ tick: @escaping @Sendable (CFTimeInterval?) -> Void)
    func stop()
}

/// Like Spectra's MetalLayerHost, drives a CADisplayLink through the common run loop modes.
/// A screen link works outside a viewer window. Only the small tick signal originates on the main actor.
final class DisplayRefresh: PlaybackRefresh, Sendable {
    private let state: Driver

    init(useDisplayLink: Bool = true) {
        state = Driver(useDisplayLink: useDisplayLink)
    }

    func start(_ tick: @escaping @Sendable (CFTimeInterval?) -> Void) {
        DispatchQueue.main.async { [state] in state.start(tick) }
    }

    func stop() {
        DispatchQueue.main.async { [state] in state.stop() }
    }

    static func timeUntilDisplay(_ timestamp: CFTimeInterval?) -> MediaTime {
        guard let timestamp else { return .zero }
        return MediaTime(seconds: max(0, timestamp - CACurrentMediaTime()))
    }

    @MainActor private final class Driver: NSObject {
        private var link: CADisplayLink?
        private var timer: DispatchSourceTimer?
        private let fallbackInterval = DispatchTimeInterval.nanoseconds(16_666_667)
        private var tick: (@Sendable (CFTimeInterval?) -> Void)?

        private let useDisplayLink: Bool

        nonisolated init(useDisplayLink: Bool) {
            self.useDisplayLink = useDisplayLink
        }

        func start(_ tick: @escaping @Sendable (CFTimeInterval?) -> Void) {
            stop()
            self.tick = tick
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            // The driver belongs to the main actor, the fallback runs on the
            // global queue and must only call the thread-safe tick callback.
            timer.setEventHandler { @Sendable in tick(nil) }
            self.timer = timer
            if useDisplayLink, let screen = NSScreen.main {
                let link = screen.displayLink(target: self, selector: #selector(refresh(_:)))
                self.link = link
                let maximum = Float(screen.maximumFramesPerSecond)
                if maximum > 0 {
                    link.preferredFrameRateRange = CAFrameRateRange(minimum: maximum, maximum: maximum, preferred: maximum)
                }
                link.add(to: .main, forMode: .common)
                deferFallback()
            } else {
                timer.schedule(deadline: .now(), repeating: fallbackInterval, leeway: .milliseconds(1))
            }
            timer.resume()
        }

        // A display link on the main run loop can briefly stop delivering
        // ticks. Keep the audio clock driving ready pictures during that gap.
        // Regular display callbacks postpone this timer without firing it.
        private func deferFallback() {
            timer?.schedule(deadline: .now() + .milliseconds(22), repeating: fallbackInterval,
                            leeway: .milliseconds(1))
        }

        func stop() {
            link?.invalidate()
            link = nil
            timer?.cancel()
            timer = nil
            tick = nil
        }

        @objc private func refresh(_ link: CADisplayLink) {
            deferFallback()
            tick?(link.targetTimestamp)
        }
    }
}
