// VisCommon.metal — shared header, PREPENDED (as text) to every shader source the engine compiles.
// Mirrors Sources/VisEngine/ShaderTypes.swift. Do not add kernels with side effects here.
#include <metal_stdlib>
using namespace metal;

struct FrameUniforms {
    float4 timeBeat;   // x time s, y beat, z phase in bar, w bpm
    float4 beatInfo;   // x beat fraction, y bar fraction, z quantum, w dt
    float4 bands;      // sub, low, mid, high
    float4 bands2;     // air, rms, peak, acid
    float4 perc;       // kick, snare, hat, acidSweepRate
    float4 viewport;   // xy render rect size px, zw 1/size
    float4 uvScale;    // xy rect size / texture size, zw texture size px
    float4 misc;       // x quality 0..2, y layer, z aspect, w scene time
};

struct SceneParams { float4 v[8]; };
inline float vis_param(constant SceneParams& p, int i) { return p.v[i >> 2][i & 3]; }

struct VisVertexOut {
    float4 position [[position]];
    float2 uv;         // 0..1 across the render rect, (0,0) = top-left
};

// Fullscreen triangle. The engine sets the viewport to the render rect, so uv spans the rect.
vertex VisVertexOut vis_fullscreen_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VisVertexOut o;
    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

constexpr sampler vis_linear_clamp(coord::normalized, address::clamp_to_edge, filter::linear);

// Render-rect UV (0..1) -> texture UV, clamped half a texel inside the rect so bilinear taps never
// read the stale area outside it (dynamic resolution renders into a sub-rect of a larger texture).
inline float2 vis_rect_uv(float2 uv, float4 uvScale) {
    float2 halfTexel = 0.5 / uvScale.zw;
    return clamp(uv * uvScale.xy, halfTexel, uvScale.xy - halfTexel);
}

inline float4 vis_sample_rect(texture2d<float> t, float2 uv, float4 uvScale) {
    return t.sample(vis_linear_clamp, vis_rect_uv(uv, uvScale));
}

inline float vis_luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

inline float3 vis_palette(float t, float3 a, float3 b, float3 c, float3 d) {
    return a + b * cos(6.28318 * (c * t + d));
}
