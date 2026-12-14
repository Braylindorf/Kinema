// OWNER: App workstream (W7). What a typed timecode means, as in Premiere's timecode fields:
//   "01:02:03:04"  an absolute timecode (";" for drop-frame);
//   "1204"         digits only are packed timecode, read in pairs from the right (FF, SS, MM, HH),
//                  so "1204" is 00:00:12:04 and "100" is one second;
//   "+15" / "-15"  relative to the current position, in the same notation ("+100" is one second later);
//   "+1:00"        relative with separators.
import Foundation
import KinemaCore

nonisolated public enum TimecodeEntry {
    /// The frame `text` asks for, given the frame shown now. Nil when it isn't a timecode. Never negative.
    public static func frame(from text: String, current: Int, rate: FrameRate) -> Int? {
        var body = text.trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        var sign = 0
        if body.hasPrefix("+") { sign = 1; body.removeFirst() } else if body.hasPrefix("-") { sign = -1; body.removeFirst() }
        body = body.trimmingCharacters(in: .whitespaces)
        guard let frames = parse(body, rate: rate) else { return nil }
        let result = sign == 0 ? frames : current + sign * frames
        return max(result, 0)
    }

    /// A time, snapped to the frame the text names.
    public static func time(from text: String, current: MediaTime, rate: FrameRate) -> MediaTime? {
        frame(from: text, current: rate.frameIndex(at: current), rate: rate).map { rate.time(ofFrame: $0) }
    }

    /// A duration field's value ("5:00" = five seconds), at least one frame.
    public static func duration(from text: String, rate: FrameRate) -> MediaTime? {
        guard let frames = parse(text.trimmingCharacters(in: .whitespaces), rate: rate), frames > 0 else { return nil }
        return rate.time(ofFrame: frames)
    }

    private static func parse(_ text: String, rate: FrameRate) -> Int? {
        guard !text.isEmpty else { return nil }
        if text.allSatisfy(\.isNumber) {
            guard text.count <= 8 else { return nil }
            // Packed: pairs from the right.
            var digits = Array(text)
            var parts: [Int] = []
            while !digits.isEmpty {
                let pair = String(digits.suffix(2))
                digits.removeLast(min(2, digits.count))
                parts.insert(Int(pair) ?? 0, at: 0)
            }
            let joined = parts.map { String($0) }.joined(separator: ":")
            return Timecode.frameIndex(from: joined, rate: rate)
        }
        return Timecode.frameIndex(from: text, rate: rate)
    }
}
