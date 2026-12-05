// prelude.wgsl — port of VisCommon.metal + SceneCommon.metal (the parts the ported scenes use).
// Prepended (as text) to every scene shader, like the Swift ShaderLibrary does. Keep it in step with the
// Metal originals: golden tests compare the output numerically (cv-render/tests/golden.rs).
//
// Flash safety: the fx_wcag_* helpers implement the same WCAG 2.x caps as SceneCommon.metal. They assume a
// per-pixel flash limiter behind them; the Rust port does NOT have one yet (dev only, not for audiences).

struct FrameUniforms {
    timeBeat: vec4f,   // x time s, y beat, z phase in bar, w bpm
    beatInfo: vec4f,   // x beat fraction, y bar fraction, z quantum, w dt
    bands: vec4f,      // sub, low, mid, high
    bands2: vec4f,     // air, rms, peak, acid
    perc: vec4f,       // kick, snare, hat, acidSweepRate
    viewport: vec4f,   // xy render rect size px, zw 1/size
    uvScale: vec4f,    // xy rect size / texture size, zw texture size px
    misc: vec4f,       // x quality 0..2, y layer, z aspect, w scene time
}

struct SceneParams { v: array<vec4f, 8> }

// Twin of FXMusic (SceneCommon.metal) / cv_core::uniforms::FxMusic.
struct FXMusic {
    phase: vec4f,
    phrase: vec4f,
    snap: vec4f,
    env: vec4f,
    env2: vec4f,
    extra: vec4f,
}

@group(0) @binding(0) var<uniform> f: FrameUniforms;
@group(0) @binding(1) var<uniform> prm: SceneParams;
@group(0) @binding(2) var<uniform> m: FXMusic;

fn vis_param(i: i32) -> f32 { return prm.v[i >> 2u][i & 3]; }

struct VisVertexOut {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,   // 0..1 across the render rect, (0,0) = top-left
}

// Fullscreen triangle.
@vertex
fn vis_fullscreen_vertex(@builtin(vertex_index) vid: u32) -> VisVertexOut {
    let p = vec2f(f32((vid << 1u) & 2u), f32(vid & 2u));
    var o: VisVertexOut;
    o.position = vec4f(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = vec2f(p.x, 1.0 - p.y);
    return o;
}

fn vis_luma(c: vec3f) -> f32 { return dot(c, vec3f(0.2126, 0.7152, 0.0722)); }

// ---- hashes (integer based; u32 arithmetic wraps in WGSL as in Metal) ----
fn fx_hash_u(x0: u32) -> u32 {
    var x = x0;
    x ^= x >> 16u; x *= 0x7feb352du; x ^= x >> 15u; x *= 0x846ca68bu; x ^= x >> 16u;
    return x;
}
fn fx_hash1(x: u32) -> f32 { return f32(fx_hash_u(x) & 0xffffffu) / 16777216.0; }
fn fx_hash2(a: u32, b: u32) -> f32 { return fx_hash1(a * 0x9E3779B9u + fx_hash_u(b)); }
fn fx_hash3(a: u32, b: u32, c: u32) -> f32 { return fx_hash1(a * 0x9E3779B9u + fx_hash_u(b * 0x85EBCA6Bu + fx_hash_u(c))); }

fn fx_rot(a: f32) -> mat2x2f { let c = cos(a); let s = sin(a); return mat2x2f(vec2f(c, s), vec2f(-s, c)); }
fn fx_ease(x0: f32) -> f32 { let x = saturate(x0); return x * x * (3.0 - 2.0 * x); }

/// Soft shoulder, never exceeds `ceiling`.
fn fx_tonemap(c0: vec3f, ceiling: f32) -> vec3f {
    let c = max(c0, vec3f(0.0));
    return ceiling * (1.0 - exp(-c / max(ceiling, 1e-3)));
}

// ---- WCAG caps (see SceneCommon.metal) ----
fn fx_srgb_to_lin(c0: vec3f) -> vec3f {
    let c = saturate(c0);
    return select(pow((c + 0.055) / 1.055, vec3f(2.4)), c / 12.92, c <= vec3f(0.04045));
}
fn fx_lin_to_srgb(l0: vec3f) -> vec3f {
    let l = saturate(l0);
    return select(1.055 * pow(l, vec3f(1.0 / 2.4)) - 0.055, l * 12.92, l <= vec3f(0.0031308));
}
fn fx_rel_lum(lin: vec3f) -> f32 { return dot(lin, vec3f(0.2126, 0.7152, 0.0722)); }
fn fx_red_excess(lin: vec3f) -> f32 { return max(lin.r - lin.g - lin.b, 0.0); }

fn fx_wcag_cap(c: vec3f, maxY: f32, maxRed: f32) -> vec3f {
    let l = fx_srgb_to_lin(c);
    let s = min(1.0, min(maxY / max(fx_rel_lum(l), 1e-6), maxRed / max(fx_red_excess(l), 1e-6)));
    return fx_lin_to_srgb(l * s);
}

fn fx_wcag_layer_cap(base: vec3f, full: vec3f, maxDY: f32, maxDRed: f32) -> vec3f {
    let lb = fx_srgb_to_lin(base);
    let d = max(fx_srgb_to_lin(full) - lb, vec3f(0.0));
    let s = min(1.0, min(maxDY / max(fx_rel_lum(d), 1e-6), maxDRed / max(d.r - d.g - d.b, 1e-6)));
    return fx_lin_to_srgb(lb + d * s);
}

/// Distance-like coordinate of a regular n-gon.
fn fx_ngon_radius(p: vec2f, n: f32) -> f32 {
    let a = atan2(p.y, p.x);
    let seg = 6.2831853 / n;
    let k = a - seg * floor(a / seg) - seg * 0.5;
    return length(p) * cos(k) / cos(seg * 0.5);
}

// ---- V9 palettes: 0 acid neon, 1 UV / black-light, 2 monochrome techno, 3 high-contrast B/W ----
var<private> FX_PAL: array<vec3f, 16> = array<vec3f, 16>(
    vec3f(0.55, 1.00, 0.05), vec3f(1.00, 0.05, 0.62), vec3f(0.00, 0.90, 1.00), vec3f(1.00, 0.85, 0.00),
    vec3f(0.35, 0.05, 1.00), vec3f(0.95, 0.10, 0.85), vec3f(0.15, 0.55, 1.00), vec3f(0.70, 0.95, 1.00),
    vec3f(0.80, 0.86, 0.95), vec3f(0.55, 0.62, 0.72), vec3f(0.95, 0.97, 1.00), vec3f(0.95, 0.22, 0.18),
    vec3f(1.00, 1.00, 1.00), vec3f(0.92, 0.92, 0.92), vec3f(1.00, 1.00, 1.00), vec3f(0.85, 0.85, 0.85),
);

fn fx_pal_index(v: f32) -> i32 { return clamp(i32(v + 0.5), 0, 3); }

fn fx_palette(idx0: i32, t: f32) -> vec3f {
    let idx = clamp(idx0, 0, 3);
    let x = fract(t) * 4.0;
    let i = i32(x) & 3;
    let fr = fx_ease(fract(x));
    var c = mix(FX_PAL[idx * 4 + i], FX_PAL[idx * 4 + ((i + 1) & 3)], fr);
    if (idx == 2) {   // monochrome: rare red accent near t ~ 0.75..0.85
        let accent = smoothstep(0.72, 0.78, fract(t)) * (1.0 - smoothstep(0.82, 0.88, fract(t)));
        c = mix(vec3f(0.78, 0.85, 0.95), FX_PAL[11], accent);
    }
    return c;
}

fn fx_grade(idx: i32, c: vec3f) -> vec3f {
    if (idx == 3) {
        let l = vis_luma(c);
        let v = smoothstep(0.16, 0.24, l) * min(l * 2.2, 0.92);
        return vec3f(v);
    }
    if (idx == 1) { return c * vec3f(0.92, 0.85, 1.05); }
    return c;
}

/// Aspect-correct centred coordinates: y in [-1, 1], x in [-aspect, aspect].
fn fx_centered(uv: vec2f) -> vec2f { return (uv - 0.5) * vec2f(f.misc.z, 1.0) * 2.0; }
