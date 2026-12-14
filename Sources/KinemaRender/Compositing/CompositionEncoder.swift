import CoreVideo
import Foundation
import KinemaCore
import Metal

struct CompositionEncoder {
    let context: EffectContext
    let sources: SourceFrames
    let titles: TitleTextures

    private struct Placement {
        var matrix: SIMD4<Float>
        var crop: SIMD4<Float>
        var translation: SIMD2<Float>
        var opacity: Float
        var blend: UInt32
        var cubic: UInt32
        var hasBackdrop: UInt32
        var adjustment: UInt32
    }

    private enum NormalDraw {
        case placed(any MTLTexture, Placement, coverage: MTLScissorRect?)
        case nativeGrade(planes: [any MTLTexture], PrimaryCorrection.Uniforms)
        case blurred(any MTLTexture, BlurEffect.FinalLayerPass)
    }

    static func warmUp(_ device: RenderDevice) throws {
        for name in ["kinema_source", "kinema_solid", "kinema_layer", "kinema_area", "kinema_source_grade"] {
            _ = try device.pipeline(fragment: name, source: LayerShaders.source)
        }
        for name in ["kinema_source_output", "kinema_output", "kinema_source_grade_output"] {
            _ = try device.pipeline(fragment: name, source: LayerShaders.source, format: .bgra8Unorm)
        }
        _ = try device.pipeline(fragment: "kinema_copy_fragment", source: "")
        _ = try normalPipeline(device, blend: false)
        _ = try normalPipeline(device, blend: true)
        _ = try normalPipeline(device, blend: false, nativeGrade: true)
        _ = try normalPipeline(device, blend: true, nativeGrade: true)
        for blend in [false, true] {
            _ = try normalPipeline(device, blend: blend, quantize: true)
            _ = try normalPipeline(device, blend: blend, nativeGrade: true, quantize: true)
        }
        _ = try BlurEffect.layerPipeline(device, quantize: true)
        _ = try quantizePipeline(device)
    }

    func encode(_ composition: FrameComposition, into target: any MTLTexture) throws {
        let size = context.frameSize
        let range = visible(composition.items, size: composition.size)
        // An opaque uncropped YUV clip that fills the frame needs only the source-to-output pass.
        if range.count == 1, let first = range.first, case .layer(let layer) = first,
           layer.geometry == .identity, layer.sourceSize == composition.size, layer.opacity >= 1,
           layer.blendMode == .normal, case .media(let request) = layer.source,
           let frame = sources[request] {
            let input = try SourceConversion(frame, device: context.device)
            if input.canFuse, input.size == size {
                if let first = layer.effects.first, let correction = PrimaryCorrection(first),
                   layer.effects.dropFirst().allSatisfy({ effect(for: $0) == nil }) {
                    let name = target.pixelFormat == .bgra8Unorm ? "kinema_source_grade_output" : "kinema_source_grade"
                    try context.draw(pipeline(name, format: target.pixelFormat), inputs: input.planes,
                                     uniforms: correction.uniforms(for: input), into: target)
                    return
                }
                if layer.effects.allSatisfy({ effect(for: $0) == nil }) {
                    let name = target.pixelFormat == .bgra8Unorm ? "kinema_source_output" : "kinema_source"
                    try context.draw(pipeline(name, format: target.pixelFormat), inputs: input.planes, uniforms: input.uniforms, into: target)
                    return
                }
            }
        }
        if !range.isEmpty, range.allSatisfy(isNormalLayer) {
            if target.pixelFormat == RenderDevice.workingFormat {
                try encodeNormal(range, background: composition.background, size: composition.size, into: target)
                return
            }
            let picture = try context.makeTexture(width: size.width, height: size.height)
            try encodeNormal(range, background: composition.background, size: composition.size, into: picture, quantizingTo: target)
            return
        }
        let picture = try composite(composition, items: range)
        let output = target.pixelFormat == .bgra8Unorm
            ? try pipeline("kinema_output", format: target.pixelFormat)
            : try context.device.pipeline(fragment: "kinema_copy_fragment", source: "", format: target.pixelFormat)
        try context.draw(output, inputs: [picture], into: target)
    }

    func encodeDelivery(_ composition: FrameComposition, into buffer: CVPixelBuffer, tenBit: Bool) throws {
        let size = context.frameSize
        let range = visible(composition.items, size: composition.size)
        if range.count == 1, let first = range.first, case .layer(let layer) = first,
           layer.geometry == .identity, layer.sourceSize == composition.size, layer.opacity >= 1,
           layer.blendMode == .normal, case .media(let request) = layer.source, let frame = sources[request],
           let grade = layer.effects.first.flatMap(PrimaryCorrection.init),
           layer.effects.dropFirst().allSatisfy({ effect(for: $0) == nil }) {
            let source = try SourceConversion(frame, device: context.device)
            if source.canFuse, source.size == size {
                try DeliveryPlanes.encode(.nativeGrade(source.planes, grade.uniforms(for: source)),
                                          into: buffer, tenBit: tenBit, in: context)
                return
            }
        }
        let working = try context.makeTexture(width: size.width, height: size.height)
        try encode(composition, into: working)
        try DeliveryPlanes.encode(.working(working), into: buffer, tenBit: tenBit, in: context)
    }

    private func isNormalLayer(_ item: CompositionItem) -> Bool {
        guard case .layer(let layer) = item else { return false }
        return layer.blendMode == .normal && layer.source != .adjustment && !usesMatte(item)
    }

    private static func normalPipeline(_ device: RenderDevice, blend: Bool,
                                       nativeGrade: Bool = false, quantize: Bool = false) throws -> any MTLRenderPipelineState {
        try device.renderPipeline(fragment: nativeGrade ? "kinema_source_grade_over" : "kinema_layer_over",
                                  source: LayerShaders.source,
                                  format: RenderDevice.workingFormat, sourceOver: blend, quantizationAttachment: quantize)
    }

    private static func quantizePipeline(_ device: RenderDevice) throws -> any MTLRenderPipelineState {
        try device.renderPipeline(fragment: "kinema_quantize_layers", source: LayerShaders.source,
                                  format: RenderDevice.workingFormat, sourceOver: false, quantizationAttachment: true)
    }

    private func encodeNormal(_ items: ArraySlice<CompositionItem>, background: RGBAColor, size: PixelSize,
                              into target: any MTLTexture, quantizingTo output: (any MTLTexture)? = nil) throws {
        var draws: [NormalDraw] = []
        draws.reserveCapacity(items.count)
        for item in items {
            guard case .layer(let layer) = item, layer.opacity > 0 else { continue }
            if layer.geometry == .identity, layer.sourceSize == size, case .media(let request) = layer.source,
               let frame = sources[request], let first = layer.effects.first, let correction = PrimaryCorrection(first),
               layer.effects.dropFirst().allSatisfy({ effect(for: $0) == nil }) {
                let source = try SourceConversion(frame, device: context.device)
                if source.canFuse, source.size == context.frameSize {
                    draws.append(.nativeGrade(planes: source.planes,
                                              correction.uniforms(for: source, opacity: Float(min(layer.opacity, 1)))))
                    continue
                }
            }
            if layer.geometry == .identity, layer.sourceSize == size, layer.effects.isEmpty,
               case .title(let document) = layer.source {
                let title = try titles.artwork(for: document, size: context.frameSize, device: context.device)
                if let coverage = title.coverage,
                   let (texture, uniforms) = try placement(title.texture, layer: layer, modelSize: size) {
                    draws.append(.placed(texture, uniforms, coverage: coverage))
                }
                continue
            }
            if layer.geometry == .identity, layer.sourceSize == size,
               let blur = BlurEffect.LayerPass(layer, scale: context.renderScale) {
                var prefix = layer
                prefix.effects.removeLast()
                if let source = try gradedLayer(prefix),
                   source.width == context.frameSize.width, source.height == context.frameSize.height,
                   source.pixelFormat == RenderDevice.workingFormat {
                    let (texture, uniforms) = try blur.prepare(source, in: context)
                    draws.append(.blurred(texture, uniforms))
                    continue
                }
            }
            if let output = try gradedLayer(layer),
               let (texture, uniforms) = try placement(output, layer: layer, modelSize: size) {
                draws.append(.placed(texture, uniforms, coverage: nil))
            }
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].storeAction = output == nil ? .store : .dontCare
        if let output {
            // Quantize the FP16 tile after the last blend, avoiding a full-frame store and read.
            pass.colorAttachments[1].texture = output
            pass.colorAttachments[1].loadAction = .dontCare
            pass.colorAttachments[1].storeAction = .store
        }
        let coversBackdrop: Bool
        if case .nativeGrade(_, let u)? = draws.first { coversBackdrop = u.opacity == 1 }
        else { coversBackdrop = items.first.map { isOpaqueBase($0, size: size) } ?? false }
        if coversBackdrop {
            pass.colorAttachments[0].loadAction = .dontCare
        } else {
            pass.colorAttachments[0].loadAction = .clear
            let a = background.alpha
            pass.colorAttachments[0].clearColor = MTLClearColor(red: background.red * a, green: background.green * a,
                                                                 blue: background.blue * a, alpha: a)
        }
        let hasNativeGrades = draws.contains { if case .nativeGrade = $0 { return true }; return false }
        let hasBlur = draws.contains { if case .blurred = $0 { return true }; return false }
        let device = context.device
        let quantize = output != nil
        let blend = try Self.normalPipeline(device, blend: true, quantize: quantize)
        let base = coversBackdrop ? try Self.normalPipeline(device, blend: false, quantize: quantize) : blend
        let gradedBlend = hasNativeGrades ? try Self.normalPipeline(device, blend: true, nativeGrade: true, quantize: quantize) : blend
        let blurred = hasBlur ? try BlurEffect.layerPipeline(device, quantize: quantize) : blend
        let gradedBase = coversBackdrop && hasNativeGrades
            ? try Self.normalPipeline(device, blend: false, nativeGrade: true, quantize: quantize) : gradedBlend
        let quantizer = try quantize ? Self.quantizePipeline(device) : nil
        guard let encoder = context.commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw KinemaError("Couldn't start a GPU layer pass.")
        }
        encoder.setFragmentSamplerState(device.linearSampler, index: 0)
        let full = MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height)
        for (index, draw) in draws.enumerated() {
            switch draw {
            case .placed(let texture, let u, let coverage):
                encoder.setScissorRect(coverage ?? full)
                encoder.setRenderPipelineState(index == 0 ? base : blend)
                encoder.setFragmentTexture(texture, index: 0)
                Self.setUniforms(u, on: encoder)
            case .nativeGrade(let planes, let u):
                encoder.setScissorRect(full)
                encoder.setRenderPipelineState(index == 0 ? gradedBase : gradedBlend)
                for (plane, texture) in planes.enumerated() { encoder.setFragmentTexture(texture, index: plane) }
                Self.setUniforms(u, on: encoder)
            case .blurred(let texture, let u):
                encoder.setScissorRect(full)
                encoder.setRenderPipelineState(blurred)
                encoder.setFragmentTexture(texture, index: 0)
                Self.setUniforms(u, on: encoder)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if let quantizer {
            encoder.setScissorRect(full)
            encoder.setRenderPipelineState(quantizer)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
    }

    private static func setUniforms<T>(_ uniforms: T, on encoder: any MTLRenderCommandEncoder) {
        withUnsafeBytes(of: uniforms) { bytes in
            if let base = bytes.baseAddress { encoder.setFragmentBytes(base, length: bytes.count, index: 0) }
        }
    }

    private func visible(_ items: [CompositionItem], size: PixelSize) -> ArraySlice<CompositionItem> {
        let first = items.lastIndex { isOpaqueBase($0, size: size) }
        return items[(first ?? items.startIndex)...]
    }

    private func composite(_ composition: FrameComposition, items: ArraySlice<CompositionItem>) throws -> any MTLTexture {
        var picture: (any MTLTexture)?
        // Even when the first opaque layer is at index zero, omit its covered backdrop.
        if let first = items.first, !isOpaqueBase(first, size: composition.size) {
            picture = try solid(composition.background)
        }
        var matte: (any MTLTexture)?
        for index in items.indices {
            let item = items[index]
            let next = index + 1
            let suppliesMatte = next < items.endIndex && usesMatte(items[next])
            switch item {
            case .layer(let layer):
                let result = try place(layer, over: picture, modelSize: composition.size, matte: matte, isolate: suppliesMatte)
                picture = result.picture
                matte = result.isolated
            case .transition(let value):
                let from = try side(value.from, modelSize: composition.size, matte: matte)
                let to = try side(value.to, modelSize: composition.size, matte: matte)
                let implementation = VideoTransitions.transition(for: value.typeID) ?? CrossDissolve()
                let result = try implementation.render(from: from, to: to, progress: value.progress, params: value.params, in: context)
                let layer = CompositionLayer(clipID: value.transitionID, source: .adjustment, sourceSize: composition.size)
                picture = try transform(result, layer: layer, backdrop: picture, modelSize: composition.size)
                matte = suppliesMatte ? result : nil
            }
        }
        if let picture { return picture }
        return try solid(composition.background)
    }

    private func gradedLayer(_ layer: CompositionLayer) throws -> (any MTLTexture)? {
        if layer.opacity > 0, case .media(let request) = layer.source, let frame = sources[request],
           let first = layer.effects.first, let correction = PrimaryCorrection(first) {
            let input = try SourceConversion(frame, device: context.device)
            let size = try scaled(layer.sourceSize)
            if input.canFuse, input.size == size {
                let graded = try context.run(pipeline("kinema_source_grade"), inputs: input.planes,
                                             uniforms: correction.uniforms(for: input), width: size.width, height: size.height)
                return try applyEffects(layer.effects.dropFirst(), to: graded)
            }
        }
        guard let input = try source(for: layer, backdrop: nil) else { return nil }
        return try applyEffects(layer.effects[...], to: input)
    }

    private func isOpaqueBase(_ item: CompositionItem, size: PixelSize) -> Bool {
        guard !size.isEmpty, case .layer(let layer) = item, layer.opacity >= 1, layer.geometry == .identity, layer.sourceSize == size,
              layer.blendMode == .normal, layer.effects.allSatisfy({ effect(for: $0) == nil }) else { return false }
        switch layer.source {
        case .solid(let color): return color.alpha >= 1
        case .media(let request):
            guard let format = sources[request]?.pixelFormat else { return false }
            switch format {
            case PixelFormats.yuv8, PixelFormats.yuv10, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: return true
            default: return false
            }
        default: return false
        }
    }

    private func usesMatte(_ item: CompositionItem) -> Bool {
        func needs(_ layer: CompositionLayer?) -> Bool {
            layer?.effects.contains { $0.typeID == "matte.track" && effect(for: $0) != nil } ?? false
        }
        switch item {
        case .layer(let layer): return needs(layer)
        case .transition(let value): return needs(value.from) || needs(value.to)
        }
    }

    private func side(_ layer: CompositionLayer?, modelSize: PixelSize, matte: (any MTLTexture)?) throws -> any MTLTexture {
        if let layer, let result = try place(layer, over: nil, modelSize: modelSize, matte: matte, isolate: false).picture {
            return result
        }
        return try solid(.clear)
    }

    private func place(_ layer: CompositionLayer, over backdrop: (any MTLTexture)?, modelSize: PixelSize,
                       matte: (any MTLTexture)?, isolate: Bool) throws -> (picture: (any MTLTexture)?, isolated: (any MTLTexture)?) {
        guard let input = try source(for: layer, backdrop: backdrop) else { return (backdrop, nil) }
        let adjustment = layer.source == .adjustment
        if let matte { context.trackMatte = matteMapping(matte, for: layer, modelSize: modelSize, adjustment: adjustment) }
        defer { context.trackMatte = nil }
        let result = try applyEffects(layer.effects[...], to: input)
        if adjustment && result === input { return (backdrop, nil) }
        let composed = try transform(result, layer: layer, backdrop: backdrop, modelSize: modelSize, adjustment: adjustment)
        let isolated = isolate && !adjustment
            ? (backdrop == nil ? composed : try transform(result, layer: layer, backdrop: nil, modelSize: modelSize))
            : nil
        return (composed, isolated)
    }

    private func source(for layer: CompositionLayer, backdrop: (any MTLTexture)?) throws -> (any MTLTexture)? {
        guard layer.opacity > 0, !layer.sourceSize.isEmpty else { return nil }
        let input: any MTLTexture
        switch layer.source {
        case .media(let request):
            guard let frame = sources[request] else { return nil }
            input = try media(frame, nominalSize: layer.sourceSize)
        case .solid(let color):
            let size = try scaled(layer.sourceSize)
            input = try solid(color, size: size)
        case .title(let document):
            input = try titles.texture(for: document, size: scaled(layer.sourceSize), device: context.device)
        case .nested(let nested):
            let inner = EffectContext(device: context.device, commandBuffer: context.commandBuffer,
                                      frameSize: try scaled(nested.size), renderScale: context.renderScale, time: nested.time)
            defer { context.inheritTextures(from: inner) }
            let encoder = CompositionEncoder(context: inner, sources: sources, titles: titles)
            input = try encoder.composite(nested, items: encoder.visible(nested.items, size: nested.size))
        case .adjustment:
            guard let backdrop else { return nil }
            input = backdrop
        }
        return input
    }

    private func applyEffects(_ effects: ArraySlice<ResolvedEffect>, to input: any MTLTexture) throws -> any MTLTexture {
        var result = input
        for resolution in effects {
            if let effect = effect(for: resolution) {
                if result.pixelFormat != RenderDevice.workingFormat {
                    result = try context.run(context.device.pipeline(fragment: "kinema_copy_fragment", source: ""), inputs: [result])
                }
                result = try effect.render(result, params: resolution.params, in: context)
            }
        }
        return result
    }

    private func matteMapping(_ matte: any MTLTexture, for layer: CompositionLayer, modelSize: PixelSize,
                              adjustment: Bool) -> TrackMatteEffect.Backdrop {
        if adjustment { return .init(texture: matte, xAxis: SIMD2(1, 0), yAxis: SIMD2(0, 1), origin: .zero) }
        let g = layer.geometry
        let size = SIMD2(Float(max(modelSize.width, 1)), Float(max(modelSize.height, 1)))
        let r = g.rotation.truncatingRemainder(dividingBy: 360) * (.pi / 180)
        let xAxis = SIMD2(Float(cos(r)), Float(sin(r))) * Float(g.scaleX * Double(layer.sourceSize.width)) / size
        let yAxis = SIMD2(-Float(sin(r)), Float(cos(r))) * Float(g.scaleY * Double(layer.sourceSize.height)) / size
        let origin = SIMD2(Float(g.positionX), Float(g.positionY)) - Float(g.anchorX) * xAxis - Float(g.anchorY) * yAxis
        return .init(texture: matte, xAxis: xAxis, yAxis: yAxis, origin: origin)
    }

    private func effect(for effect: ResolvedEffect) -> (any VideoEffect)? {
        guard let implementation = VideoEffects.effect(for: effect.typeID), !implementation.isIdentity(effect.params) else { return nil }
        return implementation
    }

    private func media(_ frame: VideoFrame, nominalSize: PixelSize) throws -> any MTLTexture {
        let source = try SourceConversion(frame, device: context.device)
        return try source.texture(at: scaled(nominalSize), in: context)
    }

    private func scaled(_ size: PixelSize) throws -> PixelSize {
        guard Double(size.width) * context.renderScale <= 16_384, Double(size.height) * context.renderScale <= 16_384 else {
            throw KinemaError("A layer is too large to render at this scale.")
        }
        return size.isEmpty ? PixelSize(width: 2, height: 2) : size.scaled(by: context.renderScale)
    }

    private func transform(_ input: any MTLTexture, layer: CompositionLayer, backdrop: (any MTLTexture)?,
                           modelSize: PixelSize, adjustment: Bool = false) throws -> any MTLTexture {
        let g = layer.geometry
        let size = context.frameSize
        if backdrop == nil, g == .identity, layer.sourceSize == modelSize, layer.opacity >= 1,
           input.width == size.width, input.height == size.height { return input }

        guard let (texture, uniforms) = try placement(input, layer: layer, modelSize: modelSize,
                                                      hasBackdrop: backdrop != nil, adjustment: adjustment)
        else {
            if let backdrop { return backdrop }
            return try solid(.clear)
        }
        return try context.run(pipeline("kinema_layer"), inputs: [texture, backdrop ?? texture], uniforms: uniforms,
                               width: size.width, height: size.height)
    }

    private func placement(_ input: any MTLTexture, layer: CompositionLayer, modelSize: PixelSize,
                           hasBackdrop: Bool = false, adjustment: Bool = false) throws -> ((any MTLTexture), Placement)? {
        let g = layer.geometry
        let width = Double(layer.sourceSize.width) * g.scaleX
        let height = Double(layer.sourceSize.height) * g.scaleY
        let modelWidth = Double(max(modelSize.width, 1))
        let modelHeight = Double(max(modelSize.height, 1))
        let size = context.frameSize
        guard width.isFinite, height.isFinite, abs(width) > 1e-8, abs(height) > 1e-8, g.rotation.isFinite,
              g.positionX.isFinite, g.positionY.isFinite, g.anchorX.isFinite, g.anchorY.isFinite else { return nil }
        let angle = g.rotation.truncatingRemainder(dividingBy: 360) * (.pi / 180)
        let sine = sin(angle), cosine = cos(angle)
        let matrix = SIMD4<Float>(Float(cosine * modelWidth / width), Float(sine * modelHeight / width),
                                  Float(-sine * modelWidth / height), Float(cosine * modelHeight / height))
        let position = SIMD2(Float(g.positionX), Float(g.positionY))
        let translation = SIMD2(Float(g.anchorX) - matrix.x * position.x - matrix.y * position.y,
                                Float(g.anchorY) - matrix.z * position.x - matrix.w * position.y)
        let coverageX = hypot(cosine * Double(size.width) / modelWidth, sine * Double(size.height) / modelHeight)
        let coverageY = hypot(sine * Double(size.width) / modelWidth, cosine * Double(size.height) / modelHeight)
        let projectedWidth = abs(width) * coverageX
        let projectedHeight = abs(height) * coverageY
        let desired = PixelSize(width: max(1, Int(min(projectedWidth.rounded(.up), Double(input.width)))),
                                height: max(1, Int(min(projectedHeight.rounded(.up), Double(input.height)))))
        let texture = try context.reduce(input, toward: desired, limit: 1.35)
        let uniforms = Placement(matrix: matrix,
                                 crop: SIMD4(Float(max(0, g.cropLeft)), Float(max(0, g.cropTop)),
                                             Float(1 - max(0, g.cropRight)), Float(1 - max(0, g.cropBottom))),
                                 translation: translation, opacity: Float(min(layer.opacity, 1)),
                                 blend: Self.blendIndex[layer.blendMode] ?? 0,
                                 cubic: projectedWidth > Double(texture.width) * 1.001 || projectedHeight > Double(texture.height) * 1.001 ? 1 : 0,
                                 hasBackdrop: hasBackdrop ? 1 : 0, adjustment: adjustment ? 1 : 0)
        return (texture, uniforms)
    }

    private static let blendIndex = Dictionary(uniqueKeysWithValues: BlendMode.allCases.enumerated().map { ($0.element, UInt32($0.offset)) })

    private func pipeline(_ name: String, format: MTLPixelFormat = RenderDevice.workingFormat) throws -> any MTLRenderPipelineState {
        try context.device.pipeline(fragment: name, source: LayerShaders.source, format: format)
    }

    private func solid(_ color: RGBAColor, size: PixelSize? = nil) throws -> any MTLTexture {
        try context.run(pipeline("kinema_solid"), inputs: [], uniforms: color.renderVector, width: size?.width, height: size?.height)
    }
}

extension EffectContext {
    /// Reduces each axis in area-filtered stages with footprints no wider than two source pixels.
    func reduce(_ texture: any MTLTexture, toward size: PixelSize, limit: Double = 1.01) throws -> any MTLTexture {
        var input = texture
        while Double(input.width) > Double(size.width) * limit || Double(input.height) > Double(size.height) * limit {
            let width = min(input.width, max(size.width, (input.width + 1) / 2))
            let height = min(input.height, max(size.height, (input.height + 1) / 2))
            let ratio = SIMD2(Float(input.width) / Float(width), Float(input.height) / Float(height))
            let area = try device.pipeline(fragment: "kinema_area", source: LayerShaders.source)
            input = try run(area, inputs: [input], uniforms: ratio, width: width, height: height)
        }
        return input
    }
}
