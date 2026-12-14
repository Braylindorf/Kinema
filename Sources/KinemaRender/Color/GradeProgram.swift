import Foundation
import KinemaCore
import Metal
import PrismColorCore
import PrismColorMetal

/// Inline PrismColor's emitted operations between the editor's spatial effects.
/// Only program structure changes the shader. Control values stay in buffers.
struct GradeProgram {
    let lut: GradeLUT?
    let pipeline: any MTLRenderPipelineState
    let parameters: [SIMD4<Float>]
    let coefficients: any MTLBuffer
    var bytes: Int { coefficients.length + (lut?.tables.coefficients.length ?? 0) }

    init(descriptor: EffectDescriptor, stages: [GradeStage], grade: PrismGrade, lut: GradeLUT?, device: RenderDevice) throws {
        self.lut = lut
        var bindings = ""
        var params = [SIMD4<Float>]()
        for (i, spec) in descriptor.parameters.enumerated() {
            let value = grade.values[spec.id] ?? spec.defaultValue
            let rgb = spec.kind == .color
            bindings += "const float\(rgb ? "3" : "") p_\(spec.id) = u[\(i)].\(rgb ? "rgb" : "x");\n"
            let x = value.number ?? Double(value.choice ?? (value.bool == true ? 1 : 0))
            params.append(rgb ? SIMD4(SIMD3<Float>(grade.rgb(spec.id)), 0) : .init(Float(x), 0, 0, 0))
        }
        parameters = params
        var functions = ""
        var values = [Float]()
        var body = ""
        func emit(_ name: String, _ plan: [TransformStage]) throws {
            let program = try MetalProgram(TransformPlan(inputs: 3, stages: plan))
            functions += """
                inline float4 \(name)(float3 rgb, device const float *data) {
                    device const float *curves = data + \(values.count);
                    float4 v = float4(rgb, 0);
                    \(program.statements)
                    return v;
                }

                """
            values += program.coefficients
        }
        func apply(_ name: String, _ plan: [TransformStage]) throws {
            guard !plan.isEmpty else { return }
            try emit(name, plan)
            body += "c = \(name)(c, data).rgb;\n"
        }
        var exposed = false
        for stage in stages {
            switch stage.operation {
            case .parametersOnly: break
            case .exposure:
                if !exposed { try apply("expose", grade.exposure()) }
                exposed = true
            case .contrast: try apply("contrastGrade", [grade.contrast()])
            case .saturation: try apply("saturationGrade", [grade.saturation()])
            case .wheels: try apply("wheels", [grade.wheels()])
            case .gamma:
                try apply("gammaGrade", [.liftGammaGain(LiftGammaGain(masterGamma: grade["gamma"]))])
            case .levels:
                // Leave out-of-range values on untouched channels alone.
                let names = ["red", "green", "blue"]
                func changed(_ name: String) -> Bool {
                    stage.parameters.contains { $0.id.hasPrefix(name) && grade.values[$0.id] != $0.defaultValue }
                }
                if changed("master") {
                    try emit("masterLevels", [grade.levels(master: true)])
                    body += "c = mix(float3(p_masterOutBlack), float3(p_masterOutWhite), masterLevels(c, data).rgb);\n"
                }
                if names.contains(where: changed) {
                    try emit("channelLevels", [grade.levels(master: false)])
                    body += "float3 leveled = channelLevels(c, data).rgb;\n"
                    for (i, name) in names.enumerated() where changed(name) {
                        body += "c[\(i)] = mix(p_\(name)OutBlack, p_\(name)OutWhite, leveled[\(i)]);\n"
                    }
                }
            case .curves: try apply("curvesGrade", grade.curves())
            case .secondary:
                if grade["keyExposure"] == 0 && grade["keySaturation"] == 1 && grade["keyHue"] == 0
                    && grade.values["showMask"]?.bool != true { continue }
                try emit("qualify", [grade.qualifier()])
                try emit("secondaryLight", grade.exposure(secondary: true))
                try emit("secondarySat", [grade.saturation(secondary: true)])
                body += """
                    {
                        float m = qualify(c, data).a;
                        float3 adjusted = rotateHue(secondaryLight(c, data).rgb, p_keyHue / 360);
                        c = p_showMask != 0 ? float3(m) : mix(c, secondarySat(adjusted, data).rgb, m);
                    }

                    """
            case .key:
                try emit("keyMatte", [grade.key()])
                try emit("suppressSpill", [grade.spill()])
                body += GradeShader.key
            case .legalize:
                try emit("legalize", [.broadcastLegalize(BroadcastLegalizer(BroadcastLegal(bitDepth: 8, matrix: .bt709)))])
                body += "c = mix(c, legalize(c, data).rgb, p_amount);\n"
            case .falseColor: body += GradeShader.falseColor
            case .effect(let code): body += "{\n\(code)\n}\n"
            case .lut:
                if lut != nil { body += "c = mix(c, applyCube(float4(c,0), table, cubeData).rgb, p_intensity);\n" }
            }
        }
        if values.isEmpty { values.append(0) }
        guard let buffer = values.withUnsafeBytes({ data in
            data.baseAddress.flatMap { device.device.makeBuffer(bytes: $0, length: data.count, options: .storageModeShared) }
        }) else { throw KinemaError("Couldn't allocate the color parameters.") }
        coefficients = buffer
        let source = GradeShader.helpers + functions + (lut?.function ?? "") + """
            fragment half4 kinema_grade(KinemaVertex in [[stage_in]], texture2d<float> src [[texture(0)]],
                texture3d<float> table [[texture(1)]], sampler s [[sampler(0)]],
                constant float4 *u [[buffer(0)]], device const float *data [[buffer(1)]],
                device const float *cubeData [[buffer(2)]], constant float &renderScale [[buffer(3)]]) {
                float4 pixel = kinema_unpremultiply(src.read(uint2(in.position.xy)));
                float3 c = pixel.rgb;
                \(bindings)
                \(body)
                return half4(kinema_premultiply(float4(c, pixel.a)));
            }
            """
        pipeline = try device.pipeline(fragment: "kinema_grade", source: source)
    }

    func render(_ input: any MTLTexture, in context: EffectContext) throws -> any MTLTexture {
        let target = try context.makeTexture(width: input.width, height: input.height)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = context.commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw KinemaError("Couldn't start the color pass.")
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(input, index: 0)
        encoder.setFragmentSamplerState(context.device.linearSampler, index: 0)
        parameters.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { encoder.setFragmentBytes(base, length: bytes.count, index: 0) }
        }
        encoder.setFragmentBuffer(coefficients, offset: 0, index: 1)
        if let lut {
            encoder.setFragmentTexture(lut.tables.table, index: 1)
            encoder.setFragmentBuffer(lut.tables.coefficients, offset: 0, index: 2)
        }
        var scale = Float(context.renderScale)
        encoder.setFragmentBytes(&scale, length: MemoryLayout<Float>.size, index: 3)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return target
    }
}
