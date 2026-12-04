// TestPattern.metal — built-in "PulseGeometry" test scene (exercises the pipeline; not show content).
// params: 0 speed, 1 segments, 2 hue, 3 pulse amount

fragment float4 vis_testpattern_fragment(VisVertexOut in [[stage_in]],
                                         constant FrameUniforms& f [[buffer(0)]],
                                         constant SceneParams& prm [[buffer(1)]]) {
    float speed = vis_param(prm, 0);
    float segments = max(3.0, vis_param(prm, 1));
    float hue = vis_param(prm, 2);
    float pulseAmt = vis_param(prm, 3);
    float t = f.timeBeat.x * speed;
    float aspect = f.misc.z;
    float2 p = (in.uv - 0.5) * float2(aspect, 1.0) * 2.0;

    // kaleidoscope fold
    float a = atan2(p.y, p.x) + t * 0.2;
    float r = length(p);
    float seg = 6.28318 / segments;
    a = abs(fmod(a + 100.0 * seg, seg) - seg * 0.5);
    p = float2(cos(a), sin(a)) * r;

    float beatFrac = f.beatInfo.x;
    float pulse = exp(-5.0 * beatFrac) * pulseAmt + f.perc.x * 0.5;
    int iters = 3 + int(f.misc.x) * 3;            // quality 0..2 -> 3..9 iterations
    float3 col = float3(0.0);
    for (int i = 0; i < iters; i++) {
        p = abs(p) / max(dot(p, p), 1e-3) - (0.85 + 0.1 * sin(t * 0.3 + f.bands.y));
        float ring = abs(fract(length(p) * 0.5 - f.timeBeat.y * 0.25) - 0.5);
        col += vis_palette(length(p) * 0.15 + hue + float(i) * 0.04 + f.timeBeat.z * 0.05,
                           float3(0.5), float3(0.5), float3(1.0), float3(0.0, 0.33, 0.67))
               * (0.03 + 0.05 * smoothstep(0.1, 0.0, ring));
    }
    // polygon rings that snap outwards on the beat
    float poly = abs(fract(r * 3.0 - beatFrac * 0.5) - 0.5);
    col += float3(0.9, 0.2, 1.0) * smoothstep(0.05, 0.0, poly) * (0.3 + pulse);
    col *= 0.55 + 0.6 * pulse;
    return float4(col, 1.0);
}
