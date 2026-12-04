// SceneCommon.metal — shared MSL helpers for visual-fx content: musical uniforms, V9 palettes, hashes,
// small geometry helpers. Not compiled on its own: `FXShaders.library` prepends it (after VisCommon.metal,
// which the engine prepends) to every Scene*.metal / FX*.metal source. No entry points here.
//
// Precision rule for all content: never use FrameUniforms.timeBeat.x/.y (Float seconds/beats lose
// precision over a 4-hour set). Use beatInfo and the wrapped values in FXMusic (computed in Double on CPU).

// Twin of `FXMusic` in Sources/VisEngine/Scenes/FXSupport.swift. Bound at buffer(2) (fragment, and
// vertex where a scene draws geometry).
struct FXMusic {
    float4 phase;   // x beat frac, y bar frac, z bar index mod 64, w beat mod 256
    float4 phrase;  // x frac over 8 bars, y frac over 16 bars, z 8-bar phrase index mod 64, w half-time frac (beat/2)
    float4 snap;    // x kick snap index mod 4096, y beats since last kick (cap 64), z snare snap index mod 4096, w beats since last snare
    float4 env;     // smoothed (attack/release) x kick, y snare, z hat, w acid
    float4 env2;    // x acid sweep rate (smoothed, signed), y fill 0..1 (snare/hat density), z energy (rms), w active 0..1 (0 = silence)
    float4 extra;   // x scene time mod 1024 s, y acid phase (radians, wraps at 16*pi: use integer multiples), z hat snap index mod 4096, w frame index mod 4096
};

// ---- hashes (deterministic, integer based: no sin() hash precision issues) ----
inline uint fx_hash_u(uint x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x;
}
inline float fx_hash1(uint x) { return float(fx_hash_u(x) & 0xffffffU) / 16777216.0; }
inline float fx_hash2(uint a, uint b) { return fx_hash1(a * 0x9E3779B9U + fx_hash_u(b)); }
inline float fx_hash3(uint a, uint b, uint c) { return fx_hash1(a * 0x9E3779B9U + fx_hash_u(b * 0x85EBCA6BU + fx_hash_u(c))); }
inline float fx_hashf(float2 p, uint seed) {
    int2 i = int2(floor(p));
    return fx_hash3(uint(i.x + 32768), uint(i.y + 32768), seed);
}

inline float2x2 fx_rot(float a) { float c = cos(a), s = sin(a); return float2x2(float2(c, s), float2(-s, c)); }
inline float fx_ease(float x) { x = saturate(x); return x * x * (3.0 - 2.0 * x); }
/// Fast-out snap envelope: 1 right after the event, ~0 after `len` beats.
inline float fx_snap_env(float ageBeats, float len) { return exp(-4.0 * max(ageBeats, 0.0) / max(len, 1e-3)); }
/// Eased 0→1 transition of a snap that started `ageBeats` ago and lasts `len` beats.
inline float fx_snap_ease(float ageBeats, float len) { return 1.0 - pow(1.0 - saturate(ageBeats / max(len, 1e-3)), 3.0); }

/// Soft shoulder: linear-ish below ~0.6, never exceeds `ceil` (scenes must not blow out at full input).
inline float3 fx_tonemap(float3 c, float ceil) {
    c = max(c, 0.0);
    return ceil * (1.0 - exp(-c / max(ceil, 1e-3)));
}

// ---- Flash-safe contrast caps (CLAUDE.md §1b; limiter = FlashDefinition in RenderEngine.swift / Engine.metal) ----
// WCAG 2.x definition: a general flash = a pair of opposing changes of RELATIVE LUMINANCE (linear sRGB,
// Y = 0.2126 R + 0.7152 G + 0.0722 B) of ≥ 0.1 where the darker state is < 0.8; a red flash = a pair of
// opposing changes of (R − G − B) × 320 ≥ 20 (i.e. ≥ 0.0625) involving a saturated red. The limiter detects
// at ΔY 0.09 / Δq 0.05; fast content keeps ΔY ≤ 0.08 and Δ(R − G − B) ≤ 0.045 (linear) so it never counts,
// with margin for fp16/pow/8-bit rounding. Apply after grade + tonemap.
inline float3 fx_srgb_to_lin(float3 c) {
    c = saturate(c);
    return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= 0.04045);
}
inline float3 fx_lin_to_srgb(float3 l) {
    l = saturate(l);
    return select(1.055 * pow(l, float3(1.0 / 2.4)) - 0.055, l * 12.92, l <= 0.0031308);
}
inline float fx_rel_lum(float3 lin) { return dot(lin, float3(0.2126, 0.7152, 0.0722)); }
inline float fx_red_excess(float3 lin) { return max(lin.r - lin.g - lin.b, 0.0); }

/// Absolute WCAG cap of a displayed colour (vs black): relative luminance ≤ maxY, (R − G − B) ≤ maxRed,
/// hue kept (scaled in linear light). Every pixel of content that can drop to black at any time and is
/// capped this way can change at any rate without making a WCAG flash.
inline float3 fx_wcag_cap(float3 c, float maxY, float maxRed) {
    float3 l = fx_srgb_to_lin(c);
    float s = min(1.0, min(maxY / max(fx_rel_lum(l), 1e-6), maxRed / max(fx_red_excess(l), 1e-6)));
    return fx_lin_to_srgb(l * s);
}

/// WCAG layer cap in linear light: the part of `full` above `base` (clamped ≥ 0) is scaled so it adds
/// ≤ maxDY relative luminance and ≤ maxDRed of (R − G − B). Returns the displayed (sRGB) colour.
inline float3 fx_wcag_layer_cap(float3 base, float3 full, float maxDY, float maxDRed) {
    float3 lb = fx_srgb_to_lin(base);
    float3 d = max(fx_srgb_to_lin(full) - lb, 0.0);
    float s = min(1.0, min(maxDY / max(fx_rel_lum(d), 1e-6), maxDRed / max(d.r - d.g - d.b, 1e-6)));
    return fx_lin_to_srgb(lb + d * s);
}

/// Pixel-width anti-aliased line for a distance `d` (in the same units as `fw` = fwidth of the field).
inline float fx_line(float d, float halfWidth, float fw) {
    return 1.0 - smoothstep(halfWidth - fw, halfWidth + fw, d);
}

/// Distance-like coordinate of a regular n-gon (r of the inscribed circle = 1 at the edge midpoints).
inline float fx_ngon_radius(float2 p, float n) {
    float a = atan2(p.y, p.x);
    float seg = 6.2831853 / n;
    float k = a - seg * floor(a / seg) - seg * 0.5;
    return length(p) * cos(k) / cos(seg * 0.5);
}

// ---- V9 palettes ----
// 0 acid neon, 1 UV / black-light, 2 monochrome techno, 3 high-contrast black & white.
// `fx_palette(idx, t)` returns a fully saturated "ink" colour for a cyclic t (0..1). Scenes multiply it
// by their own intensity; `fx_grade(idx, c)` is applied last (the B/W palette hard-thresholds there).
constant float3 FX_PAL[4][4] = {
    { float3(0.55, 1.00, 0.05), float3(1.00, 0.05, 0.62), float3(0.00, 0.90, 1.00), float3(1.00, 0.85, 0.00) },
    { float3(0.35, 0.05, 1.00), float3(0.95, 0.10, 0.85), float3(0.15, 0.55, 1.00), float3(0.70, 0.95, 1.00) },
    { float3(0.80, 0.86, 0.95), float3(0.55, 0.62, 0.72), float3(0.95, 0.97, 1.00), float3(0.95, 0.22, 0.18) },
    { float3(1.00, 1.00, 1.00), float3(0.92, 0.92, 0.92), float3(1.00, 1.00, 1.00), float3(0.85, 0.85, 0.85) },
};

inline int fx_pal_index(float v) { return clamp(int(v + 0.5), 0, 3); }

inline float3 fx_palette(int idx, float t) {
    idx = clamp(idx, 0, 3);
    float x = fract(t) * 4.0;
    int i = int(x) & 3;
    float f = fx_ease(fract(x));
    float3 c = mix(FX_PAL[idx][i], FX_PAL[idx][(i + 1) & 3], f);
    if (idx == 2) {   // monochrome: keep the red accent rare (only near t ~ 0.75..0.85)
        float accent = smoothstep(0.72, 0.78, fract(t)) * (1.0 - smoothstep(0.82, 0.88, fract(t)));
        c = mix(float3(0.78, 0.85, 0.95), FX_PAL[2][3], accent);
    }
    return c;
}

/// Final per-palette grade. B/W: hard contrast on luma (only on the content; never lifts darks).
inline float3 fx_grade(int idx, float3 c) {
    if (idx == 3) {
        float l = vis_luma(c);
        float v = smoothstep(0.16, 0.24, l) * min(l * 2.2, 0.92);
        return float3(v);
    }
    if (idx == 1) {   // UV: crush toward violet-black, keep fluorescent highlights
        return c * float3(0.92, 0.85, 1.05);
    }
    return c;
}

inline float fx_noise(float2 p, uint seed) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = fx_hashf(i, seed), b = fx_hashf(i + float2(1, 0), seed);
    float c = fx_hashf(i + float2(0, 1), seed), d = fx_hashf(i + float2(1, 1), seed);
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

/// Aspect-correct centred coordinates: y in [-1, 1], x in [-aspect, aspect].
inline float2 fx_centered(float2 uv, constant FrameUniforms& f) {
    return (uv - 0.5) * float2(f.misc.z, 1.0) * 2.0;
}

// ---- WCAG two-sided band (linear light) — equal-luminance hue motion ----
/// `lin` scaled to relative luminance `y` (hue kept), channels clipped at 1 (so dark-Y hues such as blue /
/// violet may land below `y`). Black stays black.
inline float3 fx_lin_scale_to_y(float3 lin, float y) {
    lin = max(lin, 0.0);
    return min(lin * (max(y, 0.0) / max(fx_rel_lum(lin), 1e-6)), 1.0);
}

/// Linear colour with R / (R + G + B) ≤ maxRatio: G and B are raised equally when red dominates (clipped at
/// 1). The set {R ≤ maxRatio·(R + G + B)} is convex, so any linear mix of guarded colours stays guarded:
/// with maxRatio < 0.78 no WCAG red flash (saturated red, R/(R+G+B) ≥ 0.8) can come from such content.
inline float3 fx_red_ratio_guard(float3 lin, float maxRatio) {
    lin = max(lin, 0.0);
    float k = 0.5 * (lin.r * (1.0 - maxRatio) / max(maxRatio, 1e-3) - lin.g - lin.b);
    return k > 0.0 ? float3(lin.r, min(lin.g + k, 1.0), min(lin.b + k, 1.0)) : lin;
}

/// Two-sided WCAG band in linear light, per channel: returns `base` moved toward `full` (convex mix, stays in
/// gamut) just far enough that the luminance-weighted channel increases Σ w·max(Δc, 0) ≤ maxUp and decreases
/// Σ w·max(−Δc, 0) ≤ maxDown (w = 0.2126, 0.7152, 0.0722). So Y(result) − Y(base) ∈ [−maxDown, +maxUp], and
/// that stays true after any post-FX that displaces or recombines channels (chroma split, slices, VHS): an
/// equal-luminance hue swap can't turn into a luminance swing downstream. Hue motion that trades R against B
/// (blue weighs 0.07) survives almost untouched; green moves are limited. With maxUp + maxDown ≤ 0.08 nothing
/// that moves only inside the band can make a WCAG luminance transition (≥ 0.1; the engine detects at 0.09 and
/// 8-bit output adds ±0.004 per state).
inline float3 fx_wcag_band(float3 base, float3 full, float maxUp, float maxDown) {
    const float3 w = float3(0.2126, 0.7152, 0.0722);
    float3 d = full - base;
    float up = dot(max(d, 0.0), w), down = dot(max(-d, 0.0), w);
    float s = min(1.0, min(maxUp / max(up, 1e-6), maxDown / max(down, 1e-6)));
    return base + d * s;
}
