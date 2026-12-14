import Foundation
import KinemaCore
import PrismColorCore

/// Map the editor's stable parameter IDs and units to PrismColor's operations.
/// These plans are shared by the multilayer, native-size and encoder paths.
struct PrismGrade {
    let values: [String: ParamValue]

    init(_ params: [String: ParamValue], specs: [ParameterSpec]) {
        var values = [String: ParamValue]()
        for spec in specs {
            let value = params[spec.id] ?? spec.defaultValue
            if case .slider(let lo, let hi, _) = spec.kind {
                let fallback = spec.defaultValue.number ?? 0
                let x = value.number ?? fallback
                values[spec.id] = .number(x.isFinite ? min(hi, max(lo, x)) : fallback)
            } else if spec.kind == .color {
                if let rgb = value.color, [rgb.red, rgb.green, rgb.blue].allSatisfy({ Float($0).isFinite }) {
                    values[spec.id] = value
                } else {
                    values[spec.id] = spec.defaultValue
                }
            } else {
                values[spec.id] = value
            }
        }
        self.values = values
    }

    subscript(_ name: String) -> Double { values[name]?.number ?? 0 }

    func rgb(_ name: String) -> SIMD3<Double> {
        guard let color = values[name]?.color else { return .zero }
        return .init(color.red, color.green, color.blue)
    }

    static let signal = ColorInfo.rec709.prismSignal
    static let weights = ZoneMasks.rec709Luminance
    // Fixed engine definitions, independent of media or project input.
    static let working = signal.rgbEncoding()!
    static let linear: RGBEncoding = {
        var signal = Self.signal
        signal.transfer = .linear
        return signal.rgbEncoding()!
    }()

    static func inLinearLight(_ stage: TransformStage) -> [TransformStage] {
        func transfer(_ encode: Bool) -> [TransformStage] {
            (0..<3).map { .transfer(channel: $0, function: working.tone.transfer, encoding: encode) }
        }
        return transfer(false) + [stage] + transfer(true)
    }

    func linearGrade(secondary: Bool = false) throws -> PrimaryGrade {
        let temperature = secondary ? 0 : self["temperature"]
        let tint = secondary ? 0 : self["tint"]
        return try PrimaryGrade(
            encoding: Self.linear, exposureStops: self[secondary ? "keyExposure" : "exposure"],
            contrastMode: .codeValues, temperatureKelvin: temperature == 0 ? nil : 6504 * exp2(-temperature * 0.7),
            tint: -15 * tint)
    }

    func exposure(secondary: Bool = false) throws -> [TransformStage] {
        try Self.inLinearLight(.primaryGrade(linearGrade(secondary: secondary)))
    }

    func contrast() throws -> TransformStage {
        let contrast = exp2(self["contrast"])
        return .primaryGrade(try PrimaryGrade(encoding: Self.working, contrast: contrast, contrastMode: .codeValues,
                                               pivot: self["pivot"], masterOffset: self["brightness"] * contrast))
    }

    func saturation(secondary: Bool = false) throws -> TransformStage {
        let amount = values[secondary ? "keySaturation" : "saturation"]?.number ?? 1
        return .primaryGrade(try PrimaryGrade(encoding: Self.working, contrastMode: .codeValues,
                                               saturation: amount, luminanceWeights: Self.weights))
    }

    /// ASC CDL's clamped slope, offset and power implement the input levels.
    /// The output handles can be reversed, so the final mix stays in the draw.
    func levels(master: Bool) throws -> TransformStage {
        let names = master ? Array(repeating: "master", count: 3) : ["red", "green", "blue"]
        var slope = SIMD3<Double>.one, offset = SIMD3<Double>.zero, power = SIMD3<Double>.one
        for (i, name) in names.enumerated() {
            let black = self[name + "InBlack"]
            slope[i] = 1 / max(0.00001, self[name + "InWhite"] - black)
            offset[i] = -black * slope[i]
            power[i] = 1 / self[name + "Gamma"]
        }
        return .cdl(try CDLParameters(slope: slope, offset: offset, power: power, style: .clamped))
    }

    func wheels() throws -> TransformStage {
        func vector(_ name: String) -> SIMD3<Double> { (rgb(name) - 0.5) * 2 + self[name + "Level"] }
        func scale(_ name: String) -> SIMD3<Double> {
            let x = vector(name)
            return .init(exp2(x.x), exp2(x.y), exp2(x.z))
        }
        return .liftGammaGain(try LiftGammaGain(lift: vector("lift"), gamma: scale("gamma"),
                                                gain: scale("gain"), offset: vector("offset")))
    }

    func curves() throws -> [TransformStage] {
        func points(_ name: String) -> [SIMD2<Double>] {
            // Older projects could save coincident handles or more points than
            // Prism accepts. Adapt only the render copy, preserving both ends.
            var p = [SIMD2<Double>]()
            for point in (values[name]?.curve ?? []).sorted(by: { $0.x < $1.x }) {
                let x = min(1, max(0, point.x))
                if let last = p.last, x - last.x < 0.000001 { p.removeLast() }
                p.append(.init(x, point.y))
            }
            if p.count == 1 { return [.init(0, p[0].y), .init(1, p[0].y)] }
            let limit = CurvePoint.maximumCount
            guard p.count > limit else { return p }
            return (0..<limit).map { p[$0 * (p.count - 1) / (limit - 1)] }
        }
        func curve(_ name: String) throws -> MonotoneSpline? {
            let p = points(name)
            return p.allSatisfy { $0.x == $0.y } ? nil : try MonotoneSpline(points: p)
        }
        func hue(_ name: String, _ map: (Double) -> Double) throws -> PeriodicHueSpline? {
            var p = points(name)
            if p.allSatisfy({ $0.y == 0.5 }) { return nil }
            // The control has two handles at the seam. Use the edited one for a
            // closed curve and synthesize a second knot for a flat adjustment.
            if p.first?.x == 0, p.last?.x == 1 {
                let last = p.removeLast()
                if p[0].y == 0.5 { p[0].y = last.y }
            }
            if p.count == 1 { p.append(.init(0.5, p[0].y)) }
            return try PeriodicHueSpline(points: p.map { .init(360 * $0.x, map($0.y)) })
        }
        var stages = [TransformStage]()
        let tone = try ToneCurves(master: curve("master"), red: curve("red"), green: curve("green"), blue: curve("blue"))
        if tone.master != nil || tone.red != nil || tone.green != nil || tone.blue != nil {
            stages.append(.toneCurves(tone))
        }
        let luma = points("lumaSat")
        let h = try HueCurves(hueVsHue: hue("hueHue") { ($0 - 0.5) * 360 },
                              hueVsSaturation: hue("hueSat") { 2 * $0 },
                              hueVsLuma: hue("hueLuma") { $0 - 0.5 },
                              lumaVsSaturation: luma.allSatisfy { $0.y == 0.5 } ? nil :
                                MonotoneSpline(points: luma.map { .init($0.x, 2 * $0.y) }))
        if h.hueVsHue != nil || h.hueVsSaturation != nil || h.hueVsLuma != nil || h.lumaVsSaturation != nil {
            stages += Self.inLinearLight(.hueCurves(h))
        }
        return stages
    }

    func qualifier() throws -> TransformStage {
        let soft = self["softness"]
        func window(_ name: String) -> Qualifier.Window? {
            let lo = self[name + "Low"], hi = self[name + "High"]
            if lo == 0 && hi == 1 { return nil }
            return .init(center: (lo + hi) / 2, width: max(0, hi - lo), softness: soft)
        }
        let start = self["hueLow"]
        var width = self["hueHigh"] - start
        if width < 0 { width += 360 }
        let hue: Qualifier.Window? = width >= 360 ? nil : .init(center: start + width / 2, width: width, softness: soft * 360)
        let q = try Qualifier(space: .hsl, hue: hue, saturation: window("sat"), luma: window("luma"))
        return .qualifiedGrade(try QualifiedGrade(qualifier: q, stages: [], exportsMatte: true))
    }

    func key() throws -> TransformStage {
        let black = min(self["tolerance"], 0.9999)
        let white = min(1, black + max(0.0001, self["softness"]))
        return .chromaKey(try ChromaKey(key: rgb("keyColor"), clipBlack: black, clipWhite: white,
                                         gamma: exp2(-3 * self["choke"])))
    }

    func spill() throws -> TransformStage {
        .spillSuppress(try SpillSuppression(key: rgb("keyColor"), luminanceWeights: Self.weights,
                                             strength: self["spill"] * self["amount"]))
    }
}
