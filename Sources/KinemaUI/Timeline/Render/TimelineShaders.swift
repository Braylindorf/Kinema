// OWNER: Timeline workstream. The clip area's Metal shaders, compiled once at first use (Metal source in a
// Swift string, like every Kinema shader). Three instanced pipelines draw a whole frame:
//   shapes    — rounded rects (lanes, clip bodies, outlines, badges), capsule segments (rubber bands,
//               fade lines, snap and razor lines), half-plane wedges (fade shading) and diamonds
//               (keyframes), anti-aliased by signed distance;
//   sprites   — textured quads from the label atlas (alpha mask, tinted) or the thumbnail atlas;
//   waveforms — one quad per audio clip; the fragment reads that clip's min/max column for its pixel.
// Every instance carries a clip rectangle so the video and audio groups never draw over each other.
import simd

/// Swift mirrors of the shader structs. Field order and sizes match the Metal declarations exactly
/// (a test checks the strides).
struct TimelineUniforms {
    var size: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
}

struct ShapeInstance {
    /// Bounding box x0 y0 x1 y1 in device pixels.
    var rect: SIMD4<Float>
    /// Premultiplied colors.
    var fill: SIMD4<Float>
    var stroke: SIMD4<Float>
    var clip: SIMD4<Float>
    /// Segment / wedge endpoints (x0 y0 x1 y1).
    var line: SIMD4<Float> = .zero
    var radius: Float = 0
    var strokeWidth: Float = 0
    /// 0 rounded rect, 1 capsule segment, 2 wedge (rect ∩ the side of `line` to its left), 3 diamond.
    var kind: Int32 = 0
    var halfWidth: Float = 0
}

struct SpriteInstance {
    var rect: SIMD4<Float>
    /// Texture coordinates u0 v0 u1 v1.
    var uv: SIMD4<Float>
    /// Premultiplied tint (labels) or opacity in `.w` (thumbnails).
    var color: SIMD4<Float>
    var clip: SIMD4<Float>
}

struct WaveInstance {
    var rect: SIMD4<Float>
    var clip: SIMD4<Float>
    var color: SIMD4<Float>
    /// Device x of column 0's left edge, and device pixels per column (negative for reversed clips).
    var x0: Float
    var columnWidth: Float
    var offset: Int32
    var count: Int32
    var midY: Float
    var halfHeight: Float
    var pad0: Float = 0
    var pad1: Float = 0
}

enum TimelineShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms { float2 size; float2 pad; };

    struct Shape {
        float4 rect; float4 fill; float4 stroke; float4 clip; float4 line;
        float radius; float strokeWidth; int kind; float halfWidth;
    };
    struct Sprite { float4 rect; float4 uv; float4 color; float4 clip; };
    struct Wave {
        float4 rect; float4 clip; float4 color;
        float x0; float columnWidth; int offset; int count; float midY; float halfHeight; float pad0; float pad1;
    };

    struct ShapeOut { float4 position [[position]]; float2 pixel; uint instance [[flat]]; };
    struct SpriteOut { float4 position [[position]]; float2 uv; uint instance [[flat]]; };

    static float2 corner(float4 rect, uint vid, float grow) {
        float2 a = rect.xy - grow; float2 b = rect.zw + grow;
        return float2((vid & 1) ? b.x : a.x, (vid & 2) ? b.y : a.y);
    }
    static float4 ndc(float2 pixel, constant Uniforms& u) {
        return float4(pixel.x / u.size.x * 2.0 - 1.0, 1.0 - pixel.y / u.size.y * 2.0, 0, 1);
    }
    static bool outside(float2 p, float4 clip) {
        return p.x < clip.x || p.y < clip.y || p.x >= clip.z || p.y >= clip.w;
    }

    vertex ShapeOut timeline_shape_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                          const device Shape* shapes [[buffer(0)]], constant Uniforms& u [[buffer(1)]]) {
        Shape s = shapes[iid];
        float2 p = corner(s.rect, vid, 1.0 + s.halfWidth);
        ShapeOut out; out.position = ndc(p, u); out.pixel = p; out.instance = iid; return out;
    }

    fragment float4 timeline_shape_fragment(ShapeOut in [[stage_in]], const device Shape* shapes [[buffer(0)]]) {
        Shape s = shapes[in.instance];
        float2 p = in.pixel;
        if (outside(p, s.clip)) discard_fragment();
        if (s.kind == 1) {
            float2 a = s.line.xy; float2 b = s.line.zw; float2 pa = p - a; float2 ba = b - a;
            float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-4), 0.0, 1.0);
            float d = length(pa - ba * h) - s.halfWidth;
            return s.fill * clamp(0.5 - d, 0.0, 1.0);
        }
        float2 c = (s.rect.xy + s.rect.zw) * 0.5;
        float2 half_ = (s.rect.zw - s.rect.xy) * 0.5;
        if (s.kind == 3) {
            float2 q = abs(p - c);
            float d = (q.x + q.y - half_.x) * 0.70710678;
            float inner = clamp(0.5 - (d + s.strokeWidth), 0.0, 1.0);
            float total = clamp(0.5 - d, 0.0, 1.0);
            return s.fill * inner + s.stroke * (total - inner);
        }
        float2 q = abs(p - c) - (half_ - s.radius);
        float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - s.radius;
        float total = clamp(0.5 - d, 0.0, 1.0);
        if (s.kind == 2) {
            float2 a = s.line.xy; float2 b = s.line.zw;
            float side = ((b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)) / max(length(b - a), 1e-4);
            return s.fill * total * clamp(0.5 - side, 0.0, 1.0);
        }
        float inner = s.strokeWidth > 0 ? clamp(0.5 - (d + s.strokeWidth), 0.0, 1.0) : total;
        return s.fill * inner + s.stroke * (total - inner);
    }

    vertex SpriteOut timeline_sprite_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                            const device Sprite* sprites [[buffer(0)]], constant Uniforms& u [[buffer(1)]]) {
        Sprite s = sprites[iid];
        float2 p = corner(s.rect, vid, 0.0);
        SpriteOut out; out.position = ndc(p, u);
        out.uv = float2((vid & 1) ? s.uv.z : s.uv.x, (vid & 2) ? s.uv.w : s.uv.y);
        out.instance = iid; return out;
    }

    fragment float4 timeline_label_fragment(SpriteOut in [[stage_in]], const device Sprite* sprites [[buffer(0)]],
                                            texture2d<float> atlas [[texture(0)]]) {
        Sprite s = sprites[in.instance];
        if (outside(in.position.xy, s.clip)) discard_fragment();
        constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
        return s.color * atlas.sample(nearest, in.uv).r;
    }

    fragment float4 timeline_thumbnail_fragment(SpriteOut in [[stage_in]], const device Sprite* sprites [[buffer(0)]],
                                                texture2d<float> atlas [[texture(0)]]) {
        Sprite s = sprites[in.instance];
        if (outside(in.position.xy, s.clip)) discard_fragment();
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        float4 c = atlas.sample(linear, in.uv);
        return float4(c.rgb * s.color.rgb, 1.0) * s.color.a;
    }

    vertex ShapeOut timeline_wave_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                         const device Wave* waves [[buffer(0)]], constant Uniforms& u [[buffer(1)]]) {
        Wave w = waves[iid];
        float2 p = corner(w.rect, vid, 0.0);
        ShapeOut out; out.position = ndc(p, u); out.pixel = p; out.instance = iid; return out;
    }

    fragment float4 timeline_wave_fragment(ShapeOut in [[stage_in]], const device Wave* waves [[buffer(0)]],
                                           const device float2* columns [[buffer(1)]]) {
        Wave w = waves[in.instance];
        float2 p = in.pixel;
        if (outside(p, w.clip)) discard_fragment();
        int column = int(floor((p.x - w.x0) / w.columnWidth));
        if (column < 0 || column >= w.count) discard_fragment();
        float2 mm = columns[w.offset + column];
        float top = w.midY - mm.y * w.halfHeight;
        float bottom = w.midY - mm.x * w.halfHeight;
        // At least one pixel tall, so silence still reads as a line.
        float centre = (top + bottom) * 0.5;
        float extent = max((bottom - top) * 0.5, 0.5);
        float d = abs(p.y - centre) - extent;
        return w.color * clamp(0.5 - d, 0.0, 1.0);
    }
    """
}
