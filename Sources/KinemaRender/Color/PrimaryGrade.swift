import KinemaCore

extension GradeStage {
    static let balanceWhite = Self(
        "Basic Correction", [slider("temperature", "Temperature"), slider("tint", "Tint")],
        .exposure)
    static let exposure = Self(
        "Basic Correction", [slider("exposure", "Exposure", -6...6, 0, "stops")],
        .exposure)
    static let contrast = Self(
        "Basic Correction",
        [slider("contrast", "Contrast", -2...2), slider("pivot", "Pivot", 0...1, 0.5)],
        .contrast)
    static let brightness = Self(
        "Basic Correction", [slider("brightness", "Brightness")], .parametersOnly)
    static let tone = Self(
        "Basic Correction",
        ["highlights", "shadows", "whites", "blacks"].map { slider($0, $0.capitalized) },
        """
        float y=saturate(kinema_luma(c));
        c+=0.5*(p_shadows*(1-smoothstep(0.0,0.65,y))*smoothstep(0.0,0.18,y)
              + p_highlights*smoothstep(.35,.82,y)*(1-smoothstep(.82,1.0,y))
              + p_whites*smoothstep(.65,1.0,y) + p_blacks*(1-smoothstep(0.0,.35,y)));
        """)
    static let saturation = Self(
        "Basic Correction", [slider("saturation", "Saturation", 0...2, 1)],
        .saturation)
    static let vibrance = Self(
        "Basic Correction", [slider("vibrance", "Vibrance")],
        """
        c=saturateBy(c,1+p_vibrance*(1-saturate(hslOf(c).y)));
        """)
    static let creative = Self(
        "Creative",
        [
            slider("fade", "Faded Film", 0...1), slider("sharpen", "Sharpen", 0...2),
            color("shadowTint", "Shadow Tint", neutral),
            color("highlightTint", "Highlight Tint", neutral),
        ],
        """
        float y=saturate(kinema_luma(c));
        if (p_sharpen>0) {
            // Unsharp luma using an alpha-weighted cross so a transparent border adds no black fringe.
            float2 d=renderScale/float2(src.get_width(),src.get_height());
            float4 adjacent=src.sample(s,in.uv+float2(d.x,0))+src.sample(s,in.uv-float2(d.x,0))
                           +src.sample(s,in.uv+float2(0,d.y))+src.sample(s,in.uv-float2(0,d.y));
            if(adjacent.a>0) c+=p_sharpen*(kinema_luma(pixel.rgb)-kinema_luma(adjacent.rgb/adjacent.a));
        }
        c=mix(c,0.12+0.8*c,p_fade)+(p_shadowTint-.5)*(1-y)*(1-y)+(p_highlightTint-.5)*y*y;
        """)
    static let wheels = Self(
        "Color Wheels",
        ["lift", "gamma", "gain", "offset"].flatMap {
            [color($0, $0.capitalized, neutral), slider($0 + "Level", $0.capitalized + " Master")]
        },
        .wheels)
    static let secondary = Self(
        "HSL Secondary",
        [
            slider("hueLow", "Hue Start", 0...360, 0, "°"),
            slider("hueHigh", "Hue End", 0...360, 360, "°"),
            slider("satLow", "Minimum Saturation", 0...1),
            slider("satHigh", "Maximum Saturation", 0...1, 1),
            slider("lumaLow", "Minimum Luma", 0...1), slider("lumaHigh", "Maximum Luma", 0...1, 1),
            slider("softness", "Softness", 0...0.5, 0.05),
            slider("keyExposure", "Exposure", -4...4, 0, "stops"),
            slider("keySaturation", "Saturation", 0...2, 1),
            slider("keyHue", "Hue Shift", -180...180, 0, "°"), toggle("showMask", "Show Mask"),
        ],
        .secondary)
    static let vignette = Self(
        "Vignette",
        [
            slider("amount", "Amount"), slider("midpoint", "Midpoint", 0...1, 0.5),
            slider("roundness", "Roundness"), slider("feather", "Feather", 0...1, 0.5),
        ],
        """
        if(p_amount!=0) {
            float2 pos=abs(in.uv*2-1);
            pos.x*=mix(1.0,float(src.get_width())/src.get_height(),max(0.0,p_roundness));
            float radius=mix(length(pos),max(pos.x,pos.y),max(0.0,-p_roundness));
            float v=smoothstep(p_midpoint,p_midpoint+max(.001,p_feather),radius);
            c*=exp2(2*p_amount*v);
        }
        """)
    static let lut = Self(
        "LUT",
        [
            .init(
                id: "file", name: "Cube File", kind: .file(extensions: ["cube"]), defaultValue: .text(""),
                isAnimatable: false),
            slider("intensity", "Intensity", 0...1, 1),
        ],
        .lut)
}
