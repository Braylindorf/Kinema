import Foundation
import KinemaCore

extension GradeStage {
    static let curves = Self(
        "RGB Curves",
        ["master", "red", "green", "blue"].map {
            ParameterSpec(
                id: $0, name: $0.capitalized, kind: .curve,
                defaultValue: .curve([.init(x: 0, y: 0), .init(x: 1, y: 1)]))
        },
        .curves)
    static let hueCurves = Self(
        "Hue & Saturation Curves",
        [
            ("hueSat", "Hue vs Saturation"), ("hueHue", "Hue vs Hue"), ("hueLuma", "Hue vs Luma"),
            ("lumaSat", "Luma vs Saturation"),
        ].map {
            ParameterSpec(
                id: $0.0, name: $0.1, kind: .curve,
                defaultValue: .curve([.init(x: 0, y: 0.5), .init(x: 1, y: 0.5)]))
        },
        .parametersOnly)

    private static let levelControls: [(String, String, ClosedRange<Double>, Double)] = [
        ("InBlack", "Input Black", 0...1, 0), ("InWhite", "Input White", 0...1, 1),
        ("Gamma", "Gamma", 0.1...5, 1),
        ("OutBlack", "Output Black", 0...1, 0), ("OutWhite", "Output White", 0...1, 1),
    ]
    static let levels = Self(
        "Levels",
        ["master", "red", "green", "blue"].flatMap { channel in
            levelControls.map { slider(channel + $0.0, channel.capitalized + " " + $0.1, $0.2, $0.3) }
        },
        .levels)
    static let hsl = Self(
        "HSL",
        [
            slider("hue", "Hue", -180...180, 0, "°"), slider("saturation", "Saturation", 0...2, 1),
            slider("lightness", "Lightness"), toggle("colorize", "Colorize"),
        ],
        """
        if(p_colorize!=0) {
            float l=hslOf(c).z;
            c=l+(hueRGB(p_hue/360)-.5)*max(0.0,1-abs(2*l-1))*min(p_saturation,1.0);
        } else {
            c=rotateHue(c,p_hue/360);
            float3 hsl=hslOf(c);
            c=mix(float3(hsl.z),c,p_saturation);
        }
        c=mix(c,float3(p_lightness>0 ? 1.0:0.0),abs(p_lightness));
        """)
    static let balance = Self(
        "Color Balance",
        ["shadows", "midtones", "highlights"].map { color($0, $0.capitalized, neutral) },
        """
        float y=saturate(kinema_luma(c));
        c+=(p_shadows-.5)*(1-y)*(1-y)+(p_midtones-.5)*4*y*(1-y)+(p_highlights-.5)*y*y;
        """)
    static let tint = Self(
        "Tint",
        [
            color("black", "Map Black To", .black), color("white", "Map White To", .white),
            slider("amount", "Amount", 0...1),
        ],
        """
        c=mix(c,mix(p_black,p_white,kinema_luma(c)),p_amount);
        """)
    static let monochrome = Self(
        "Channel Weights",
        [
            slider("red", "Red", -2...2, PrismGrade.weights.x), slider("green", "Green", -2...2, PrismGrade.weights.y),
            slider("blue", "Blue", -2...2, PrismGrade.weights.z), slider("amount", "Amount", 0...1),
        ],
        """
        c=mix(c,float3(dot(c,float3(p_red,p_green,p_blue))),p_amount);
        """)
    static let mixer = Self(
        "Channel Mixer",
        ["red", "green", "blue"].flatMap { out in
            ["Red", "Green", "Blue"].map {
                slider(out + $0, out.capitalized + " from " + $0, -2...2, out == $0.lowercased() ? 1 : 0)
            }
        },
        """
        c=float3(dot(c,float3(p_redRed,p_redGreen,p_redBlue)),dot(c,float3(p_greenRed,p_greenGreen,p_greenBlue)),
                 dot(c,float3(p_blueRed,p_blueGreen,p_blueBlue)));
        """)
    static let gamma = Self(
        "Gamma", [slider("gamma", "Gamma", 0.1...5, 1)], .gamma)
    static let replace = Self(
        "Change to Color",
        [
            color("from", "From", .init(red: 1, green: 0, blue: 0)),
            color("to", "To", .init(red: 0, green: 0, blue: 1)),
            slider("tolerance", "Tolerance", 0...1, 0.1),
            slider("softness", "Softness", 0...1, 0.1), slider("amount", "Amount", 0...1),
        ],
        """
        float w=1-matteAt(c,p_from,p_tolerance,p_softness);
        c+=p_amount*w*(p_to-p_from);
        """)
    static let look = Self(
        "Look",
        [
            .init(
                id: "look", name: "Look",
                kind: .choice([
                    "None", "Teal & Orange", "Bleach Bypass", "Warm Film", "Cool Night", "Toned Monochrome",
                ]),
                defaultValue: .choice(0), isAnimatable: false), slider("intensity", "Intensity", 0...1, 1),
        ],
        """
        float y=kinema_luma(c), w=smoothstep(.15,.85,y);
        float3 look=c;
        switch(int(p_look)) {
        case 1: look+=mix(float3(-.07,.04,.06),float3(.08,.02,-.06),w); break;
        case 2: look=mix(c,float3(y),.65)*1.25-.125; break;
        case 3: look=c*float3(.98,.94,.86)+float3(.055,.032,.028); break;
        case 4: look=c*float3(.55,.7,.94)+float3(.0,.005,.025); break;
        case 5: look=y+float3(-.012,.006,.04)*(1-w); break;
        }
        c=mix(c,look,p_intensity);
        """)
    static let limiter = Self(
        "Broadcast Safe", [slider("amount", "Amount", 0...1)],
        .legalize)
    static let falseColor = Self(
        "False Color", [slider("amount", "Amount", 0...1)],
        .falseColor)
    static let zebra = Self(
        "Zebra", [slider("threshold", "Threshold", 0...1, 0.9), slider("amount", "Amount", 0...1)],
        """
        float stripe=step(.5,fract((in.position.x+in.position.y)/max(2.0,12*renderScale)));
        if(kinema_luma(c)>=p_threshold) c=mix(c,float3(stripe,stripe,0),p_amount);
        """)
}
