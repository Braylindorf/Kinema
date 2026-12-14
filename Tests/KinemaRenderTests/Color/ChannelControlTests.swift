import Foundation
import PrismColorCore
import KinemaCore
import Testing

@testable import KinemaRender

@Suite struct ChannelControlTests {
    @Test func levelsAndMixerRouteEachChannel() async throws {
        let c = RGB(0.375, 0.5, 0.625)
        let channels = ["red", "green", "blue"]
        for (out, channel) in channels.enumerated() {
            for (i, source) in ["Red", "Green", "Blue"].enumerated() {
                let delta = i == out ? -0.125 : 0.125
                let value = i == out ? 1 + delta : delta
                var expected = c
                expected[out] += delta * c[i]
                try await ColorFixture.expectPixel(
                    "color.channel-mixer", [channel + source: .number(value)], c, expected)
            }
        }
        for channel in ["master"] + channels {
            let p: Values = [
                channel + "InBlack": .number(0.125), channel + "InWhite": .number(0.875),
                channel + "Gamma": .number(2), channel + "OutBlack": .number(0.1), channel + "OutWhite": .number(0.9),
            ]
            var expected = c
            for i in 0..<3 where channel == "master" || channel == channels[i] {
                expected[i] = 0.1 + 0.8 * sqrt((c[i] - 0.125) / 0.75)
            }
            try await ColorFixture.expectPixel("color.levels", p, c, expected)
        }
    }

    @Test func individualControlsAndLooks() async throws {
        let c = RGB(0.375, 0.5, 0.625)
        let y = c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722
        try await ColorFixture.expectPixel("color.brightness-contrast", ["brightness": .number(0.125)], c, c + 0.125)
        try await ColorFixture.expectPixel("color.hsl", ["lightness": .number(-0.25)], c, 0.75 * c)
        try await ColorFixture.expectPixel("color.hsl", ["saturation": .number(0.5)], c, 0.5 * (c - 0.5) + 0.5)
        for (band, w) in [("shadows", pow(1 - y, 2)), ("midtones", 4 * y * (1 - y)), ("highlights", y * y)] {
            let col = RGBAColor(red: 0.75, green: 0.5, blue: 0.25)
            try await ColorFixture.expectPixel("color.balance", [band: .color(col)], c, c + w * RGB(0.25, 0, -0.25))
        }
        let t = min(1, max(0, (y - 0.15) / 0.7))
        let w = t * t * (3 - 2 * t)
        let looks: [RGB] = [
            c + (1 - w) * RGB(-0.07, 0.04, 0.06) + w * RGB(0.08, 0.02, -0.06),
            (0.35 * c + 0.65 * y) * 1.25 - 0.125,
            c * RGB(0.98, 0.94, 0.86) + RGB(0.055, 0.032, 0.028),
            c * RGB(0.55, 0.7, 0.94) + RGB(0, 0.005, 0.025),
            y + (1 - w) * RGB(-0.012, 0.006, 0.04),
        ]
        for (i, look) in looks.enumerated() {
            try await ColorFixture.expectPixel(
                "color.look", ["look": .choice(i + 1), "intensity": .number(0.75)], c, 0.25 * c + 0.75 * look)
        }
        try await ColorFixture.expectPixel(
            "color.zebra", ["threshold": .number(0.4), "amount": .number(0.5)], c, 0.5 * c)
        try await ColorFixture.expectPixel(
            "color.change-to-color",
            [
                "from": .color(.init(red: 0, green: 0, blue: 1)),
                "to": .color(.white), "amount": .number(0.5),
            ], .init(0, 0, 1), .init(0.5, 0.5, 1))
        let blue = RGB(0, 0, 1)
        let legal = try BroadcastLegalizer(BroadcastLegal(bitDepth: 8, matrix: .bt709))
        try await ColorFixture.expectPixel("color.broadcast-safe", ["amount": .number(1)], blue, legal.evaluate(blue))
        try await ColorFixture.expectPixel(
            "key.luma", ["threshold": .number(0.375), "softness": .number(0), "amount": .number(0.5)],
            .init(repeating: 0.25), .init(repeating: 0.25), outputAlpha: 0.5)
    }
}
