// FXGlitchPack.metal — V8 post-FX glitch pack. One fullscreen pass per effect (feedback zoom adds a
// render-rect blit). All read the source only through vis_sample_rect (clamped to the render rect).
// Costs (measured, base M4, 1080p, p50/p99): chroma 0.36/0.61, slice 0.26/0.50, VHS 0.68/0.86,
// mirror 0.27/0.52, invert 0.28/0.59, feedback (incl. history blit) 1.18/1.65 ms.
// Quality (misc.x): 0 = fewest taps (chroma 1 tap, VHS bleed 3 taps), 2 = full.
//
// Every effect gets FXMusic at buffer(2) and an FXPostU at buffer(3) computed on the CPU.

struct FXPostU {
    float4 a;   // effect-specific (see each fragment)
    float4 b;
};

inline float3 fx_src(texture2d<float> s, float2 uv, constant FrameUniforms& f) { return vis_sample_rect(s, uv, f.uvScale).rgb; }

// ---------------------------------------------------------------------------------------------------
// Chroma Split — directional/radial RGB split pushed by the kick, per-slice jitter on snares.
// params: 0 amount (max offset, rect UV), 1 radial 0..1, 2 kickResponse, 3 snareJitter
// u.a: x direction turn (rad), y snare layout seed, z snare jitter envelope (rate-limited snares)
fragment float4 fx_chroma_fragment(VisVertexOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   constant FrameUniforms& f [[buffer(0)]],
                                   constant SceneParams& prm [[buffer(1)]],
                                   constant FXMusic& m [[buffer(2)]],
                                   constant FXPostU& u [[buffer(3)]]) {
    float amount = vis_param(prm, 0);
    float radial = vis_param(prm, 1);
    float kickR = vis_param(prm, 2);
    float jit = vis_param(prm, 3);
    float2 uv = in.uv;
    float2 c = uv - 0.5;
    float2 dir = normalize(mix(float2(1.0, 0.0), c * float2(f.misc.z, 1.0) + 1e-4, radial));
    dir = fx_rot(u.a.x) * dir;   // direction turns slowly per bar
    float mag = amount * (0.25 + kickR * m.env.x) * mix(1.0, saturate(length(c) * 2.0), radial);
    // snare: horizontal slice jitter, only right after a snare
    float slice = floor(uv.y * 28.0);
    float sj = (fx_hash2(uint(slice), uint(u.a.y)) - 0.5) * 0.04 * jit * u.a.z;   // rate-limited snare layout
    uv.x += sj;
    float2 off = dir * mag;
    float3 col;
    if (f.misc.x < 0.5) {
        col = float3(fx_src(src, uv + off, f).r, fx_src(src, uv, f).g, fx_src(src, uv - off, f).b);
    } else {
        // 3-tap spectral smear per outer channel
        float r = 0.0, b = 0.0;
        for (int i = 1; i <= 3; i++) {
            float w = float(i) / 3.0;
            r += fx_src(src, uv + off * w, f).r;
            b += fx_src(src, uv - off * w, f).b;
        }
        col = float3(r / 3.0, fx_src(src, uv, f).g, b / 3.0);
    }
    return float4(col, 1.0);
}

// ---------------------------------------------------------------------------------------------------
// Slice Shift — horizontal slice displacement + block shift / channel swap, triggered by snares, fills
// and (optionally) hats; calm between hits.
// params: 0 amount, 1 slices, 2 blockAmount, 3 blockSize px, 4 calm, 5 hatTrigger
// u.a: x glitch level 0..1, y slice seed, z block seed, w unused
fragment float4 fx_slice_fragment(VisVertexOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  constant FrameUniforms& f [[buffer(0)]],
                                  constant SceneParams& prm [[buffer(1)]],
                                  constant FXMusic& m [[buffer(2)]],
                                  constant FXPostU& u [[buffer(3)]]) {
    float g = u.a.x;
    float slices = max(vis_param(prm, 1), 2.0);
    float blockAmt = vis_param(prm, 2);
    float blockPx = max(vis_param(prm, 3), 4.0);
    uint sliceSeed = uint(u.a.y), blockSeed = uint(u.a.z);
    float2 uv = in.uv;
    // slices of irregular height: warp y by a hashed offset before quantising
    float sy = uv.y * slices;
    float si = floor(sy + 0.5 * fx_hash2(uint(floor(sy)), sliceSeed));
    float h = fx_hash2(uint(si), sliceSeed + 17u);
    if (h < g * 0.7) {
        uv.x += (fx_hash2(uint(si), sliceSeed + 31u) - 0.5) * 0.3 * g;
    }
    float3 col = fx_src(src, uv, f);
    // blocks
    float2 px = in.uv * f.viewport.xy;
    uint2 bi = uint2(px / blockPx);
    float bh = fx_hash3(bi.x, bi.y, blockSeed);
    if (bh < g * blockAmt * 0.35) {
        float2 jump = (float2(fx_hash3(bi.x, bi.y, blockSeed + 5u), fx_hash3(bi.x, bi.y, blockSeed + 9u)) - 0.5) * 6.0;
        float2 from = (floor(px / blockPx) + floor(jump) + fract(px / blockPx)) * blockPx * f.viewport.zw;
        col = fx_src(src, from, f);
        if (bh < g * blockAmt * 0.12) col = col.gbr;   // channel swap in a few blocks
    }
    return float4(col, 1.0);
}

// ---------------------------------------------------------------------------------------------------
// VHS — scanlines, tracking wobble, chroma bleed, grain, tape-roll band after snares.
// Flash safety: scanline depth is a linear-light band (≤ ΔY 0.03), see the end of the fragment.
// params: 0 scanlines, 1 wobble, 2 noise, 3 bleed, 4 tapeRoll
// u.a: x time phase (rad), y roll band position 0..1, z roll strength, w roll seed
fragment float4 fx_vhs_fragment(VisVertexOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                constant FrameUniforms& f [[buffer(0)]],
                                constant SceneParams& prm [[buffer(1)]],
                                constant FXMusic& m [[buffer(2)]],
                                constant FXPostU& u [[buffer(3)]]) {
    float scan = vis_param(prm, 0);
    float wob = vis_param(prm, 1);
    float noise = vis_param(prm, 2);
    float bleed = vis_param(prm, 3);
    float2 uv = in.uv;
    // tracking wobble (slow) + roll band distortion
    uv.x += wob * 0.003 * sin(uv.y * 35.0 + u.a.x) * (0.6 + 0.4 * sin(uv.y * 7.0 - 2.0 * u.a.x));
    float band = exp(-pow((uv.y - u.a.y) * 14.0, 2.0)) * u.a.z;
    uv.x += band * 0.04 * (fx_hash2(uint(uv.y * 240.0), uint(u.a.w)) - 0.5 + 0.3);   // one layout per roll
    float3 c = fx_src(src, uv, f);
    // chroma bleed: blur chroma (not luma) horizontally
    int taps = f.misc.x < 0.5 ? 1 : (f.misc.x < 1.5 ? 2 : 3);
    float3 acc = float3(0.0);
    float wsum = 0.0;
    for (int i = -3; i <= 3; i++) {
        if (abs(i) > taps) continue;
        float w = 1.0 - float(abs(i)) / 4.0;
        acc += fx_src(src, uv + float2(float(i) * 3.0 * bleed * f.viewport.z, 0.0), f) * w;
        wsum += w;
    }
    float3 blur = acc / wsum;
    float y = vis_luma(c);
    float3 chroma = blur - vis_luma(blur);
    c = max(float3(y) + chroma * (1.0 + 0.3 * bleed), 0.0);
    // grain (bounded, zero-mean-ish so it never lifts the field)
    float2 px = in.uv * f.viewport.xy;
    float gr = fx_hash3(uint(px.x), uint(px.y), uint(m.extra.w)) - 0.5;
    c += gr * noise * 0.08 * (0.3 + y);
    c += band * 0.06;
    // Scanlines: a 2-px pattern that any downstream resampling (mirror rotation, feedback zoom, slices) turns
    // into fast moiré, so the darkening is a WCAG band (linear light): ≤ ΔY 0.03 below the unlined colour
    // (full depth on dark content, shallower on bright). Measured before: VHS → Kaleido Mirror on the Kaleido
    // scene put ~17 % of the pixels over the 3 flashes/s budget (moiré of a 45 % luminance step).
    float line = 1.0 - scan * (0.5 + 0.5 * sin(px.y * 3.14159));
    c = max(c, 0.0);
    float3 lc = fx_srgb_to_lin(c);
    float3 banded = fx_wcag_band(lc, fx_srgb_to_lin(c * line), 0.0, 0.03);
    // values above 1 (fp16 headroom) keep their excess unlined
    return float4(fx_lin_to_srgb(banded) + max(c - 1.0, 0.0) * line, 1.0);
}

// ---------------------------------------------------------------------------------------------------
// Kaleido Mirror — polar mirror of the whole frame; rotation per bar, half-segment snap on kicks.
// params: 0 segments, 1 rotateSpeed, 2 mix, 3 zoom
// u.a: x rotation (rad)
fragment float4 fx_mirror_fragment(VisVertexOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   constant FrameUniforms& f [[buffer(0)]],
                                   constant SceneParams& prm [[buffer(1)]],
                                   constant FXMusic& m [[buffer(2)]],
                                   constant FXPostU& u [[buffer(3)]]) {
    float segs = max(vis_param(prm, 0), 2.0);
    float amt = vis_param(prm, 2);
    float zoom = vis_param(prm, 3);
    float aspect = f.misc.z;
    float2 p = fx_centered(in.uv, f);
    float r = length(p) / zoom;
    float seg = 6.2831853 / segs;
    float a = atan2(p.y, p.x) + u.a.x;
    a = abs(a - seg * floor(a / seg) - seg * 0.5);
    float2 q = float2(cos(a), sin(a)) * r;
    float2 muv = q / float2(aspect, 1.0) * 0.5 + 0.5;
    // fold back into [0,1] instead of clamping (no smeared edge pixels)
    muv = 1.0 - abs(1.0 - fract(muv * 0.5) * 2.0);
    float3 mirrored = fx_src(src, muv, f);
    float3 orig = fx_src(src, in.uv, f);
    return float4(mix(orig, mirrored, amt), 1.0);
}

// ---------------------------------------------------------------------------------------------------
// Invert on Kick — inverts a LIMITED region (band / circle / triangle / ring, area ≤ `size` of the
// frame) that changes shape/position on each kick and decays. Never full-field: the worst-case mean
// luma rise is ≤ size × 0.85.
// params: 0 amount, 1 size (area fraction), 2 mode (0 auto, 1 band, 2 circle, 3 triangle, 4 ring), 3 decay beats
// u.a: x envelope 0..1, y shape (0..3), z centre x, w centre y (centred coords)
// u.b: x band angle (rad)
fragment float4 fx_invert_fragment(VisVertexOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   constant FrameUniforms& f [[buffer(0)]],
                                   constant SceneParams& prm [[buffer(1)]],
                                   constant FXMusic& m [[buffer(2)]],
                                   constant FXPostU& u [[buffer(3)]]) {
    float3 c = fx_src(src, in.uv, f);
    float env = u.a.x;
    if (env < 0.002) return float4(c, 1.0);
    float size = clamp(vis_param(prm, 1), 0.0, 0.2);
    float aspect = f.misc.z;
    float total = 4.0 * aspect;                 // area of the centred coordinate frame
    float A = size * total;
    float2 p = fx_centered(in.uv, f) - u.a.zw;
    int shape = int(u.a.y + 0.5);
    float fw = 2.0 * f.viewport.w;
    float inside;
    if (shape == 0) {            // band through the centre point, rotated; length ≤ frame diagonal
        float2 q = fx_rot(u.b.x) * p;
        float L = 2.0 * sqrt(aspect * aspect + 1.0);
        float halfW = 0.5 * A / L;
        inside = 1.0 - smoothstep(halfW - fw, halfW + fw, abs(q.y));
    } else if (shape == 1) {     // circle
        float R = sqrt(A / 3.1415927);
        inside = 1.0 - smoothstep(R - fw, R + fw, length(p));
    } else if (shape == 2) {     // equilateral triangle
        float s = sqrt(4.0 * A / 1.7320508);    // side
        float2 q = fx_rot(u.b.x) * p;
        float k = 1.7320508;
        q.x = abs(q.x) - s * 0.5;
        q.y = q.y + s / (2.0 * k);
        if (q.x + k * q.y > 0.0) q = float2(q.x - k * q.y, -k * q.x - q.y) / 2.0;
        q.x -= clamp(q.x, -s, 0.0);
        float d = -length(q) * sign(q.y);
        inside = 1.0 - smoothstep(-fw, fw, d);
    } else {                     // ring of the same area
        float R = 0.55;
        float w = A / (2.0 * 3.1415927 * R) * 0.5;
        inside = 1.0 - smoothstep(w - fw, w + fw, abs(length(p) - R));
    }
    float k = inside * env * vis_param(prm, 0);
    float3 inv = (1.0 - saturate(c)) * 0.85;
    return float4(mix(c, inv, k), 1.0);
}

// ---------------------------------------------------------------------------------------------------
// Face on Kick — Invert on Kick variant: a photo (face cut-out, premultiplied BGRA, texture-array slice) pops where
// the region would be, tilted, with a small zoom-in as it decays. Box area ≤ `size` (≤ 0.2) of the frame.
// params: 0 opacity (not scaled by master Intensity), 1 size (box area fraction), 2 hold seconds (CPU), 3 rotation (CPU; ±rotation×180°), 4 invert (0/1), 5 every N kicks (CPU)
// u.a: x envelope 0..1, y slice, z centre x, w centre y (centred coords)
// u.b: x rotation (rad), y box side (centred units), z progress 0..1 (age / (hold + fade))
fragment float4 fx_face_fragment(VisVertexOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 texture2d_array<float> photos [[texture(1)]],
                                 constant FrameUniforms& f [[buffer(0)]],
                                 constant SceneParams& prm [[buffer(1)]],
                                 constant FXMusic& m [[buffer(2)]],
                                 constant FXPostU& u [[buffer(3)]]) {
    float3 c = fx_src(src, in.uv, f);
    float env = u.a.x;
    float side = u.b.y;
    if (env < 0.002 || side <= 0.0) return float4(c, 1.0);
    float zoom = 1.0 + 0.06 * u.b.z;                           // drifts slightly larger while it is shown
    float2 p = fx_rot(-u.b.x) * (fx_centered(in.uv, f) - u.a.zw) / (side * zoom);
    float2 puv = p + 0.5;                                      // same orientation as the frame (top-left origin)
    // Mip LOD from derivatives taken BEFORE the early return (derivatives in non-uniform control flow are undefined:
    // pixels on the box edge could pick a wrong level — rt-review 2026-11-30 m2).
    float2 gx = dfdx(puv), gy = dfdy(puv);
    if (any(puv < 0.0) || any(puv > 1.0)) return float4(c, 1.0);
    constexpr sampler ps(filter::linear, mip_filter::linear, address::clamp_to_zero);   // mipmapped (small faces)
    float4 ph = photos.sample(ps, puv, uint(u.a.y + 0.5), gradient2d(gx, gy));   // premultiplied
    if (vis_param(prm, 4) > 0.5) ph.rgb = ph.a - ph.rgb;       // inverted photo (premultiplied: a·(1−rgb))
    // Tint (Bouncing Face logo mode, 2026-11-30): u.b.w = 1 + hue (0 = none). The white logo takes a saturated colour
    // (HSV s 0.75, v 1), new at each bounce like the DVD waiting screen. Face on Kick never sets it.
    if (u.b.w > 0.5) {
        float hh = fract(u.b.w - 1.0) * 6.0;
        float3 rgb = saturate(float3(abs(hh - 3.0) - 1.0, 2.0 - abs(hh - 2.0), 2.0 - abs(hh - 4.0)));
        ph.rgb *= mix(float3(1.0), rgb, 0.75);
    }
    float k = saturate(env * vis_param(prm, 0));
    float3 outc = c * (1.0 - ph.a * k) + ph.rgb * k;
    return float4(outc, 1.0);
}

// ---------------------------------------------------------------------------------------------------
// Feedback Zoom — previous output zoomed/rotated/hue-shifted, combined with "lighten" (max) so the
// trails can never get brighter than the source (bounded, no runaway).
// params: 0 feedback, 1 zoom, 2 rotate, 3 hueShift, 4 kickZoom
// u.a: x feedback gain (0 when history is invalid), y zoom this frame, z rotation this frame (rad), w hue shift (rad)
inline float3 fx_hue_rotate(float3 c, float a) {
    const float3x3 toYIQ = float3x3(float3(0.299, 0.596, 0.211), float3(0.587, -0.274, -0.523), float3(0.114, -0.322, 0.312));
    const float3x3 toRGB = float3x3(float3(1.0, 1.0, 1.0), float3(0.956, -0.272, -1.106), float3(0.621, -0.647, 1.703));
    float3 yiq = toYIQ * c;
    float cs = cos(a), sn = sin(a);
    yiq.yz = float2(yiq.y * cs - yiq.z * sn, yiq.y * sn + yiq.z * cs);
    return max(toRGB * yiq, 0.0);
}

fragment float4 fx_feedback_fragment(VisVertexOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     texture2d<float> hist [[texture(1)]],
                                     constant FrameUniforms& f [[buffer(0)]],
                                     constant SceneParams& prm [[buffer(1)]],
                                     constant FXMusic& m [[buffer(2)]],
                                     constant FXPostU& u [[buffer(3)]]) {
    float3 c = fx_src(src, in.uv, f);
    if (u.a.x < 0.001) return float4(c, 1.0);
    float2 p = (in.uv - 0.5) * float2(f.misc.z, 1.0);
    p = fx_rot(u.a.z) * p / u.a.y;
    float2 huv = p / float2(f.misc.z, 1.0) + 0.5;
    float edge = step(0.0, huv.x) * step(huv.x, 1.0) * step(0.0, huv.y) * step(huv.y, 1.0);
    float3 h = vis_sample_rect(hist, huv, f.uvScale).rgb * u.a.x * edge;
    h = fx_hue_rotate(h, u.a.w);
    return float4(max(c, h), 1.0);
}

// ---------------------------------------------------------------------------------------------------
// Code Rain (user request 2026-11-28) — falling columns of procedural glyphs (mirrored 5×7 dot symbols that change
// every few beats), each column at its own speed in cells per beat, bright head + fading trail; kicks brighten the
// heads. Flash safety: the rain moves over every pixel continuously, so it is added as a WCAG layer cap over the
// (statically dimmed) source: ≤ ΔY 0.07 / Δ(R − G − B) 0.04, never a WCAG transition. `dim` darkens the source by a
// constant factor (a parameter, not motion) so the capped rain reads.
// params: 0 amount, 1 density, 2 speed (cells/beat, CPU), 3 size (cell px @1080p, CPU), 4 dim, 5 hue, 6 pulse (CPU),
//         7 glow (beat glow of the letters), 8 reverse (reversed-column glitch: chance per column cycle; 0 = off)
// Reversed columns (user request 2026-11-30, replacing the 2026-11-29 colour inversion) fall UPWARD for 3–10 kicks; they
// stay under the layer cap like the rest of the rain (the head jumps to the mirrored row when a column flips).
// Follows the beat: time = whole beats + eased fraction (pump), column speeds ½/1/1½/2×, heads flash on every beat.
// u.a: x rain time (cells, wrapped), y kick env, z cell px, w glyph clock (beats, wrapped)
// u.b: x rows, y dim (slewed), z beat flash (1 on the beat → 0 by mid-beat), w kick count (every kick)
inline float rain_glyph(uint id, float2 cuv) {
    // 5×7 dot grid inside the cell (1-cell margin around), mirrored left/right so it reads as a symbol, ~50 % lit
    float2 g = cuv * float2(7.0, 9.0) - 1.0;                   // dot coords: x 0..5, y 0..7 inside
    if (g.x < 0.0 || g.x >= 5.0 || g.y < 0.0 || g.y >= 7.0) return 0.0;
    int2 gi = int2(floor(g));
    int mx = gi.x > 2 ? 4 - gi.x : gi.x;                        // mirror columns 3,4 onto 1,0
    float on = step(0.48, fx_hash3(id, uint(mx), uint(gi.y)));
    float2 f = fract(g) - 0.5;
    return on * (1.0 - smoothstep(0.30, 0.42, max(abs(f.x), abs(f.y))));   // square dots with a gap
}

/// Glow of a glyph at `cuv`: soft halo from the lit dots of the 3×3 dot neighbourhood (radius `r` in dot units).
inline float rain_glyph_glow(uint id, float2 cuv, float r) {
    float2 g = cuv * float2(7.0, 9.0) - 1.0;
    int2 gi = int2(floor(g));
    float acc = 0.0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int2 q = gi + int2(dx, dy);
            if (q.x < 0 || q.x >= 5 || q.y < 0 || q.y >= 7) continue;
            int mx = q.x > 2 ? 4 - q.x : q.x;
            if (fx_hash3(id, uint(mx), uint(q.y)) < 0.48) continue;
            float dd = length(g - (float2(q) + 0.5));
            acc = max(acc, exp(-dd * dd / max(r * r, 1e-3)));
        }
    }
    return acc;
}

/// One rain column at this pixel over `base` (the dimmed background); returns `base` outside the trail.
inline float3 rain_column(float3 base, uint col, float2 cell, float2 cuv, constant FXPostU& u,
                          constant SceneParams& prm, float amount, bool reversed) {
    float hue = vis_param(prm, 5);
    float rows = max(u.b.x, 1.0);
    float y = reversed ? (ceil(rows) - 1.0 - cell.y) : cell.y;   // reversed: rows counted from the bottom → rises
    float spd = 0.5 * floor(1.0 + 4.0 * fx_hash2(col, 12u));   // per-column speed: ½, 1, 1½ or 2 × (stays in time)
    float len = 6.0 + 18.0 * fx_hash2(col, 13u);                // trail length (cells)
    float cycle = rows + len + 4.0 + 20.0 * fx_hash2(col, 14u); // cells before the column repeats
    float head = fmod(u.a.x * spd + fx_hash2(col, 15u) * cycle, cycle);
    float d = head - y;                                         // cells behind the head
    if (d < 0.0 || d >= len) return base;
    float trail = pow(1.0 - d / len, 1.6);
    float isHead = 1.0 - smoothstep(0.0, 1.2, d);
    // glyph changes every ~2–6 beats per cell (staggered), the head flickers every beat
    float rate = isHead > 0.5 ? 1.0 : 0.25 + 0.25 * fx_hash2(col, uint(cell.y + 4096.0));
    uint gid = uint(floor(u.a.w * rate + fx_hash2(col, uint(cell.y) + 77u) * 8.0)) * 2654435761u + col * 7919u + uint(cell.y + 4096.0);
    float glyph = rain_glyph(gid, cuv);
    // Beat glow (user request 2026-11-28): halo around the lit dots swelling on every beat / kick, faint at rest.
    float glowAmt = saturate(vis_param(prm, 7));
    float pulse = max(u.b.z, u.a.y);
    float halo = glowAmt > 0.001 ? rain_glyph_glow(gid, cuv, 0.55 + 0.6 * pulse) * glowAmt * (0.25 + 0.75 * pulse) : 0.0;
    float3 green = fx_hue_rotate(float3(0.15, 1.0, 0.35), hue * 6.2831853);
    float3 headCol = mix(green, float3(0.85, 1.0, 0.9), 0.6);
    float lit = trail * (0.8 + 0.35 * u.b.z) + isHead * (0.6 + 0.6 * pulse);
    float bright = (glyph + halo * 0.55 * (1.0 - glyph)) * lit * amount;
    float3 rain = mix(green, headCol, isHead) * bright;
    return fx_wcag_layer_cap(base, base + rain, 0.07, 0.04);
}

fragment float4 fx_rain_fragment(VisVertexOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 constant FrameUniforms& f [[buffer(0)]],
                                 constant SceneParams& prm [[buffer(1)]],
                                 constant FXMusic& m [[buffer(2)]],
                                 constant FXPostU& u [[buffer(3)]]) {
    float3 c = fx_src(src, in.uv, f);
    float amount = saturate(vis_param(prm, 0));
    if (amount < 0.001) return float4(c, 1.0);
    float density = saturate(vis_param(prm, 1));
    float dim = clamp(u.b.y, 0.0, 0.85);                       // slewed on the CPU (see CodeRainEffect)
    float cellPx = max(u.a.z, 4.0);
    float2 px = in.uv * f.viewport.xy;                         // render-rect pixels, y down
    float2 cell = floor(px / cellPx);
    float2 cuv = fract(px / cellPx);
    uint col = uint(cell.x + 4096.0);
    float3 base = c * (1.0 - dim);
    // Reversed-column glitch (user request 2026-11-30): each column has its own cycle of 24–80 kicks; in each cycle it
    // falls upward (chance = reverse param) for 3–10 kicks. Flips only on kicks; the rain stays under the layer cap.
    float revAmt = saturate(vis_param(prm, 8)) * amount;
    bool reversed = false;
    if (revAmt > 0.001) {
        float period = 24.0 + floor(56.0 * fx_hash2(col, 21u));
        float dur = 3.0 + floor(8.0 * fx_hash2(col, 22u));        // 3..10 kicks
        float kk = u.b.w + floor(fx_hash2(col, 23u) * period);
        float cyc = floor(kk / period);
        reversed = kk - cyc * period < dur && fx_hash2(col, 1000u + uint(cyc)) < revAmt;
    }
    float3 outC = fx_hash2(col, 11u) > density ? base : rain_column(base, col, cell, cuv, u, prm, amount, reversed);
    return float4(outC, 1.0);
}
