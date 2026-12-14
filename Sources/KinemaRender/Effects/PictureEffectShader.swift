enum PictureEffectShader {
    static let source = """
    struct PictureUniforms {
        float4 a, b, color, endColor;
        float amount;
        uint kind, seed;
        float scale;
    };
    constexpr sampler pictureZero(address::clamp_to_zero, filter::linear);

    static uint pictureHash(uint x) {
        x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu;
        return x ^ (x >> 16);
    }
    static float noiseAt(uint2 p, uint phase) {
        return float(pictureHash(p.x * 0x9e3779b9u + p.y * 0x85ebca6bu + phase) & 0xFFFFFFu) / 16777216.0;
    }
    static float4 sourceOver(float4 foreground, float4 backdrop) { return foreground + backdrop * (1.0 - foreground.a); }
    static float sampledLuma(texture2d<float> pic, sampler s, float2 uv) {
        return kinema_luma(kinema_unpremultiply(pic.sample(s, uv)).rgb);
    }
    static float lineMask(float distance, float width) {
        return 1.0 - smoothstep(max(width - 0.5, 0.0), width + 0.5, distance);
    }
    static float maskCoverage(float signedDistance, float feather) {
        return feather > 0.0 ? 1.0 - smoothstep(-feather, 0.0, signedDistance) : step(signedDistance, 0.0);
    }

    fragment float4 kinema_glow_extract(KinemaVertex in [[stage_in]], texture2d<float> pic [[texture(0)]],
                                       sampler s [[sampler(0)]], constant float &threshold [[buffer(0)]]) {
        float4 c = pic.sample(s, in.uv);
        float luma = kinema_luma(kinema_unpremultiply(c).rgb);
        return c * smoothstep(threshold - 0.075, threshold + 0.075, luma);
    }

    fragment float4 kinema_picture_effect(KinemaVertex in [[stage_in]], texture2d<float> pic [[texture(0)]],
                                          texture2d<float> extra [[texture(1)]], sampler s [[sampler(0)]],
                                          constant PictureUniforms &u [[buffer(0)]]) {
        float2 uv = in.uv, size = float2(pic.get_width(), pic.get_height());
        float2 aspect = float2(size.x / size.y, 1.0);
        float2 px = 1.0 / size, p = uv * size;
        float4 original = pic.sample(s, uv);
        float4 straight = kinema_unpremultiply(original);
        float luma = kinema_luma(straight.rgb);
        float4 result = original;
        switch (u.kind) {
        case 0: result = float4(round(straight.rgb * u.a.x) / u.a.x * original.a, original.a); break;
        case 1: result = float4(float3(step(u.a.x, luma)) * original.a, original.a); break;
        case 2: result = pic.sample(s, (floor(p / u.a.x) + 0.5) * u.a.x / size); break;
        case 3: {
            float tl = sampledLuma(pic, s, uv + float2(-px.x, -px.y));
            float tr = sampledLuma(pic, s, uv + float2(px.x, -px.y));
            float bl = sampledLuma(pic, s, uv + float2(-px.x, px.y));
            float br = sampledLuma(pic, s, uv + float2(px.x, px.y));
            float dx = tr + br - tl - bl + 2.0 * (sampledLuma(pic, s, uv + float2(px.x,0)) - sampledLuma(pic, s, uv - float2(px.x,0)));
            float dy = bl + br - tl - tr + 2.0 * (sampledLuma(pic, s, uv + float2(0,px.y)) - sampledLuma(pic, s, uv - float2(0,px.y)));
            float edge = saturate(length(float2(dx, dy)) * 0.5);
            result.rgb = (u.a.x ? 1.0 - edge : edge) * original.a;
            break;
        }
        case 4: {
            float2 d = u.a.xy * u.a.z * px;
            result.rgb = (0.5 + (sampledLuma(pic, s, uv + d) - sampledLuma(pic, s, uv - d)) * 0.75) * original.a;
            break;
        }
        case 5: {
            float4 lights = extra.sample(s, uv);
            result = float4(original.rgb + lights.rgb * u.color.rgb * u.color.a * u.a.y,
                            max(original.a, saturate(lights.a * u.color.a * u.a.y)));
            break;
        }
        case 6: {
            float shade = extra.sample(pictureZero, uv - u.a.xy * px).a;
            result = sourceOver(original, kinema_premultiply(u.color) * shade);
            break;
        }
        case 7: {
            float expanded = original.a;
            for (uint i = 0; i < 12; ++i) {
                float theta = float(i) * (6.2831853 / 12.0);
                float2 offset = float2(cos(theta), sin(theta)) * px * u.a.x;
                expanded = max(expanded, pic.sample(pictureZero, uv + offset * 0.5).a);
                expanded = max(expanded, pic.sample(pictureZero, uv + offset).a);
            }
            result = original + kinema_premultiply(u.color) * max(expanded - original.a, 0.0);
            break;
        }
        case 8: {
            float r = length((uv - u.a.xy) * float2(1.4, 1.0));
            float weight = smoothstep(u.a.z, u.a.z + max(u.a.w, 1e-4), r) * u.color.a;
            result.rgb = mix(straight.rgb, u.color.rgb, weight) * original.a;
            break;
        }
        case 9:
        case 10: {
            uint2 cell = uint2(p / u.a.x);
            float3 n = noiseAt(cell, u.seed) - 0.5;
            if (u.a.z) n.gb = float2(noiseAt(cell, u.seed + 71u), noiseAt(cell, u.seed + 119u)) - 0.5;
            float rolloff = u.kind == 9 ? (0.25 + 0.75 * sin(saturate(luma) * 3.14159265)) : 1.0;
            result.rgb = (straight.rgb + n * u.a.y * rolloff) * original.a;
            break;
        }
        case 11: {
            float2 cell = float2(dot(p,u.a.xy), dot(p,float2(-u.a.y,u.a.x))) / u.a.z;
            float rad = sqrt(saturate(1.0 - luma)) * 0.67;
            float d = length(fract(cell) - 0.5);
            result.rgb = smoothstep(rad - 0.5 / u.a.z, rad + 0.5 / u.a.z, d) * original.a;
            break;
        }
        case 12: {
            float2 offset = u.a.xy * u.a.z * px;
            result.rgb = float3(kinema_unpremultiply(pic.sample(s, uv + offset)).r, straight.g,
                                kinema_unpremultiply(pic.sample(s, uv - offset)).b) * original.a;
            break;
        }
        case 13: {
            float row = floor(p.y / max(3.0 * u.scale, 1.0));
            float jitter = (noiseAt(uint2(0, uint(row)), u.seed) - 0.5) * u.a.y * 0.018;
            float4 tape = kinema_unpremultiply(pic.sample(s, uv + float2(jitter, 0.0)));
            float3 bleed = kinema_unpremultiply(pic.sample(s, uv + float2(jitter + 7.0 * u.scale * px.x, 0))).rgb;
            float scan = 0.97 + 0.03 * cos(row * 3.14159265);
            tape.rgb = mix(tape.rgb * scan, mix(kinema_luma(tape.rgb), bleed, 0.78), u.a.y * 0.5);
            tape.rgb += (noiseAt(uint2(p), u.seed) - 0.5) * u.a.y * 0.11;
            result = mix(original, kinema_premultiply(tape), u.a.y);
            break;
        }
        case 14: result = sourceOver(kinema_premultiply(u.color), original); break;
        case 15:
        case 24: {
            float2 arrow = (u.a.zw - u.a.xy) * aspect, d = (uv - u.a.xy) * aspect;
            float v = u.b.x ? length(d) / max(length(arrow), 1e-7) : dot(d, arrow) / max(dot(arrow, arrow), 1e-7);
            v = saturate(v);
            if (u.kind == 24) result = original * (1.0 - v);
            else result = sourceOver(mix(kinema_premultiply(u.color), kinema_premultiply(u.endColor), v), original);
            break;
        }
        case 16: {
            float2 d = abs(fract(p / u.a.x + 0.5) - 0.5) * u.a.x;
            result = sourceOver(kinema_premultiply(u.color) * lineMask(min(d.x, d.y), u.a.y * 0.5), original);
            break;
        }
        case 17: {
            uint2 cell = uint2(p / u.a.x);
            result = sourceOver(kinema_premultiply(((cell.x + cell.y) & 1) ? u.color : u.endColor), original);
            break;
        }
        case 18: {
            float2 d = (uv - u.a.xy) * aspect;
            float core = exp(-dot(d, d) * 180.0) + 0.1 * exp(-dot(d, d) * 5.0);
            float2 ghost = (uv - (0.5 + 0.75 * (0.5 - u.a.xy))) * aspect;
            float ring = exp(-pow((length(ghost) - 0.07) * 65.0, 2.0)) * 0.12;
            float flare = (core + ring) * u.a.z * u.color.a;
            result = float4(original.rgb + flare * u.color.rgb,
                            original.a + (1.0 - original.a) * saturate(flare));
            break;
        }
        case 19: {
            float2 margin = min(uv, 1.0 - uv);
            float coverage = 0.0;
            if (all(margin >= 0.05 - 0.5 * px)) {
                float2 d = abs(margin - 0.05) * size;
                coverage = lineMask(min(d.x, d.y), 0.5);
            }
            if (all(margin >= 0.1 - 0.5 * px)) {
                float2 d = abs(margin - 0.1) * size;
                coverage = max(coverage, lineMask(min(d.x, d.y), 0.5));
            }
            result = sourceOver(kinema_premultiply(u.color) * coverage, original);
            break;
        }
        case 20:
            straight.a = u.a.x == 1.0 ? 1.0 - straight.a : 1.0;
            result = kinema_premultiply(straight);
            break;
        case 21:
        case 22: {
            float2 d = abs((uv - u.a.xy) * aspect), extent = u.a.zw * aspect;
            float distance;
            if (u.kind == 21) {
                float r = min(u.b.x, min(extent.x, extent.y));
                float2 q = d - extent + r;
                distance = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
            } else {
                // Scaled radial distance has a stable zero at the ellipse boundary.
                distance = (length(d / max(extent, 1e-6)) - 1.0) * min(extent.x, extent.y);
            }
            float mask = all(extent > 0.0) ? maskCoverage(distance, u.b.y) : 0.0;
            result = original * (u.b.z ? 1.0 - mask : mask);
            break;
        }
        case 23: {
            float span = dot(abs(u.a.xy), aspect);
            float distance = dot((uv - 0.5) * aspect, u.a.xy) / span + 0.5;
            float edge = mix(-u.a.w, 1.0 + u.a.w, u.a.z);
            float mask = u.a.w > 0.0 ? smoothstep(edge - u.a.w, edge + u.a.w, distance) : step(edge, distance);
            result = original * mask;
            break;
        }
        }
        return mix(original, result, u.amount);
    }
    """
}
