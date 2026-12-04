// SceneTunnel.metal — V4 Geometric tunnel / flythrough.
// Polygonal tunnel by inverse polar mapping (no raymarch): depth = 1 / n-gon radius. Rings advance at a
// fixed number of rings per beat (speed locked to BPM), the tunnel rotates by a fraction of a side on
// every phrase (8/16 bars, eased over one bar) plus a slow roll, the acid line twists it with depth.
// Kick: near side edges pulse; snare: a few far panels light up (small area); hats: sparkles on the joints.
// Flash safety (§1b + WCAG 2.x, see SceneCommon.metal), three layers:
//   STATIC  side edges (kick-pulsed, thin) + core glow — slow (phrase rotation, acid twist ±0.2 side at half
//           the acid phase rate: ≤ ~0.7 edge crossings/s per pixel): full contrast.
//   TRAVEL  rings, flat panels, snare panels — pass each pixel `rings/beat × BPM/60` times a second. Full
//           contrast while that is ≤ 1.2/s; from 1.8/s (u.c.x = 1) TRAVEL + DETAIL together add at most
//           ΔY 0.08 / Δ(R−G−B) 0.045 (linear) over STATIC, and rings soften into streaks.
//   DETAIL  panel sub-stripes (6× the ring rate) + hat sparkles — always ≤ ΔY 0.04 over TRAVEL.
// The WCAG limiter detects at ΔY 0.09 / Δq 0.05, so it never sees the flythrough as flashing.
// Cost (measured before the layer split, base M4, 1080p, p50/p99): ~0.7/1.0 ms. 4K ≈ 4×. The split adds two
// more grade + tonemaps and sRGB conversions (~10 pow per pixel; not re-measured, needs Instruments).
// Quality 0 drops the op-art panel sub-stripes and sparkles.
//
// params: 0 palette, 1 sides, 2 speed (index), 3 phraseBars, 4 lineWidth, 5 panels, 6 acidTwist,
//         7 kickPulse, 8 fog, 9 hue

struct TunnelU {
    float4 a;   // x rotation (rad), y travel (rings, wrapped mod 64), z snare seed, w snare hit 0..1
    float4 b;   // x palette offset, y hat sparkle, z kick env * pulse, w acid twist amount
    float4 c;   // x fast-layer amount 0..1 (ring passes/s: 0 ≤ 1.2, 1 ≥ 1.8), yzw unused
};

fragment float4 tunnel_fragment(VisVertexOut in [[stage_in]],
                                constant FrameUniforms& f [[buffer(0)]],
                                constant SceneParams& prm [[buffer(1)]],
                                constant FXMusic& m [[buffer(2)]],
                                constant TunnelU& u [[buffer(3)]]) {
    int pal = fx_pal_index(vis_param(prm, 0));
    float sides = clamp(vis_param(prm, 1), 3.0, 12.0);
    float lw = vis_param(prm, 4);
    float panels = vis_param(prm, 5);
    float fog = vis_param(prm, 8);
    float2 p = fx_centered(in.uv, f);
    float r0 = length(p);
    p = fx_rot(u.a.x) * p;

    float rp = max(fx_ngon_radius(p, sides), 1e-3);
    float z = 0.55 / rp;                                  // depth
    float a = atan2(p.y, p.x);
    // acid twist: ±0.2 side, varies with depth, at half the acid phase rate (0.5 × the 16π wrap = 8π: still
    // continuous) → a pixel crosses at most one edge per twist half-cycle, ≤ ~0.7 crossings/s
    a += u.b.w * sin(z * 0.9 + 0.5 * m.extra.y) * 0.2 * (6.2831853 / sides);
    float uSide = (a / 6.2831853 + 0.5) * sides;          // 0..sides around the tunnel
    float v = z * 2.0 + u.a.y;                            // rings along depth

    float dv = max(fwidth(v), 1e-4);
    float du = max(fwidth(uSide), 1e-4);
    float ringD = abs(fract(v + 0.5) - 0.5);
    float edgeD = abs(fract(uSide + 0.5) - 0.5);
    float fast = saturate(u.c.x);
    float ring = 1.0 - smoothstep(lw * dv, (lw + 1.2 + 2.5 * fast) * dv, ringD);   // fast rings: soft streaks
    float edge = 1.0 - smoothstep(lw * du, (lw + 1.2) * du, edgeD);
    // fade lines out where they'd alias (deep centre)
    ring *= 1.0 - smoothstep(0.12, 0.35, dv);
    edge *= 1.0 - smoothstep(0.12, 0.35, du);

    float ringIdx = floor(v);
    float sideIdx = floor(uSide);
    uint ri = uint(fmod(ringIdx + 6400.0, 64.0));
    uint si = uint(clamp(sideIdx, 0.0, 15.0));
    float ph = fx_hash2(ri, si + 101u);
    float panel = 0.0, panelSub = 0.0;
    if (ph < panels * 0.45) {
        panel = 0.10;
        if (f.misc.x > 0.5) {   // op-art sub-stripes inside the panel
            float sub = abs(fract(fract(v) * 6.0 + (ph * 3.0)) - 0.5);
            panelSub = 0.12 * (1.0 - smoothstep(0.18, 0.18 + 6.0 * dv, sub));
        }
    }
    // snare: light a few panels, only beyond depth 1 (small on screen)
    float sn = fx_hash3(ri, si, uint(u.a.z));
    float snareLit = (sn < 0.08 ? 1.0 : 0.0) * u.a.w * smoothstep(1.0, 1.6, z) * 0.6;

    float fogK = exp(-z * 0.32 * fog);
    float nearK = exp(-z * 1.2);
    float t = u.b.x + ringIdx * 0.031 + sideIdx * 0.07;
    float3 ink = fx_palette(pal, t);
    float3 ink2 = fx_palette(pal, t + 0.5);
    float3 inkE = fx_palette(pal, u.b.x + sideIdx * 0.07);   // edge colour: doesn't step as rings pass
    float kick = u.b.z;
    float pulse = 0.8 + 0.9 * kick * nearK;
    float3 glow = fx_palette(pal, u.b.x + 0.25) * 0.02 * smoothstep(0.6, 0.0, r0);   // dim core glow
    float3 edgeC = inkE * edge * pulse;
    float3 colS = edgeC * fogK + glow;                                              // STATIC
    float3 colT = (max(ink * ring * 0.8, edgeC) + ink2 * (panel + snareLit)) * fogK + glow;   // + TRAVEL
    float3 det = ink2 * panelSub;
    if (f.misc.x > 0.5) det += float3(1.0) * ring * edge * u.b.y * 0.8;            // hat sparkles at joints
    float3 colD = colT + det * fogK;                                                // + DETAIL
    float3 o0 = fx_tonemap(fx_grade(pal, colS), 0.9);
    float3 o1 = fx_tonemap(fx_grade(pal, colT), 0.9);
    float3 o2 = fx_tonemap(fx_grade(pal, colD), 0.9);
    float fastK = saturate(u.c.x);
    float3 slow = fx_wcag_layer_cap(o1, o2, 0.04, 0.03);
    float3 fastC = fx_wcag_layer_cap(o0, o2, 0.08, 0.045);
    return float4(fastK >= 1.0 ? fastC : (fastK <= 0.0 ? slow : mix(slow, fastC, fastK)), 1.0);
}
