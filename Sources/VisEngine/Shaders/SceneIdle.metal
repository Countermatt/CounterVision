// SceneIdle.metal — V11 Idle scene for silence between sets.
// Slow, dark: a breathing seed-of-life outline (flower ring at q2) over a faint drifting moiré of two
// concentric line fields. Driven by engine time (minutes-long cycles), not by beats; if music is present
// it breathes gently on the bar. Mean luma ~0.03–0.06 by design.
// Cost (measured before the logo, base M4, 1080p, p50/p99): q2 ~1.3/1.8 ms, q0 ~0.3/0.5 ms (no moiré, 7 circles).
// With the logo: up to 9 texture taps per pixel inside the logo box at q >= 1 (no seed-of-life loop); not re-measured.
//
// Logo (user request 2026-11-28): the artist logo mask (texture 0, r8, white = logo) centred, tinted by the
// palette, breathing slowly with a soft light sweep; it replaces the seed-of-life rings when present. It covers
// ~4 % of a 16:9 screen at the default size and its brightness only changes slowly (ΔY < 0.1 per bar pulse),
// so it stays well clear of the flash rule.
//
// params: 0 palette, 1 brightness, 2 drift, 3 density, 4 hue, 5 logo amount, 6 logo size (height / screen height)

struct IdleU {
    float4 a;   // x rotation (rad), y breath phase (rad), z drift phase (rad), w hue drift (0..1)
    float4 b;   // x bar pulse (0..1, music only), y quality, z logo present (0/1), w sweep phase (rad)
};

fragment float4 idle_fragment(VisVertexOut in [[stage_in]],
                              constant FrameUniforms& f [[buffer(0)]],
                              constant SceneParams& prm [[buffer(1)]],
                              constant FXMusic& m [[buffer(2)]],
                              constant IdleU& u [[buffer(3)]],
                              texture2d<float> logo [[texture(0)]]) {
    int pal = fx_pal_index(vis_param(prm, 0));
    float bright = vis_param(prm, 1);
    float density = vis_param(prm, 3);
    float hue = vis_param(prm, 4) + u.a.w;
    float2 p = fx_centered(in.uv, f);
    float r = length(p);
    float2 q = fx_rot(u.a.x) * p;
    float fw = max(fwidth(q.x), 1e-4);
    float3 col = float3(0.0);

    if (u.b.y > 0.5) {   // moiré
        float2 c1 = 0.38 * float2(cos(u.a.z), sin(u.a.z * 0.7));
        float k = 30.0 + 40.0 * density;
        float ra = sin(length(q - c1) * k);
        float rb = sin(length(q + c1) * k);
        float mo = pow(saturate(0.5 + 0.5 * ra * rb), 6.0);
        col += fx_palette(pal, hue + 0.5) * mo * 0.12 * smoothstep(1.6, 0.2, r);
    }

    float logoAmt = u.b.z > 0.5 ? saturate(vis_param(prm, 5)) : 0.0;
    if (logoAmt > 0.0) {
        // Upright, centred, square; uv orientation = texture orientation (top-left origin).
        float lh = max(vis_param(prm, 6), 0.1);           // half-height in centred units (y in [-1, 1])
        float breath = 1.0 + 0.015 * sin(u.a.y);
        float2 luv = p / (2.0 * lh * breath) + 0.5;
        constexpr sampler ls(filter::linear, address::clamp_to_zero);
        float mask = 0.0, glow = 0.0;
        if (all(luv > -0.1) && all(luv < 1.1)) {
            mask = logo.sample(ls, luv).r;
            // Soft glow: 8 taps on a ring (cheap, quality >= 1 only).
            if (u.b.y > 0.5) {
                float rr = 0.012;
                for (int i = 0; i < 8; i++) {
                    float a = float(i) * 0.7853982;
                    glow += logo.sample(ls, luv + rr * float2(cos(a), sin(a))).r;
                }
                glow *= 0.125;
            }
        }
        // Slow diagonal light sweep across the logo (~11 s period) + gentle bar breathing with music.
        float sweep = 0.5 + 0.5 * sin(u.b.w + (luv.x + luv.y) * 2.5);
        float level = (0.75 + 0.15 * sweep + 0.06 * sin(u.a.y) + 0.06 * u.b.x) * logoAmt;
        float3 tint = mix(float3(1.0), fx_palette(pal, hue + 0.15 * luv.y), 0.55);
        col *= 1.0 - 0.8 * mask * logoAmt;                    // logo sits on top of the moiré
        col += tint * (mask * level + glow * 0.10 * logoAmt);
        col += fx_palette(pal, hue + 0.75) * 0.012 * (1.0 - saturate(r * 0.7));
        col = fx_grade(pal, col * bright);
        return float4(fx_tonemap(col, 0.6), 1.0);
    }

    float R = 0.36 * (1.0 + 0.05 * sin(u.a.y) + 0.02 * u.b.x);
    float d = abs(length(q) - R);
    for (int i = 0; i < 6; i++) {
        float a = float(i) * 1.0471976;
        d = min(d, abs(length(q - R * float2(cos(a), sin(a))) - R));
    }
    if (u.b.y > 1.5) {   // flower ring (12 more circles)
        for (int i = 0; i < 6; i++) {
            float a = float(i) * 1.0471976;
            d = min(d, abs(length(q - 2.0 * R * float2(cos(a), sin(a))) - R));
            float a2 = a + 0.5235988;
            d = min(d, abs(length(q - 1.7320508 * R * float2(cos(a2), sin(a2))) - R));
        }
    }
    float ln = fx_line(d, 0.0018, fw * 1.2);
    float halo = exp(-d * 70.0) * 0.22;
    float outer = smoothstep(2.0 * R + 0.25, 2.0 * R - 0.1, r);
    col += fx_palette(pal, hue + r * 0.3) * (ln * 0.6 + halo) * outer;
    col += fx_palette(pal, hue + 0.75) * 0.012 * (1.0 - saturate(r * 0.7));
    col = fx_grade(pal, col * bright);
    return float4(fx_tonemap(col, 0.6), 1.0);
}
