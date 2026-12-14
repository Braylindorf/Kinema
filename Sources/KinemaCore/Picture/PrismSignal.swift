import PrismColorCore

// Keep the on-disk ColorInfo vocabulary stable. Only this boundary maps it to H.273.
extension ColorInfo {
    package init(signal: VideoSignalDescription, standardDefinition: Bool) {
        let fallback = standardDefinition ? ColorInfo(primaries: .rec601, matrix: .rec601) : .rec709
        self = fallback
        switch signal.primaries {
        case .bt601_525, .bt601_625, .smpte240M: primaries = .rec601
        case .p3D65, .dciP3: primaries = .p3
        case .bt2020: primaries = .rec2020
        case .bt709: primaries = .rec709
        default: break
        }
        switch signal.transfer {
        case .pq: transfer = .pq
        case .hlg: transfer = .hlg
        case .sRGB: transfer = .srgb
        case .linear: transfer = .linear
        default: break
        }
        switch signal.matrix {
        case .bt601_525, .bt601_625: matrix = .rec601
        case .bt709: matrix = .rec709
        case .bt2020NonConstant, .bt2020Constant: matrix = .rec2020
        default: break
        }
        isFullRange = signal.range == .full
    }

    package var prismSignal: VideoSignalDescription {
        let gamut: CICPColorPrimaries = switch primaries {
        case .rec601: .bt601_525
        case .p3: .p3D65
        case .rec2020: .bt2020
        default: .bt709
        }
        let curve: CICPTransferCharacteristics = switch transfer {
        case .srgb: .sRGB
        case .linear: .linear
        case .pq: .pq
        case .hlg: .hlg
        default: .bt709
        }
        let coefficients: CICPMatrixCoefficients = switch matrix {
        case .rec601: .bt601_525
        case .rec2020: .bt2020NonConstant
        default: .bt709
        }
        return .init(primaries: gamut, transfer: curve, matrix: coefficients, range: isFullRange ? .full : .narrow)
    }
}

extension CurvePoint {
    /// Number of handles the color engine accepts on one grading curve.
    package static let maximumCount = GradingCurveLimits.maximumControlPoints
}
