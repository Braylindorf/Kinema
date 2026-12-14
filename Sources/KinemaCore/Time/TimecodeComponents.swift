// OWNER: W1 (Core)
import Foundation

// SMPTE timecode in full (SMPTE ST 12-1): drop-frame and non-drop for every `FrameRate.common` rate,
// source timecode offsets, strict parsing, and film feet+frames.
//
// Drop-frame counting (29.97 and 59.94 only) skips timecode *numbers*, never frames: frame numbers ;00
// and ;01 (;00–;03 at 59.94) are skipped at the start of every minute except minutes 00, 10, 20, 30, 40
// and 50, so the timecode stays within a frame of clock time (3.6 ms a day at 29.97). 23.976 has no
// drop-frame form and counts 24 numbers a second (as do 24, 25, 30, 50, 60 at their own base).
extension Timecode {
    /// A timecode split into its fields.
    public struct Components: Hashable, Sendable, CustomStringConvertible {
        public var isNegative: Bool
        public var hours: Int
        public var minutes: Int
        public var seconds: Int
        public var frames: Int
        public var isDropFrame: Bool

        public init(isNegative: Bool = false, hours: Int, minutes: Int, seconds: Int, frames: Int, isDropFrame: Bool) {
            self.isNegative = isNegative
            self.hours = hours
            self.minutes = minutes
            self.seconds = seconds
            self.frames = frames
            self.isDropFrame = isDropFrame
        }

        /// `HH:MM:SS:FF`, or `HH:MM:SS;FF` for drop-frame.
        public var description: String {
            let text = Self.twoDigits(hours) + ":" + Self.twoDigits(minutes) + ":" + Self.twoDigits(seconds)
                + (isDropFrame ? ";" : ":") + Self.twoDigits(frames)
            return isNegative ? "-" + text : text
        }

        private static func twoDigits(_ value: Int) -> String { value < 10 ? "0" + String(value) : String(value) }
    }

    /// The fields of frame `frameIndex`'s timecode. `dropFrame` nil = the rate's usual form.
    public static func components(forFrame frameIndex: Int, rate: FrameRate, dropFrame: Bool? = nil) -> Components {
        let drop = (dropFrame ?? rate.usesDropFrameTimecode) && rate.usesDropFrameTimecode
        let base = rate.timecodeBase
        var frame = abs(frameIndex)
        if drop {
            let dropped = base / 15
            let framesPerMinute = base * 60 - dropped
            let framesPerTenMinutes = framesPerMinute * 10 + dropped
            let tens = frame / framesPerTenMinutes
            let rest = frame % framesPerTenMinutes
            frame += dropped * 9 * tens
            if rest >= dropped { frame += dropped * ((rest - dropped) / framesPerMinute) }
        }
        let totalSeconds = frame / base
        return Components(isNegative: frameIndex < 0, hours: totalSeconds / 3600, minutes: (totalSeconds / 60) % 60,
                          seconds: totalSeconds % 60, frames: frame % base, isDropFrame: drop)
    }

    /// The frame index of a timecode's fields, or nil when they name no frame (a field out of range, or
    /// a drop-frame number that is skipped).
    public static func frameIndex(of components: Components, rate: FrameRate) -> Int? {
        let base = rate.timecodeBase
        let c = components
        guard c.hours >= 0, (0..<60).contains(c.minutes), (0..<60).contains(c.seconds), (0..<base).contains(c.frames) else { return nil }
        let drop = c.isDropFrame && rate.usesDropFrameTimecode
        let dropped = base / 15
        if drop, c.seconds == 0, c.minutes % 10 != 0, c.frames < dropped { return nil }
        var frame = ((c.hours * 60 + c.minutes) * 60 + c.seconds) * base + c.frames
        if drop {
            let totalMinutes = c.hours * 60 + c.minutes
            frame -= dropped * (totalMinutes - totalMinutes / 10)
        }
        return c.isNegative ? -frame : frame
    }

    /// Strict parsing: exactly `HH:MM:SS:FF` (or `;` before the frames for drop-frame), every field in
    /// range, and no skipped drop-frame number. A drop-frame rate read with `:` counts non-drop.
    public static func parse(_ text: String, rate: FrameRate) -> Int? {
        var body = Substring(text.trimmingCharacters(in: .whitespaces))
        let negative = body.hasPrefix("-")
        if negative { body = body.dropFirst() }
        let parts = body.split(omittingEmptySubsequences: false, whereSeparator: { ":;.".contains($0) })
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) }) else { return nil }
        let values = parts.compactMap { Int($0) }
        guard values.count == 4 else { return nil }
        let drop = body.contains(";") && rate.usesDropFrameTimecode
        return frameIndex(of: Components(isNegative: negative, hours: values[0], minutes: values[1], seconds: values[2],
                                         frames: values[3], isDropFrame: drop), rate: rate)
    }

    /// Timecode for `time` on a source whose first frame carries `start` (a file's own timecode, or a
    /// sequence that starts at 01:00:00:00).
    public static func string(for time: MediaTime, rate: FrameRate, start: MediaTime, dropFrame: Bool? = nil) -> String {
        string(forFrame: rate.frameIndex(at: start) + rate.frameIndex(at: time), rate: rate, dropFrame: dropFrame)
    }

    /// Film feet and frames, `FEET+FF` (35 mm 4-perf: 16 frames a foot; 16 mm: 40).
    public static func feetAndFrames(forFrame frameIndex: Int, framesPerFoot: Int = 16) -> String {
        let perFoot = max(framesPerFoot, 1)
        let frame = abs(frameIndex)
        let text = String(frame / perFoot) + "+" + (frame % perFoot < 10 ? "0" : "") + String(frame % perFoot)
        return frameIndex < 0 ? "-" + text : text
    }

    /// Parses `FEET+FF`.
    public static func frameIndex(fromFeetAndFrames text: String, framesPerFoot: Int = 16) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "+", omittingEmptySubsequences: false)
        guard parts.count == 2, let feet = Int(parts[0]), let frames = Int(parts[1]), feet >= 0, (0..<framesPerFoot).contains(frames)
        else { return nil }
        return feet * framesPerFoot + frames
    }
}

extension MediaAsset {
    /// The source timecode shown at `sourceTime`: the file's own start timecode plus the frames since.
    public func sourceTimecode(at sourceTime: MediaTime, dropFrame: Bool? = nil) -> String {
        let rate = info.video?.frameRate ?? .fps30
        return Timecode.string(for: sourceTime, rate: rate, start: info.startTimecode ?? .zero, dropFrame: dropFrame)
    }
}
