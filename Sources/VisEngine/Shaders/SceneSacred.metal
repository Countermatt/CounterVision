// SceneSacred.metal — V1 Sacred geometry / polyhedra.
// Wireframe 4D/3D polytopes (tesseract, 24-cell, 16-cell, icosahedron, dodecahedron) drawn as instanced
// anti-aliased line quads (additive), folded through a 4D rotation, multiplied into ring / nested
// arrangements (cut every 2 bars), rotation snaps on each kick. Background: faint flower-of-life lattice.
//
// Two passes: (1) the lines (+ glow) are drawn additively into a scene-owned LINE texture (cleared to 0);
// (2) sacred_resolve_fragment draws the background and composes the lines + kick ring over it.
// Flash safety (CLAUDE.md §1b, WCAG 2.x; limiter = Engine.metal): everything that moves fast — every line
// (bar-level 4D/3D rotation of a dense wireframe, kick snaps of the arrangement and the 4D fold, arrangement
// cuts every 2 bars, acid wobble) and the kick ring — sweeps across pixels many times a second, so it is
// composed as a LAYER CAP over the slow background (fx_wcag_layer_cap, linear light): it adds at most ΔY 0.07
// and Δ(R − G − B) 0.04 above it (limiter detects at 0.09 / 0.05). Only the background (dim vignette, slow aura
// halo, lattice ≤ 1/6 turn per 16 bars) carries luminance at full contrast. Measured before the cap: 10–18 % of
// the pixels over the 3 flashes/s budget alone (and 25 % with Kaleido + the glitch pack → dimmed).
// Look: the wireframe keeps full hue; blues / violets / magentas stay vivid (blue weighs 0.07 in Y), greens
// and whites are dimmer (luminance-capped), additive overlaps saturate instead of blowing out.
// Cost (measured before the split, base M4 10-core GPU, 1080p, scene only, p50/p99): q0 ~0.1/0.5 ms,
// q2 ~0.5/1.0 ms. The split adds one clear + one fullscreen resolve (1 texture read, 2 sRGB↔linear round
// trips): not re-measured, needs Instruments. 4K estimate ≈ 3–4× (fill-bound in the glow). Quality: 0 = no
// glow + ≤3 copies + plain background, 1 = narrow glow, 2 = full.
//
// params: 0 palette, 1 shape, 2 speed, 3 fold, 4 copies, 5 kickSnap, 6 glow, 7 lattice, 8 acidWarp, 9 hue

struct SacredLines {
    float4x4 rot4;     // 4D rotation (fold)
    float4x4 rot3;     // 3D rotation (upper 3x3 used)
    float4 proj;       // x 4D eye distance, y 3D eye distance, z global scale, w aspect
    float4 style;      // x core half-width px, y glow px, z intensity, w copies
    float4 layout;     // x ring radius, y snap rotation (rad), z arrangement mode, w acid wobble
    float4 color;      // x palette, y palette offset, z kick env, w acid phase (rad)
};

struct FXEdge { float4 a; float4 b; };

struct SacredOut {
    float4 position [[position]];
    float2 local;      // px: x along the segment (0..len), y across
    float len;
    float3 color;
};

inline float2 sacred_point(float4 p, constant SacredLines& L, int copy, int copies, thread float& depth) {
    float4 q = L.rot4 * p;
    float w = L.proj.x / max(L.proj.x - q.w, 0.35);
    float3 p3 = q.xyz * w;
    p3 = (L.rot3 * float4(p3, 0.0)).xyz;
    float persp = L.proj.y / max(L.proj.y - p3.z, 0.35);
    float2 p2 = p3.xy * persp;
    depth = p3.z;

    int mode = int(L.layout.z + 0.5);
    float snap = L.layout.y;
    float scale = 1.0;
    float rot = snap;
    float2 off = float2(0.0);
    float fc = float(copy);
    if (mode == 0) {            // shape + counter-rotating inner copy
        scale = copy == 0 ? 1.0 : 0.48;
        rot = copy == 0 ? snap : -1.5 * snap;
    } else if (mode == 1) {     // ring of copies around a centre copy
        if (copy == 0) { scale = 0.46; }
        else {
            float a = 6.2831853 * (fc - 1.0) / max(float(copies - 1), 1.0) + 0.5 * snap;
            off = L.layout.x * float2(cos(a), sin(a));
            scale = 0.26;
            rot = a + snap;
        }
    } else {                    // nested multiplication, alternating spin
        scale = pow(0.72, fc);
        rot = snap * ((copy & 1) ? -1.0 : 1.0) + fc * 0.31;
    }
    // acid wobble: a gentle per-copy breathing distortion, integer multiples of the acid phase only
    p2 *= 1.0 + L.layout.w * 0.08 * sin(fc * 1.7 + L.color.w);
    p2 = fx_rot(rot) * p2 * scale + off;
    p2 *= L.proj.z;
    return float2(p2.x / L.proj.w, p2.y);   // aspect-corrected NDC
}

vertex SacredOut sacred_line_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                    constant FrameUniforms& f [[buffer(0)]],
                                    constant SacredLines& L [[buffer(3)]],
                                    const device FXEdge* edges [[buffer(4)]],
                                    constant uint& edgeCount [[buffer(5)]]) {
    uint n = max(edgeCount, 1u);
    uint e = iid % n;
    int copy = int(iid / n);
    int copies = int(L.style.w + 0.5);
    FXEdge E = edges[e];
    float da, db;
    float2 a = sacred_point(E.a, L, copy, copies, da);
    float2 b = sacred_point(E.b, L, copy, copies, db);
    float2 halfVP = 0.5 * f.viewport.xy;
    float2 apx = a * halfVP, bpx = b * halfVP;
    float2 d = bpx - apx;
    float len = length(d);
    float2 dir = len > 1e-3 ? d / len : float2(1.0, 0.0);
    float2 nrm = float2(-dir.y, dir.x);
    float ext = L.style.x + L.style.y + 1.0;
    float u = float(vid & 1u);
    float s = (vid & 2u) ? 1.0 : -1.0;
    float2 pos = mix(apx, bpx, u) + dir * (u * 2.0 - 1.0) * ext + nrm * s * ext;
    SacredOut o;
    o.position = float4(pos / halfVP, 0.0, 1.0);
    o.local = float2(u * len + (u * 2.0 - 1.0) * ext, s * ext);
    o.len = len;
    float depth = 0.5 * (da + db);
    float bright = mix(0.30, 1.0, saturate(depth * 0.45 + 0.55));
    float t = L.color.y + float(e) * 0.013 + float(copy) * 0.11 + depth * 0.08;
    o.color = fx_palette(int(L.color.x + 0.5), t) * bright * L.style.z;
    return o;
}

fragment float4 sacred_line_fragment(SacredOut in [[stage_in]], constant SacredLines& L [[buffer(3)]]) {
    float along = clamp(in.local.x, 0.0, in.len);
    float dist = length(float2(in.local.x - along, in.local.y));
    float hw = L.style.x;
    float core = 1.0 - smoothstep(hw - 0.6, hw + 0.8, dist);
    float g = L.style.y;
    float glow = g > 0.5 ? exp(-(dist * dist) / (g * g * 0.25)) * 0.3 : 0.0;
    return float4(in.color * (core + glow), 0.0);
}

// Slow background (full contrast allowed): dim vignette + flower-of-life lattice (sRGB-encoded).
inline float3 sacred_background(float2 p, int pal, float lattice, float hue, float quality, constant FXMusic& m) {
    float r = length(p);
    float3 col = fx_palette(pal, hue + 0.5 + m.phrase.y) * 0.018 * (1.0 - 0.5 * r);
    // aura: soft halo where the geometry lives (slow: hue per 16 bars, breathing per 8 bars), so the scene keeps
    // presence now that the moving lines are luminance-capped. ≤ ~0.003 relative luminance, every quality (kept low: as an
    // additive overlay it raises the encoded level of the layer below, see MixDimmingTests).
    float halo = exp(-pow((r - 0.5) / 0.5, 2.0)) * (0.85 + 0.15 * sin(6.2831853 * m.phrase.x));
    col += fx_palette(pal, hue + 0.6 + m.phrase.y) * 0.035 * halo;
    if (quality > 0.5 && lattice > 0.001) {
        float2 q = fx_rot(6.2831853 * m.phrase.y / 6.0) * p * 3.2;
        // skewed (triangular lattice) coordinates
        float2 sk = float2(q.x - q.y * 0.57735027, q.y * 1.1547005);
        float2 base = floor(sk);
        float dmin = 10.0;
        for (int j = -1; j <= 2; j++) {
            for (int i = -1; i <= 2; i++) {
                float2 c = base + float2(i, j);
                float2 cp = float2(c.x + c.y * 0.5, c.y * 0.8660254);
                dmin = min(dmin, abs(length(q - cp) - 1.0));
            }
        }
        float fw = fwidth(q.x) * 1.2;
        float ln = fx_line(dmin, 0.012, fw);
        float fade = smoothstep(1.9, 0.2, r);
        col += fx_palette(pal, hue + 0.25 + r * 0.2) * ln * lattice * 0.3 * fade;
    }
    return col;
}

// Resolve: background + (lines + kick ring) as a WCAG layer cap over it (see the header).
fragment float4 sacred_resolve_fragment(VisVertexOut in [[stage_in]],
                                        texture2d<float> lines [[texture(0)]],
                                        constant FrameUniforms& f [[buffer(0)]],
                                        constant SceneParams& prm [[buffer(1)]],
                                        constant FXMusic& m [[buffer(2)]]) {
    int pal = fx_pal_index(vis_param(prm, 0));
    float hue = vis_param(prm, 9);
    float2 p = fx_centered(in.uv, f);
    float3 bg = sacred_background(p, pal, vis_param(prm, 7), hue, f.misc.x, m);
    // kick ring: radius grows with beats since the kick (fast: part of the capped layer)
    float r = length(p);
    float age = m.snap.y;
    float rr = 0.25 + age * 1.6;
    float ring = exp(-pow((r - rr) * 45.0, 2.0)) * fx_snap_env(age, 1.0) * vis_param(prm, 5);
    float3 fast = max(lines.read(uint2(in.position.xy)).rgb, 0.0) + fx_palette(pal, hue + m.phase.z * 0.0625) * ring * 0.35;
    return float4(fx_wcag_layer_cap(bg, bg + fast, 0.07, 0.04), 1.0);
}
