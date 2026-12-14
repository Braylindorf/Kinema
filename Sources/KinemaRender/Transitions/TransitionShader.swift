enum TransitionShader {
    static let source = """
    struct TransitionUniforms {
        float4 border;
        float2 center, direction;
        float progress, feather, borderWidth, amount, angle, count, width;
        uint kind, reverse;
    };

    constexpr sampler transitionZero(address::clamp_to_zero, filter::linear);
    static bool inside(float2 p) { return all(p >= 0.0) && all(p < 1.0); }
    static float4 slideOver(float4 f, float4 b) { return f + b * (1.0 - f.a); }

    static float4 wipe(float4 a, float4 b, float threshold, constant TransitionUniforms &u) {
        float aa = max(fwidth(threshold), 1e-5);
        float spread = max(u.feather, aa);
        float signedDistance = mix(-spread, 1.0 + spread, u.progress) - threshold;
        float4 picture = mix(a, b, smoothstep(-spread, spread, signedDistance));
        if (u.borderWidth > 0.0) {
            float width = u.borderWidth * 0.5;
            float edge = 1.0 - smoothstep(max(width - aa, 0.0), width + aa, abs(signedDistance));
            picture = slideOver(kinema_premultiply(u.border) * edge, picture);
        }
        return picture;
    }

    static float2 rotateAt(float2 uv, float2 center, float aspect, float angle) {
        float2 scale = float2(aspect, 1.0);
        float2 d = (uv - center) * scale;
        float c = cos(angle), s = sin(angle);
        return center + float2(c * d.x - s * d.y, s * d.x + c * d.y) / scale;
    }

    static float4 pushSample(texture2d<float> a, texture2d<float> b, sampler s, float2 uv, float2 d, float t) {
        float2 to = uv - d * (1.0 - t);
        return inside(to) ? b.sample(s, to) : a.sample(s, uv + d * t);
    }

    fragment float4 kinema_transition(KinemaVertex in [[stage_in]], texture2d<float> a [[texture(0)]],
                                      texture2d<float> b [[texture(1)]], sampler s [[sampler(0)]],
                                      constant TransitionUniforms &u [[buffer(0)]]) {
        float2 uv = in.uv;
        float t = u.progress;
        float aspect = float(a.get_width()) / float(a.get_height());
        float2 aspectXY = float2(aspect, 1.0);
        float4 from = a.sample(s, uv), to = b.sample(s, uv);
        switch (u.kind) {
        case 0: return mix(from, to, t);
        case 1:
        case 2: {
            float4 dip = float4(float3(u.kind == 2), 1.0);
            return t < 0.5 ? mix(from, dip, 2.0 * t) : mix(dip, to, 2.0 * t - 1.0);
        }
        case 3: {
            float4 c = mix(from, to, t);
            c.rgb += min(from.rgb * t, to.rgb * (1.0 - t));
            return c;
        }
        case 4: {
            float4 f = kinema_unpremultiply(from), g = kinema_unpremultiply(to);
            float alpha = mix(from.a, to.a, t);
            float3 light = mix(kinema_to_linear(f.rgb) * f.a, kinema_to_linear(g.rgb) * g.a, t);
            return alpha > 0.0 ? float4(kinema_from_linear(light / alpha) * alpha, alpha) : float4(0.0);
        }
        case 5: {
            float span = dot(abs(u.direction), aspectXY);
            float threshold = 0.5 + dot((uv - 0.5) * aspectXY, u.direction) / span;
            return wipe(from, to, threshold, u);
        }
        case 6: {
            float2 p = (uv - 0.5) * aspectXY;
            // Two symmetric arms sweep away from the chosen radial axis.
            float phase = (atan2(p.x, -p.y) - u.angle) / 6.2831853;
            float threshold = abs(fract(phase + 0.5) - 0.5) * 2.0;
            return wipe(from, to, u.reverse ? 1.0 - threshold : threshold, u);
        }
        case 7: {
            float2 p = (uv - 0.5) * aspectXY;
            float angle = (atan2(p.x, -p.y) - u.angle) / 6.2831853;
            float threshold = fract(u.reverse ? -angle : angle);
            // Pixel derivative wraps across the seam. Use a bounded center-aware angular AA width.
            float angularAA = 0.5 / max(length(p) * float(a.get_height()) * 6.2831853, 24.0);
            float spread = max(u.feather, angularAA);
            float d = mix(-spread, 1.0 + spread, t) - threshold;
            float4 c = mix(from, to, smoothstep(-spread, spread, d));
            float border = u.borderWidth > 0.0 ? 1.0 - smoothstep(u.borderWidth * 0.5, u.borderWidth * 0.5 + angularAA, abs(d)) : 0.0;
            return slideOver(kinema_premultiply(u.border) * border, c);
        }
        case 8:
        case 9:
        case 10: {
            float2 p = abs(uv - u.center) * aspectXY;
            float2 extent = max(abs(u.center), abs(1.0 - u.center)) * aspectXY;
            float shape;
            if (u.kind == 8) shape = length(p) / max(length(extent), 1e-6);
            else if (u.kind == 9) shape = max(p.x / extent.x, p.y / extent.y);
            else shape = (p.x + p.y) / max(extent.x + extent.y, 1e-6);
            return wipe(from, to, shape, u);
        }
        case 11: {
            float span = dot(abs(u.direction), aspectXY);
            return wipe(from, to, abs(2.0 * dot((uv - 0.5) * aspectXY, u.direction) / span), u);
        }
        case 12: {
            float span = dot(abs(u.direction), aspectXY);
            float p = 0.5 + dot((uv - 0.5) * aspectXY, u.direction) / span;
            return wipe(from, to, fract(p * u.count), u);
        }
        case 13: {
            float2 p = uv * u.count, cell = floor(p);
            float parity = fmod(cell.x + cell.y, 2.0);
            float threshold = (parity + fract(p.x)) * 0.5;
            return wipe(from, to, threshold, u);
        }
        case 14: {
            float span = dot(abs(u.direction), aspectXY);
            float p = abs(2.0 * dot((uv - 0.5) * aspectXY, u.direction) / span);
            return wipe(from, to, pow(p, mix(3.0, 0.35, u.width)), u);
        }
        case 15: return pushSample(a, b, s, uv, u.direction, t);
        case 16: {
            float2 d = uv - u.direction * (1.0 - t);
            return inside(d) ? b.sample(s, d) : from;
        }
        case 17: {
            float2 axis = abs(u.direction);
            float2 d = uv + axis * (dot(uv - 0.5, axis) < 0.0 ? t * 0.5 : -t * 0.5);
            return (dot(d - 0.5, axis) * dot(uv - 0.5, axis) > 0.0) ? a.sample(s, d) : to;
        }
        case 18: {
            float2 d = u.center + (uv - u.center) / max(t, 1e-5);
            return inside(d) ? b.sample(s, d) : from;
        }
        case 19: {
            float4 sum = 0.0;
            float strength = u.amount * sin(t * 3.14159265) * 0.52;
            for (int i = 0; i < 13; ++i) {
                float scale = 1.0 - float(i) / 12.0 * strength;
                sum += mix(a.sample(s, u.center + (uv - u.center) * scale * (1.0 - t * 0.25)),
                           b.sample(s, u.center + (uv - u.center) * scale * (0.75 + t * 0.25)), t);
            }
            return sum / 13.0;
        }
        case 20:
            return mix(a.sample(s, rotateAt(uv, u.center, aspect, -t * u.angle)),
                       b.sample(s, rotateAt(uv, u.center, aspect, (1.0 - t) * u.angle)), t);
        case 21: {
            float4 sum = 0.0;
            float shutter = 0.30 * u.amount * sin(t * 3.14159265);
            for (int i = -6; i <= 6; ++i)
                sum += pushSample(a, b, s, uv, u.direction, saturate(t + shutter * float(i) / 6.0));
            return sum / 13.0;
        }
        case 22: {
            float p = 0.5 - dot(uv - 0.5, u.direction);
            float width = max(u.width * sin(t * 3.14159265), 1e-5);
            float d = (p - t) / width;
            if (d < -1.0) return to;
            if (d >= 1.0) return from;
            if (d < 0.0) return float4(to.rgb * (1.0 + 0.35 * d * (d + 1.0) * 4.0), to.a);
            float bend = asin(saturate(d)) * (2.0 / 3.14159265);
            float4 paper = a.sample(s, uv + u.direction * (bend - d) * width);
            return mix(float4(paper.rgb * (0.55 + 0.45 * d), paper.a), from, smoothstep(0.75, 1.0, d));
        }
        case 23: {
            float4 f = 0.0, g = 0.0;
            float radius = sin(t * 3.14159265) * u.amount * 0.09;
            for (uint i = 0; i < 16; ++i) {
                float theta = float(i) * 2.39996323;
                float2 d = float2(cos(theta), sin(theta)) * sqrt(float(i) / 15.0) * radius / aspectXY;
                f += a.sample(s, uv + d);
                g += b.sample(s, uv + d);
            }
            return mix(f, g, t) / 16.0;
        }
        }
        return from;
    }
    """
}
