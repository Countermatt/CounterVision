// SceneSacredLogo.metal — "Sacred Logo" (user request 2026-11-28): the COUNTERMATT symbol redrawn as a glowing
// wireframe (its 5 rings, wing outlines and stripes, rays — proportions measured from logo/…transparent.png, in units
// of the outer disk radius R = 1) on black with a soft aura.
// (Hexagram, seed-of-life ring, flower-of-life lattice and the ray-tip circles removed at the user's request.)
//
// Flash safety (CLAUDE.md §1b, WCAG 2.x; limiter = Engine.metal), same split as SceneSacred.metal:
//  - SLOW layer (full contrast allowed): dim vignette, aura, and the logo outline itself (static; breathes ±1.5 % over
//    8 bars).
//  - FAST layer (fx_wcag_layer_cap: adds ≤ ΔY 0.07, Δ(R − G − B) 0.04 over the slow layer): the kick brightening of
//    the logo, its acid glow, the kick burst ring.
// Quality: 0 = narrow glow; 1 = medium glow; 2 = full glow.
//
// params: 0 palette, 1 kickSnap, 2 glow, 3 hue, 4 logo size (R in centred units)

struct SacredLogoU {
    float4 a;   // x unused, y unused, z kick env 0..1, w breath scale
    float4 b;   // x kick age (beats), y quality, z acid 0..1, w hue drift
};

inline float sl_seg(float2 p, float2 a, float2 b) {
    float2 pa = p - a, ba = b - a;
    float h = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6));
    return length(pa - ba * h);
}

/// Distance (in R units) to the logo's outline strokes.
inline float sl_logo(float2 q) {
    float d = 1e9;
    // rings: disk edge, black ring outer / inner, inner black ring outer, centre disk
    float r = length(q);
    d = min(d, abs(r - 1.0));
    d = min(d, abs(r - 0.744));
    d = min(d, abs(r - 0.562));
    d = min(d, abs(r - 0.422));
    d = min(d, abs(r - 0.313));
    // wings (mirrored left/right and top/bottom): outer edge, stripe edge, centre line
    float2 w = abs(q);
    d = min(d, sl_seg(w, float2(0.891, 0.456), float2(2.233, 0.171)));
    d = min(d, sl_seg(w, float2(0.986, 0.168), float2(2.233, 0.168)));
    d = min(d, sl_seg(w, float2(2.233, 0.168), float2(2.233, 0.171)));
    d = min(d, sl_seg(w, float2(1.0, 0.0285), float2(2.32, 0.0285)));
    // rays: top x = 0 → 2.35, ±0.212 → 2.17, ±0.425 → 1.67; bottom x = 0 → −1.78, ±0.425 → −1.25
    float ax = abs(q.x);
    d = min(d, sl_seg(float2(ax, q.y), float2(0.0, 1.0), float2(0.0, 2.35)));
    d = min(d, sl_seg(float2(ax, q.y), float2(0.212, 0.977), float2(0.212, 2.17)));
    d = min(d, sl_seg(float2(ax, q.y), float2(0.425, 0.905), float2(0.425, 1.67)));
    d = min(d, sl_seg(float2(ax, q.y), float2(0.0, -1.0), float2(0.0, -1.78)));
    d = min(d, sl_seg(float2(ax, q.y), float2(0.425, -0.905), float2(0.425, -1.25)));
    return d;
}

fragment float4 sacred_logo_fragment(VisVertexOut in [[stage_in]],
                                     constant FrameUniforms& f [[buffer(0)]],
                                     constant SceneParams& prm [[buffer(1)]],
                                     constant FXMusic& m [[buffer(2)]],
                                     constant SacredLogoU& u [[buffer(3)]]) {
    int pal = fx_pal_index(vis_param(prm, 0));
    float kickAmt = vis_param(prm, 1);
    float glowAmt = vis_param(prm, 2);
    float hue = vis_param(prm, 3) + u.b.w;
    float R = max(vis_param(prm, 4), 0.05);
    float quality = u.b.y;
    float2 p = fx_centered(in.uv, f);
    float pr = length(p);
    float2 q = float2(p.x, -p.y) / (R * u.a.w);       // logo units, y up (centred coords have y down); breathing
    float fwq = max(fwidth(q.x), 1e-4);               // one pixel in logo units

    // ---- slow layer: vignette + aura + the static logo outline ----
    float3 bg = fx_palette(pal, hue + 0.5 + m.phrase.y) * 0.016 * (1.0 - 0.5 * min(pr, 1.5));
    // aura: soft halo around the logo (slow: hue per 16 bars, breath per 8 bars), low so it stays a background
    float qr = length(p) / R;
    float az = (qr - 1.2) / 1.1;   // (no pow() with a negative base: undefined under fast math)
    bg += fx_palette(pal, hue + 0.6 + m.phrase.y) * 0.03 * exp(-az * az) * (0.85 + 0.15 * sin(6.2831853 * m.phrase.x));
    float dl = sl_logo(q);
    float core = fx_line(dl, 0.016, fwq * 1.2);
    float glowW = quality < 0.5 ? 0.025 : (quality < 1.5 ? 0.045 : 0.07);   // exp glow: cheap at every quality
    float glow = exp(-dl / glowW) * 0.4 * glowAmt;
    float3 logoCol = fx_palette(pal, hue + 0.1 * q.y);
    float3 slowRaw = bg + logoCol * (core * 0.9 + glow * 0.6);

    // ---- fast layer (capped): kick brightening, hexagram, seed ring, kick burst ----
    float kick = u.a.z * kickAmt;
    float3 fast = logoCol * (core * 0.9 + glow) * kick;
    // kick burst: a ring leaving the disk edge (beats since the kick)
    float rr = 1.0 + u.b.x * 2.2;
    float bz = (length(q) - rr) / max(0.03, fwq * 2.0);
    float burst = exp(-bz * bz) * fx_snap_env(u.b.x, 1.0) * kickAmt;
    fast += fx_palette(pal, hue + m.phase.z * 0.0625) * burst * 0.5;
    // acid: the logo outline glows wider with the acid line
    fast += fx_palette(pal, hue + 0.33 + m.phase.y * 0.1) * fx_line(dl, 0.03, fwq * 1.2) * 0.25 * u.b.z;

    float3 slow = fx_tonemap(fx_grade(pal, slowRaw), 0.6);
    float3 full = fx_tonemap(fx_grade(pal, slowRaw + fast), 0.6);
    return float4(fx_wcag_layer_cap(slow, full, 0.07, 0.04), 1.0);
}
