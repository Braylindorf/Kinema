// OWNER: App workstream (W7). The generic inspector model for every `ParameterSpec.Kind`, the curve control's
// editing, and the timecode field's parsing.
import Foundation
import Testing
import KinemaCore
@testable import KinemaUI

@Suite struct InspectorModelTests {
    func param(_ kind: ParameterSpec.Kind, _ value: ParamValue, factor: Double = 1, animatable: Bool = true) -> InspectorParameter {
        InspectorParameter(target: .opacity, spec: ParameterSpec(id: "p", name: "P", kind: kind, defaultValue: value, isAnimatable: animatable),
                           displayFactor: factor, pointScale: CurvePoint(x: 1920, y: 1080))
    }

    @Test func everyKindHasItsControl() {
        let cases: [(ParameterSpec.Kind, ParamValue, InspectorParameter.Control, Bool)] = [
            (.slider(min: 0, max: 1, unit: "%"), .number(0.5), .slider, true),
            (.angle, .number(0), .angle, true),
            (.point, .point(0.5, 0.5), .point, true),
            (.color, .color(.white), .color, true),
            (.toggle, .bool(true), .toggle, true),
            (.choice(["A", "B"]), .choice(0), .choice, false),
            (.text, .text(""), .text, false),
            (.curve, .curve(CurveEditing.identity), .curve, true),
            (.file(extensions: ["cube"]), .text(""), .file, false),
        ]
        for (kind, value, control, animates) in cases {
            let p = param(kind, value)
            #expect(p.control == control)
            #expect(p.canAnimate == animates, "\(control)")
        }
        #expect(!param(.slider(min: 0, max: 1, unit: ""), .number(0), animatable: false).canAnimate)
    }

    @Test func slidersFormatParseClampAndScrub() {
        let percent = param(.slider(min: 0, max: 1, unit: "%"), .number(1), factor: 100)
        #expect(percent.format(.number(0.657)) == "65.7" && percent.unit == "%")
        #expect(percent.parse("42 %", current: .number(1)) == .number(0.42))
        #expect(percent.parse("250", current: .number(1)) == .number(1), "clamped to the slider")
        #expect(percent.parse("-5", current: .number(1)) == .number(0))
        #expect(percent.parse("abc", current: .number(1)) == nil)
        #expect(percent.parse("12,5", current: .number(1)) == .number(0.125), "comma decimals")
        #expect(abs((percent.scrubbed(.number(0.5), by: 20).number ?? 0) - 0.6) < 1e-9, "200 points cross the range")
        #expect(abs((percent.scrubbed(.number(0.5), by: 20, fast: true).number ?? 0) - 1) < 1e-9)
        #expect(abs((percent.scrubbed(.number(0.5), by: 20, fine: true).number ?? 0) - 0.51) < 1e-9)
        let db = param(.slider(min: -60, max: 15, unit: "dB"), .number(0))
        #expect(db.format(number: -0.0001) == "0.0", "no negative zero")
        let small = param(.slider(min: 0, max: 2, unit: ""), .number(1))
        #expect(small.format(number: 1.234) == "1.23", "small ranges show two decimals")
        let reversed = param(.slider(min: 10, max: -10, unit: ""), .number(0))
        #expect(reversed.range == -10...10)
    }

    @Test func anglesPointsColorsAndTheRest() {
        let angle = param(.angle, .number(0))
        #expect(angle.unit == "°" && angle.parse("720", current: .number(0)) == .number(720), "angles are unbounded")
        #expect(angle.scrubbed(.number(10), by: 5) == .number(15))
        let point = param(.point, .point(0.5, 0.5))
        #expect(point.format(.point(0.5, 0.25)) == "960.0, 270.0")
        #expect(point.parse("480", current: .point(0.5, 0.5), component: 0) == .point(0.25, 0.5))
        #expect(point.parse("1080", current: .point(0.5, 0.5), component: 1) == .point(0.5, 1))
        #expect(point.parse("0, 0", current: .point(0.5, 0.5)) == .point(0, 0))
        #expect(point.scrubbed(.point(0.5, 0.5), by: 192, component: 0) == .point(0.6, 0.5))
        let color = param(.color, .color(.white))
        #expect(color.format(.color(RGBAColor(red: 1, green: 0.5, blue: 0))) == "#FF8000")
        #expect(color.parse("#336699", current: .color(.white)) == .color(RGBAColor(red: 0.2, green: 0.4, blue: 0.6)))
        #expect(color.parse("33669980", current: .color(.white))?.color?.alpha == Double(0x80) / 255)
        #expect(color.parse("#12", current: .color(.white)) == nil)
        let toggle = param(.toggle, .bool(false))
        #expect(toggle.parse("on", current: .bool(false)) == .bool(true) && toggle.parse("maybe", current: .bool(false)) == nil)
        #expect(toggle.format(.bool(true)) == "On")
        let choice = param(.choice(["Soft", "Hard"]), .choice(0))
        #expect(choice.format(.choice(1)) == "Hard" && choice.format(.choice(9)) == "—")
        #expect(choice.parse("hard", current: .choice(0)) == .choice(1) && choice.parse("3", current: .choice(0)) == nil)
        #expect(choice.clamp(.choice(7)) == .choice(1))
        let text = param(.text, .text(""))
        #expect(text.parse("Shot 4", current: .text("")) == .text("Shot 4"))
        let file = param(.file(extensions: ["cube"]), .text(""))
        #expect(file.parse("/tmp/a.cube", current: .text("")) == .text("/tmp/a.cube"))
        let curve = param(.curve, .curve(CurveEditing.identity))
        #expect(curve.format(.curve(CurveEditing.identity)) == "2 points" && curve.parse("x", current: .curve([])) == nil)
        #expect(curve.format(.number(1)) == "—", "a value of the wrong kind")
    }

    @Test func builtInParametersAreDescribedLikeEffects() {
        let motion = InspectorParameter.motion(frame: .hd1080, source: PixelSize(width: 640, height: 360))
        #expect(motion.map(\.target) == ParamTarget.motion)
        #expect(motion[0].format(.point(0.5, 0.5)) == "960.0, 540.0")
        #expect(motion[3].format(.point(0.5, 0.5)) == "320.0, 180.0", "the anchor reads in source pixels")
        #expect(motion[1].format(.number(3)) == "300.0")
        #expect(InspectorParameter.volume.unit == "dB" && InspectorParameter.pan.format(.number(-0.5)) == "-50.0")
        let descriptor = EffectDescriptor(id: "x", name: "X", category: "C", kind: .video,
                                          parameters: [.slider("a", "A", min: 0, max: 1, default: 0), ParameterSpec(id: "c", name: "C", kind: .color, defaultValue: .color(.black))])
        let instance = descriptor.makeInstance()
        let rows = InspectorParameter.effect(instance, descriptor: descriptor, frame: .hd1080)
        #expect(rows.map(\.target) == [.effect(instance: instance.id, parameter: "a"), .effect(instance: instance.id, parameter: "c")])
    }

    @Test func curveEditing() {
        let full = (0..<CurvePoint.maximumCount).map { CurvePoint(x: Double($0) / Double(CurvePoint.maximumCount - 1), y: 0.5) }
        #expect(CurveEditing.adding(0.5, to: full).0 == full)
        #expect(CurveEditing.adding(0, to: CurveEditing.identity).0 == CurveEditing.identity)
        var (points, index) = CurveEditing.adding(0.5, to: [])
        #expect(points.count == 3 && index == 1 && points[1].y == 0.5)
        points = CurveEditing.moving(1, to: CurvePoint(x: 2, y: 0.8), in: points)
        #expect(points[1].x < 1 && points[1].y == 0.8, "kept between its neighbours")
        points = CurveEditing.moving(0, to: CurvePoint(x: 0.4, y: 0.1), in: points)
        #expect(points[0].x == 0 && points[0].y == 0.1, "ends move only in y")
        #expect(CurveEditing.removing(0, from: points).count == 3, "ends stay")
        #expect(CurveEditing.removing(1, from: points).count == 2)
        #expect(CurveEditing.evaluate(CurveEditing.identity, at: 0.3) == 0.3)
        #expect(CurveEditing.evaluate([], at: 0.7) == 0.7)
        #expect(abs(CurveEditing.evaluate([CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5, y: 1), CurvePoint(x: 1, y: 1)], at: 0.25) - 0.5) < 1e-9)
    }

    @Test func timecodeEntry() {
        let rate = FrameRate.fps30
        #expect(TimecodeEntry.frame(from: "00:00:01:00", current: 0, rate: rate) == 30)
        #expect(TimecodeEntry.frame(from: "100", current: 0, rate: rate) == 30, "packed digits: 1 second")
        #expect(TimecodeEntry.frame(from: "1204", current: 0, rate: rate) == 12 * 30 + 4)
        #expect(TimecodeEntry.frame(from: "5", current: 0, rate: rate) == 5)
        #expect(TimecodeEntry.frame(from: "+15", current: 100, rate: rate) == 115)
        #expect(TimecodeEntry.frame(from: "-1:00", current: 100, rate: rate) == 70)
        #expect(TimecodeEntry.frame(from: "-200", current: 10, rate: rate) == 0, "never before zero")
        #expect(TimecodeEntry.frame(from: "  ", current: 0, rate: rate) == nil)
        #expect(TimecodeEntry.frame(from: "1:2:x", current: 0, rate: rate) == nil)
        #expect(TimecodeEntry.frame(from: "123456789", current: 0, rate: rate) == nil, "too many digits")
        #expect(TimecodeEntry.frame(from: "01:00:00;02", current: 0, rate: .fps29_97) == 107_894, "drop-frame: an hour is 107,892 frames")
        #expect(TimecodeEntry.time(from: "10", current: .zero, rate: .fps25) == FrameRate.fps25.time(ofFrame: 10))
        #expect(TimecodeEntry.duration(from: "0", rate: rate) == nil && TimecodeEntry.duration(from: "500", rate: rate) == rate.time(ofFrame: 150))
    }
}
