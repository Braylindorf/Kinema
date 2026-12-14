import KinemaCore

extension GradeStage {
    static let chroma = Self(
        "Chroma Key",
        [
            color("keyColor", "Key Color", .init(red: 0, green: 1, blue: 0)),
            slider("tolerance", "Tolerance", 0...1, 0.08),
            slider("softness", "Softness", 0...1, 0.12), slider("spill", "Spill Suppression", 0...1, 0.5),
            slider("edgeThin", "Edge Thin", -4...4, 0, "px"),
            slider("edgeFeather", "Edge Feather", 0...4, 0, "px"),
            slider("choke", "Matte Choke", -1...1), toggle("matteOnly", "Matte Only"),
            slider("amount", "Amount", 0...1, 1),
        ],
        .key)
    static let lumaKey = Self(
        "Luma Key",
        [
            slider("threshold", "Threshold", 0...1, 0.5), slider("softness", "Softness", 0...1, 0.1),
            toggle("invert", "Invert"), slider("amount", "Amount", 0...1, 1),
        ],
        """
        float y=kinema_luma(c);
        float m=p_softness==0 ? step(p_threshold,y) : smoothstep(p_threshold-.5*p_softness,p_threshold+.5*p_softness,y);
        pixel.a*=mix(1.0,p_invert!=0 ? 1-m:m,p_amount);
        """)
}
