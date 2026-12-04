// SceneKaleido.metal — V6 Psychedelic kaleidoscope / fractal.
// Kaleidoscopic IFS (abs-fold + rotate + scale) inside an N-segment mirror, in two layers:
//   COARSE  the first 2 folds of the IFS as a soft, bright sacred-geometry star (rays + rings) — carries the
//           luminance. Slow by construction: no acid warp, no kick snap, no half-time wobble; its rotation
//           follows the scene rotation but is rate-capped on the CPU so a pixel sees ≤ ~0.35 segment periods
//           per second (parallax vs the filigree at high rotateSpeed × segments × zoom). Colour steps per bar.
//   FINE    the full 8/6/4-fold IFS filigree (lines + orbit rings + glow): acid-warped, fold angle bent by
//           the acid line, half-time wobble, mirror snap of half a segment + a quarter palette hue jump on
//           each kick (rate-limited to one per ¾ beat), kick/energy highlight. Drawn as EQUAL-LUMINANCE hue
//           over the coarse base plus a small highlight.
// Flash safety (CLAUDE.md §1b, WCAG 2.x, limiter in Engine.metal; see SceneCommon.metal): in linear light
// the output is base + (fine − base) scaled so the luminance-weighted channel increases stay ≤ 0.05 and the
// decreases ≤ 0.025 (fx_wcag_band: 0.075 total < the 0.09 detection threshold incl. 8-bit rounding — the
// 0.08 / 0.045 margin of rt-review pass 5 — and per channel, so chroma split / slice post-FX can't turn a hue
// swap into a luminance swing), and both endpoints are red-ratio guarded (R / (R + G + B) ≤ 0.74 < 0.78), a
// convex bound the mix keeps: no red flash can exist at all. So only the slow COARSE base can make luminance
// transitions, at ≤ ~1 pair per second per pixel at any parameter setting and tempo; kicks, acid and the
// filigree move hue (mostly R against B: green moves are limited by the band).
// B/W palette: the coarse star is hard-thresholded (slow), the filigree is grey ± the band.
// Cost (measured before the two-layer rework, base M4, 1080p, p50/p99): q2 ~1.4/1.8 ms (8 folds), q0 ~1.0/1.3
// ms (4 folds). 4K ≈ 4×. The rework adds 2 coarse folds, 3 sRGB→linear + 1 linear→sRGB conversion (~12 pow)
// per pixel: not re-measured, needs Instruments. Single fullscreen pass; fixed iteration count per quality
// (uniform loop, no divergence). The band cap is the last operation, so it holds at every quality.
//
// params: 0 palette, 1 segments, 2 rotateSpeed, 3 zoom, 4 complexity, 5 acidWarp, 6 colourCycle,
//         7 kickPunch, 8 brightness, 9 hue

struct KaleidoU {
    float4 a;   // x fine rotation (rad, bar-level), y palette offset (stepped per bar), z kick snap rotation, w half-time angle
    float4 b;   // x iterations, y fold angle, z acid amount (smoothed * param), w kick punch
    float4 c;   // x coarse rotation (rad, rate-capped), y kick highlight 0..1, z energy 0..1, w kick hue offset (palette t)
};

/// Mirror fold of `p` into one of `segs` segments (polar abs-fold).
inline float2 kaleido_fold(float2 p, float segs) {
    float r = length(p);
    float seg = 6.2831853 / segs;
    float a = atan2(p.y, p.x);
    a = abs(a - seg * floor(a / seg) - seg * 0.5);
    return float2(cos(a), sin(a)) * r;
}

/// Palette ink in linear light (after the palette grade, B/W excluded: it is greyscale anyway).
inline float3 kaleido_ink(int pal, float t) {
    float3 c = fx_palette(pal, t);
    if (pal == 1) c *= float3(0.92, 0.85, 1.05);   // UV grade (fx_grade idx 1)
    return fx_srgb_to_lin(c);
}

fragment float4 kaleido_fragment(VisVertexOut in [[stage_in]],
                                 constant FrameUniforms& f [[buffer(0)]],
                                 constant SceneParams& prm [[buffer(1)]],
                                 constant FXMusic& m [[buffer(2)]],
                                 constant KaleidoU& k [[buffer(3)]]) {
    int pal = fx_pal_index(vis_param(prm, 0));
    float segs = max(vis_param(prm, 1), 2.0);
    float zoom = vis_param(prm, 3);
    float complexity = vis_param(prm, 4);
    float bright = vis_param(prm, 8);
    float2 p0 = fx_centered(in.uv, f);
    float r0 = length(p0);
    float vig = smoothstep(1.9, 0.5, r0);

    float punch = k.b.w;
    float2 pz = p0 * zoom * (1.0 - 0.07 * punch);
    float2 offBase = float2(0.62 + 0.28 * complexity, 0.30 + 0.12 * complexity);

    // ---- COARSE: slow, carries the luminance ----
    float2 pc = kaleido_fold(fx_rot(k.c.x) * pz, segs);
    float2x2 RC = fx_rot(k.b.y);
    float sc = 1.0, cLine = 1e3, cRing = 1e3;
    for (int i = 0; i < 2; i++) {
        pc = abs(pc) - offBase;
        pc = RC * pc;
        pc *= 1.38;
        sc *= 1.38;
        cLine = min(cLine, abs(pc.y) / sc);
        cRing = min(cRing, abs(length(pc) - 0.9) / sc);
    }
    float shape = max(exp(-cLine / 0.06), 0.85 * exp(-cRing / 0.08));
    if (pal == 3) shape = smoothstep(0.42, 0.5, shape);          // B/W: crisp star (slow, so full contrast)
    float yMax = 0.42 * bright;
    float yB = yMax * vig * (0.10 + 0.90 * shape);
    float tB = k.a.y + length(pz) * 0.12;
    float3 base = fx_lin_scale_to_y(kaleido_ink(pal, tB + 0.25 * shape), yB);

    // ---- FINE: fast filigree, equal-luminance hue + small highlight ----
    float2 p = pz;
    float aw = k.b.z;
    float ph = m.extra.y;
    // Acid domain warp (smooth; only integer multiples of the wrapped acid phase).
    p += aw * 0.16 * float2(sin(p.y * 3.1 + ph), sin(p.x * 2.6 - 2.0 * ph));
    p = kaleido_fold(fx_rot(k.a.x + k.a.z) * p, segs);
    float r = length(p);

    int iters = int(k.b.x);
    float2 off = offBase + float2(0.06 * sin(k.a.w), 0.0);
    float2x2 R = fx_rot(k.b.y + aw * 0.25 * sin(ph));
    float s = 1.0;
    float trapLine = 1e3, trapRing = 1e3;
    float orbit = 0.0;
    for (int i = 0; i < iters; i++) {
        p = abs(p) - off;
        p = R * p;
        p *= 1.38;
        s *= 1.38;
        trapLine = min(trapLine, abs(p.y) / s);
        float ringD = abs(length(p) - 0.9) / s;
        if (ringD < trapRing) { trapRing = ringD; orbit = float(i); }
    }
    float px = 2.0 * f.viewport.w * zoom;            // ~1 px in field units
    float lines = 1.0 - smoothstep(px * 0.6, px * 2.2, trapLine);
    float rings = 1.0 - smoothstep(px * 0.6, px * 2.0, trapRing);
    float glow = exp(-trapLine / (px * 10.0)) * 0.22 + exp(-trapRing / (px * 14.0)) * 0.18;
    float gain = 1.0 + 0.6 * saturate((8.0 - float(iters)) / 4.0);   // fewer folds at low quality: keep level
    float covL = (lines * 0.75 + glow) * gain;
    float covR = rings * 0.6 * gain;
    float cov = saturate(covL + covR) * vig;

    float t = k.a.y + k.c.w + orbit * 0.085 + r * 0.12;
    float3 hue = (kaleido_ink(pal, t + 0.5) * covL + kaleido_ink(pal, t) * covR) / max(covL + covR, 1e-4);
    // equal-luminance swap of the base hue for the filigree hue, plus a highlight (kick / energy pulse it;
    // the band below keeps every pulse sub-flash)
    float hi = (0.025 + 0.02 * k.c.y + 0.01 * k.c.z) * cov;
    float3 full = mix(base, fx_lin_scale_to_y(hue, yB), cov) + fx_lin_scale_to_y(hue, hi);

    // ---- flash-safe composition (last operation, every quality) ----
    base = fx_red_ratio_guard(base, 0.74);
    full = fx_red_ratio_guard(saturate(full), 0.74);
    float3 o = fx_wcag_band(base, full, 0.05, 0.025);
    return float4(fx_lin_to_srgb(o), 1.0);
}
