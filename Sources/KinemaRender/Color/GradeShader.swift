import PrismColorCore

enum GradeShader {
    static let helpers = """
        static float3 saturateBy(float3 c, float gain) {
            return mix(float3(kinema_luma(c)), c, gain);
        }
        // HSL hue and normalized saturation. Keep the source lightness and chroma for HDR excursions.
        static float3 hslOf(float3 c) {
            float high = max3(c.r,c.g,c.b), low = min3(c.r,c.g,c.b);
            float l = (high+low)*0.5, d = high-low;
            if (d <= 1e-7) return float3(0,0,l);
            float h = high == c.r ? (c.g-c.b)/d : high == c.g ? 2+(c.b-c.r)/d : 4+(c.r-c.g)/d;
            return float3(fract(h/6), d/max(1e-5,1-abs(2*l-1)),l);
        }
        static float3 hueRGB(float h) {
            return clamp(abs(fract(h + float3(0,2.0/3,1.0/3))*6-3)-1,0.0,1.0);
        }
        static float3 rotateHue(float3 c, float turns) {
            float lo=min3(c.r,c.g,c.b), hi=max3(c.r,c.g,c.b);
            return lo + (hi-lo)*hueRGB(hslOf(c).x+turns);
        }
        static float matteAt(float3 c,float3 key,float tol,float soft) {
            float d=distance(kinema_ycc(c).yz,kinema_ycc(key).yz);
            return soft>0 ? smoothstep(tol,tol+soft,d) : float(d>tol);
        }

        """

    // Prism produces a per-pixel matte. Thinning and feathering need adjacent
    // pixels and the timeline render scale, so they belong to the compositor.
    static let key = """
        float matte = keyMatte(c, data).a;
        if (p_edgeThin != 0 || p_edgeFeather != 0) {
            float2 texel = renderScale / float2(src.get_width(),src.get_height());
            float sum = 4 * matte, edge = matte;
            for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
                if (dx == 0 && dy == 0) continue;
                float2 delta = float2(dx,dy) * texel;
                if (p_edgeThin != 0) {
                    float4 n = kinema_unpremultiply(src.sample(s, in.uv + abs(p_edgeThin) * delta));
                    float m = n.a > 0 ? keyMatte(n.rgb, data).a : 0;
                    edge = p_edgeThin > 0 ? min(edge,m) : max(edge,m);
                }
                if (p_edgeFeather > 0) {
                    float4 n = kinema_unpremultiply(src.sample(s, in.uv + p_edgeFeather * delta));
                    float m = n.a > 0 ? keyMatte(n.rgb, data).a : 0;
                    sum += m * ((dx == 0 || dy == 0) ? 2 : 1);
                }
            }
            matte = saturate(edge + (p_edgeFeather > 0 ? sum / 16 - matte : 0));
        }
        c = mix(suppressSpill(c, data).rgb, c, matte);
        if (p_matteOnly != 0) { c = float3(pixel.a * matte); pixel.a = 1; }
        else pixel.a *= mix(1.0, matte, p_amount);
        """

    static let falseColor: String = {
        var code = "float signal = kinema_luma(kinema_to_linear(c)); float3 palette;\n"
        for band in VideoScopes.FalseColor.bands() {
            if let threshold = band.upperLimit {
                code += "if (signal \(threshold == 0 ? "<=" : "<") \(Float(threshold))f) "
            }
            let color = band.sRGB
            code += "palette = float3(\(color.x), \(color.y), \(color.z));"
            if band.upperLimit != nil { code += " else " }
        }
        return code + "c = mix(c, palette, p_amount);\n"
    }()
}
