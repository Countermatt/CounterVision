// SceneGlitch.metal — V12 Glitch scene.
// Pass 1 (glitch_base_fragment → scene-owned base texture): op-art source (stripes / bulging checker /
// concentric polygons) that scrolls half-time and snaps on kicks.
// Pass 2 (glitch_fragment → target): slice displacement + true per-column span pixel sort (K samples
// ranked by luma) + block datamosh smear from the previous output, all gated by a glitch level that
// jumps on snares, builds with fills and stays calm between hits. Then the target rect is blitted to
// the history texture (Swift side).
// Flash safety (§1b): everything here can change per pixel many times a second (half-time scroll + sine
// warp, kick density snaps, snare re-layouts, mosh), and any pixel can be black a moment later. So the OUTPUT
// is capped absolutely after grade + tonemap, in linear light: relative luminance ≤ 0.08 and (R − G − B)
// ≤ 0.045 (WCAG 2.x limiter detects at ΔY 0.09 / Δq 0.05; the gap absorbs fp16/pow/8-bit rounding).
// No pixel change can count as a flash, at any parameter setting and tempo. Blues/violets (UV palette) stay vivid (blue weighs 0.07 in Y); greens, yellows, whites
// are dimmed; B/W uses a soft shoulder (tonemap ceiling 0.36 ≈ the cap) so it keeps some gradation.
// The cap adds 2 pow3 + a few ALU ops per pixel (not re-measured; needs Instruments).
// Cost (measured, base M4, 1080p, p50/p99): ~1.2/2.2 ms at every quality (K = 6/10/14 sort samples); rank count is O(K²) but only in sorted column bands (uniform per band: no divergence inside
// a band).
//
// params: 0 palette, 1 style, 2 glitch, 3 slice, 4 sort, 5 mosh, 6 blockSize, 7 calm, 8 acidWarp, 9 hue

struct GlitchU {
    float4 a;   // x glitch level 0..1, y slice seed, z mosh seed, w sort seed
    float4 b;   // x K (informational; the entry point fixes K), y mosh motion angle (rad), z history valid 0/1, w style
    float4 c;   // x scroll (wrapped), y kick snap step (0..2), z stripe angle (rad), w polygon sides
};

fragment float4 glitch_base_fragment(VisVertexOut in [[stage_in]],
                                     constant FrameUniforms& f [[buffer(0)]],
                                     constant SceneParams& prm [[buffer(1)]],
                                     constant FXMusic& m [[buffer(2)]],
                                     constant GlitchU& u [[buffer(3)]]) {
    int pal = fx_pal_index(vis_param(prm, 0));
    float hue = vis_param(prm, 9);
    int style = int(u.b.w + 0.5);
    float2 p = fx_centered(in.uv, f);
    float r = length(p);
    float fw;
    float mask;
    float band;
    if (style == 0) {           // op-art stripes with a radial bulge
        float2 q = fx_rot(u.c.z) * p;
        float v = q.x * (9.0 + 3.0 * u.c.y) + 1.2 * sin(r * 5.0 - 6.2831853 * m.phrase.w) - u.c.x;
        fw = fwidth(v);
        float s = abs(fract(v) - 0.5);
        mask = smoothstep(0.25 - fw, 0.25 + fw, s);
        band = floor(v);
    } else if (style == 1) {    // bulging checker, density snaps on kicks
        float2 q = p * (1.0 + 0.45 * r * r) * (5.0 + 2.0 * u.c.y);
        q = fx_rot(u.c.z * 0.25) * q;
        q.y += u.c.x * 0.5;
        float2 cell = floor(q);
        float2 fq = abs(fract(q) - 0.5);
        fw = fwidth(q.x);
        float edge = smoothstep(0.5 - fw * 1.5, 0.5 - fw * 0.5, max(fq.x, fq.y));
        float chk = fmod(abs(cell.x + cell.y), 2.0);
        mask = chk * (1.0 - edge * 0.7) + edge * 0.35;
        band = cell.x * 3.0 + cell.y;
    } else {                    // concentric polygons
        float rp = fx_ngon_radius(fx_rot(u.c.z * 0.5) * p, u.c.w);
        float v = rp * 7.0 - u.c.x;
        fw = fwidth(v);
        float s = abs(fract(v) - 0.5);
        mask = smoothstep(0.22 - fw, 0.22 + fw, s);
        band = floor(v);
    }
    float3 ink = fx_palette(pal, hue + band * 0.137 + 0.08 * m.phase.z);
    float3 col = mix(float3(0.012), ink * 0.5, mask);
    // horizontal colour-bar strip near the bottom third, moving per bar (gives the sorter colour runs)
    float strip = smoothstep(0.02, 0.0, abs(in.uv.y - 0.72 - 0.08 * sin(6.2831853 * m.phrase.x)) - 0.035);
    col = mix(col, fx_palette(pal, hue + floor(in.uv.x * 8.0) * 0.125) * 0.6, strip);
    col *= smoothstep(1.9, 0.4, r) * (0.85 + 0.15 * m.env.x);
    return float4(col, 1.0);
}

// K = sort samples (compile-time: loops fully unroll, keys stay in registers). One entry point per quality.
template <int K>
inline float4 glitch_main(VisVertexOut in, texture2d<float> base, texture2d<float> hist,
                          constant FrameUniforms& f, constant SceneParams& prm,
                          constant FXMusic& m, constant GlitchU& u) {
    int pal = fx_pal_index(vis_param(prm, 0));
    float g = u.a.x;
    float sliceAmt = vis_param(prm, 3);
    float sortAmt = vis_param(prm, 4);
    float moshAmt = vis_param(prm, 5);
    float blockPx = max(vis_param(prm, 6), 8.0);
    float acid = vis_param(prm, 8) * m.env.w;
    float2 uv = in.uv;
    float2 px = uv * f.viewport.xy;

    // acid: wavy horizontal shear (integer multiples of the acid phase only)
    uv.x += acid * 0.012 * sin(uv.y * 23.0 + m.extra.y) * (0.5 + 0.5 * sin(uv.y * 3.0 - 2.0 * m.extra.y));

    // slice displacement
    uint sliceSeed = uint(u.a.y);
    float sy = uv.y * 24.0;
    float si = floor(sy + 0.6 * fx_hash2(uint(floor(sy)), sliceSeed));
    if (fx_hash2(uint(si), sliceSeed + 3u) < g * sliceAmt) {
        uv.x += (fx_hash2(uint(si), sliceSeed + 11u) - 0.5) * 0.35 * g;
    }

    float3 col = vis_sample_rect(base, uv, f.uvScale).rgb;

    // pixel sort in column bands
    uint sortSeed = uint(u.a.w);
    float bandW = 24.0 * f.viewport.y / 1080.0;
    uint cb = uint(px.x / max(bandW, 4.0));
    if (fx_hash2(cb, sortSeed) < g * sortAmt * 0.8) {
        float spanLen = 0.18 + 0.3 * fx_hash2(cb, sortSeed + 7u);
        float off = fx_hash2(cb, sortSeed + 13u);
        float sp = (uv.y + off) / spanLen;
        float t = fract(sp);
        float spanStart = floor(sp) * spanLen - off;
        bool up = fx_hash2(cb, sortSeed + 19u) < 0.5;
        float key[K];
        for (int j = 0; j < K; j++) {
            float y = spanStart + (float(j) + 0.5) / float(K) * spanLen;
            key[j] = vis_luma(vis_sample_rect(base, float2(uv.x, y), f.uvScale).rgb) + float(j) * 1e-4;  // unique ranks
        }
        int target = clamp(int((up ? t : 1.0 - t) * float(K)), 0, K - 1);
        int pickedJ = 0;
        for (int j = 0; j < K; j++) {
            int rank = 0;
            for (int i = 0; i < K; i++) rank += key[i] < key[j] ? 1 : 0;
            pickedJ = rank == target ? j : pickedJ;
        }
        float py = spanStart + (float(pickedJ) + 0.5) / float(K) * spanLen;
        float3 picked = vis_sample_rect(base, float2(uv.x, py), f.uvScale).rgb;
        // only sort above a brightness threshold (classic look: dark runs stay put)
        float th = smoothstep(0.02, 0.06, vis_luma(col) + vis_luma(picked));
        col = mix(col, picked, th);
    }

    // block datamosh: smear previous output inside selected blocks
    if (u.b.z > 0.5) {
        uint2 bi = uint2(px / blockPx);
        float bh = fx_hash3(bi.x, bi.y, uint(u.a.z));
        if (bh < g * moshAmt * 0.5) {
            float ang = u.b.y + (bh * 6.0);
            float2 mv = float2(cos(ang), sin(ang)) * (blockPx * 0.25) * f.viewport.zw;
            float3 h = vis_sample_rect(hist, in.uv - mv, f.uvScale).rgb;
            col = mix(col, h * 0.97, 0.85);
        }
    }
    col = fx_grade(pal, col);
    col = fx_tonemap(col, pal == 3 ? 0.36 : 0.9);
    return float4(fx_wcag_cap(col, 0.08, 0.045), 1.0);
}

#define GLITCH_ENTRY(NAME, K) \
fragment float4 NAME(VisVertexOut in [[stage_in]], \
                     texture2d<float> base [[texture(1)]], texture2d<float> hist [[texture(2)]], \
                     constant FrameUniforms& f [[buffer(0)]], constant SceneParams& prm [[buffer(1)]], \
                     constant FXMusic& m [[buffer(2)]], constant GlitchU& u [[buffer(3)]]) { \
    return glitch_main<K>(in, base, hist, f, prm, m, u); \
}
GLITCH_ENTRY(glitch_fragment_q0, 6)
GLITCH_ENTRY(glitch_fragment_q1, 10)
GLITCH_ENTRY(glitch_fragment_q2, 14)
