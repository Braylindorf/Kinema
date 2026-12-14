import KinemaCore

extension RGBAColor {
    var renderVector: SIMD4<Float> { SIMD4(Float(red), Float(green), Float(blue), Float(alpha)) }
}

enum LayerShaders {
    static let source = SourceConversion.shader + """

    // W3C Compositing and Blending Level 1, sections 10.1 and 10.2.
    static float blendLum(float3 c) { return dot(c, float3(0.30, 0.59, 0.11)); }
    static float blendSat(float3 c) { return max(c.r, max(c.g,c.b)) - min(c.r,min(c.g,c.b)); }
    static float3 setLum(float3 c, float l) {
        c += l - blendLum(c);
        float lo = min(c.r, min(c.g,c.b)), hi = max(c.r, max(c.g,c.b));
        if (lo < 0.0) c = l + (c - l) * l / max(l - lo, 1e-7);
        if (hi > 1.0) c = l + (c - l) * (1.0 - l) / max(hi - l, 1e-7);
        return c;
    }
    static float3 setSat(float3 c, float s) {
        float span = blendSat(c);
        return span > 0.0 ? (c - min(c.r, min(c.g,c.b))) * s / span : float3(0.0);
    }
    static float3 hardLight(float3 b, float3 s) {
        return select(2.0 * b * s, 1.0 - 2.0 * (1.0 - b) * (1.0 - s), s > 0.5);
    }
    static float3 blend(float3 b, float3 s, uint mode) {
        switch (mode) {
        case 1: return min(b, s);
        case 2: return b * s;
        case 3: return select(select(1.0 - min(1.0, (1.0 - b) / max(s, 1e-7)), 0.0, s <= 0.0), 1.0, b >= 1.0);
        case 4: return max(b + s - 1.0, 0.0);
        case 5: return max(b, s);
        case 6: return b + s - b * s;
        case 7: return select(select(min(1.0, b / max(1.0 - s, 1e-7)), 1.0, s >= 1.0), 0.0, b <= 0.0);
        case 8: return b + s;
        case 9: return hardLight(s, b);
        case 10: {
            float3 d = select(((16.0 * b - 12.0) * b + 4.0) * b, sqrt(max(b, 0.0)), b > 0.25);
            return b + (2.0 * s - 1.0) * select(b * (1.0 - b), d - b, s > 0.5);
        }
        case 11: return hardLight(b, s);
        case 12: return abs(b - s);
        case 13: return b + s - 2.0 * b * s;
        case 14: return setLum(setSat(s, blendSat(b)), blendLum(b));
        case 15: return setLum(setSat(b, blendSat(s)), blendLum(b));
        case 16: return setLum(s, blendLum(b));
        case 17: return setLum(b, blendLum(s));
        default: return s;
        }
    }
    static float4 over(float4 b, float4 s, uint mode) {
        if (!mode || s.a <= 0.0 || b.a <= 0.0) return s + b * (1.0 - s.a);
        float3 mixed = blend(b.rgb / b.a, s.rgb / s.a, mode);
        return float4(b.rgb * (1.0 - s.a) + s.rgb * (1.0 - b.a) + b.a * s.a * mixed,
                      s.a + b.a * (1.0 - s.a));
    }

    static float orderedDither(float2 position) {
        // Bayer, 1973: a centered, zero-mean 4x4 ordered threshold.
        uint2 p = uint2(position);
        uint2 bits = uint2(p.x ^ p.y, p.y);
        uint threshold = ((bits.x & 1) << 3) | ((bits.y & 1) << 2) | (bits.x & 2) | ((bits.y >> 1) & 1);
        return ((float(threshold) + 0.5) / 16.0 - 0.5) / 255.0;
    }
    static float4 quantize(float4 c, float2 position) {
        // Preserve premultiplication at the 8-bit boundary.
        float3 rgb = clamp(c.rgb + orderedDither(position) * c.a, 0.0, c.a);
        rgb = select(rgb, float3(c.a), c.rgb >= c.a);
        rgb = select(rgb, float3(0.0), c.rgb <= 0.0);
        return float4(rgb, c.a);
    }
    fragment float4 kinema_output(KinemaVertex in [[stage_in]], texture2d<float> picture [[texture(0)]],
                                 sampler s [[sampler(0)]]) {
        return quantize(picture.sample(s, in.uv), in.position.xy);
    }
    struct QuantizedLayers { float4 output [[color(1)]]; };
    fragment QuantizedLayers kinema_quantize_layers(KinemaVertex in [[stage_in]], half4 composite [[color(0)]]) {
        return { quantize(float4(composite), in.position.xy) };
    }
    fragment float4 kinema_source_output(KinemaVertex in [[stage_in]], texture2d<float, access::read> picture [[texture(0)]],
                                        texture2d<float, access::read> chroma [[texture(1)]], sampler s [[sampler(0)]],
                                        constant SourceUniforms &u [[buffer(0)]]) {
        return quantize(sourceColor(in.uv, picture, chroma, u), in.position.xy);
    }

    // Keys (1981), cubic convolution with a = -0.5 (Catmull–Rom).
    static float4 cubicWeights(float t) {
        return float4(t * (-0.5 + t * (1.0 - 0.5 * t)),
                      1.0 + t * t * (-2.5 + 1.5 * t),
                      t * (0.5 + t * (2.0 - 1.5 * t)),
                      t * t * (-0.5 + 0.5 * t));
    }
    static float4 bicubic(texture2d<float> pic, sampler s, float2 uv) {
        float2 size = float2(pic.get_width(), pic.get_height());
        float2 p = uv * size - 0.5, base = floor(p);
        float4 x = cubicWeights(p.x - base.x), y = cubicWeights(p.y - base.y);
        // Combine the two positive center taps with one hardware-linear lookup.
        float3 xs = float3(base.x - 1.0, base.x + x.z / (x.y + x.z), base.x + 2.0) + 0.5;
        float3 ys = float3(base.y - 1.0, base.y + y.z / (y.y + y.z), base.y + 2.0) + 0.5;
        float3 xw = float3(x.x, x.y + x.z, x.w), yw = float3(y.x, y.y + y.z, y.w);
        float4 result = 0.0;
        for (uint j = 0; j < 3; ++j)
            for (uint i = 0; i < 3; ++i)
                result += pic.sample(s, float2(xs[i], ys[j]) / size) * xw[i] * yw[j];
        float alpha = clamp(result.a, 0.0, 1.0);
        return float4(alpha > 0.0 ? result.rgb : float3(0.0), alpha);
    }

    fragment float4 kinema_area(KinemaVertex in [[stage_in]], texture2d<float> pic [[texture(0)]],
                               constant float2 &ratio [[buffer(0)]]) {
        uint2 size = uint2(pic.get_width(), pic.get_height());
        float2 lo = floor(in.position.xy) * ratio, hi = lo + ratio;
        int2 first = int2(floor(lo));
        float4 sum = 0.0;
        // Each pass footprints at most two source pixels wide, with up to three fractional taps.
        for (int j = 0; j < 3; ++j) {
            for (int i = 0; i < 3; ++i) {
                int2 xy = first + int2(i, j);
                float2 w = max(min(hi, float2(xy + 1)) - max(lo, float2(xy)), 0.0);
                sum += pic.read(min(uint2(xy), size - 1)) * w.x * w.y;
            }
        }
        return sum / (ratio.x * ratio.y);
    }

    struct LayerUniforms {
        float4 map;
        float4 crop;
        float2 translation;
        float opacity;
        uint mode, filter, hasBackground, adjustment;
    };
    static float4 placed(KinemaVertex in, texture2d<float> foreground, sampler s, constant LayerUniforms &u) {
        float2 uv = float2(dot(u.map.xy, in.uv), dot(u.map.zw, in.uv)) + u.translation;
        if (any(uv < u.crop.xy) || any(uv >= u.crop.zw)) return 0.0;
        return u.filter ? bicubic(foreground, s, uv) : foreground.sample(s, uv);
    }
    fragment float4 kinema_layer_over(KinemaVertex in [[stage_in]], texture2d<float> foreground [[texture(0)]],
                                     sampler s [[sampler(0)]], constant LayerUniforms &u [[buffer(0)]]) {
        return placed(in, foreground, s, u) * u.opacity;
    }
    fragment float4 kinema_layer(KinemaVertex in [[stage_in]], texture2d<float> foreground [[texture(0)]],
                                texture2d<float> background [[texture(1)]], sampler s [[sampler(0)]],
                                constant LayerUniforms &u [[buffer(0)]]) {
        float4 b = u.hasBackground ? background.sample(s, in.uv) : float4(0.0);
        float2 uv = float2(dot(u.map.xy, in.uv), dot(u.map.zw, in.uv)) + u.translation;
        if (any(uv < u.crop.xy) || any(uv >= u.crop.zw)) return b;
        float4 f = u.filter ? bicubic(foreground, s, uv) : foreground.sample(s, uv);
        if (u.adjustment) {
            if (u.mode) {
                float3 color = blend(kinema_unpremultiply(b).rgb, kinema_unpremultiply(f).rgb, u.mode);
                f = float4(color * f.a, f.a);
            }
            return mix(b, f, u.opacity);
        }
        return over(b, f * u.opacity, u.mode);
    }

    fragment float4 kinema_solid(KinemaVertex in [[stage_in]], constant float4 &color [[buffer(0)]]) {
        return kinema_premultiply(color);
    }
    """ + PrimaryCorrection.shader
}
