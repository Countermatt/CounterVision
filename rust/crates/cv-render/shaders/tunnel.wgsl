// tunnel.wgsl — port of SceneTunnel.metal (V4 Geometric tunnel). Same maths, same flash-safety layering:
//   STATIC side edges + core glow (slow) at full contrast; TRAVEL rings / panels fade to ΔY ≤ 0.08 over
//   STATIC from 1.8 ring passes/s (u.c.x = 1); DETAIL always ≤ ΔY 0.04 over TRAVEL.
// params: 0 palette, 1 sides, 2 speed (index), 3 phraseBars, 4 lineWidth, 5 panels, 6 acidTwist,
//         7 kickPulse, 8 fog, 9 hue

struct TunnelU {
    a: vec4f,   // x rotation (rad), y travel (rings, mod 64), z snare seed, w snare hit 0..1
    b: vec4f,   // x palette offset, y hat sparkle, z kick env * pulse, w acid twist amount
    c: vec4f,   // x fast-layer amount 0..1
}
@group(0) @binding(3) var<uniform> u: TunnelU;

@fragment
fn tunnel_fragment(in: VisVertexOut) -> @location(0) vec4f {
    let pal = fx_pal_index(vis_param(0));
    let sides = clamp(vis_param(1), 3.0, 12.0);
    let lw = vis_param(4);
    let panels = vis_param(5);
    let fog = vis_param(8);
    var p = fx_centered(in.uv);
    let r0 = length(p);
    p = fx_rot(u.a.x) * p;

    let rp = max(fx_ngon_radius(p, sides), 1e-3);
    let z = 0.55 / rp;
    var a = atan2(p.y, p.x);
    a += u.b.w * sin(z * 0.9 + 0.5 * m.extra.y) * 0.2 * (6.2831853 / sides);
    let uSide = (a / 6.2831853 + 0.5) * sides;
    let v = z * 2.0 + u.a.y;

    let dv = max(fwidth(v), 1e-4);
    let du = max(fwidth(uSide), 1e-4);
    let ringD = abs(fract(v + 0.5) - 0.5);
    let edgeD = abs(fract(uSide + 0.5) - 0.5);
    let fast = saturate(u.c.x);
    var ring = 1.0 - smoothstep(lw * dv, (lw + 1.2 + 2.5 * fast) * dv, ringD);
    var edge = 1.0 - smoothstep(lw * du, (lw + 1.2) * du, edgeD);
    ring *= 1.0 - smoothstep(0.12, 0.35, dv);
    edge *= 1.0 - smoothstep(0.12, 0.35, du);

    let ringIdx = floor(v);
    let sideIdx = floor(uSide);
    let ri = u32((ringIdx + 6400.0) % 64.0);   // WGSL float % = x - y * trunc(x / y), as Metal fmod
    let si = u32(clamp(sideIdx, 0.0, 15.0));
    let ph = fx_hash2(ri, si + 101u);
    var panel = 0.0;
    var panelSub = 0.0;
    if (ph < panels * 0.45) {
        panel = 0.10;
        if (f.misc.x > 0.5) {
            let sub = abs(fract(fract(v) * 6.0 + (ph * 3.0)) - 0.5);
            panelSub = 0.12 * (1.0 - smoothstep(0.18, 0.18 + 6.0 * dv, sub));
        }
    }
    let sn = fx_hash3(ri, si, u32(u.a.z));
    let snareLit = select(0.0, 1.0, sn < 0.08) * u.a.w * smoothstep(1.0, 1.6, z) * 0.6;

    let fogK = exp(-z * 0.32 * fog);
    let nearK = exp(-z * 1.2);
    let t = u.b.x + ringIdx * 0.031 + sideIdx * 0.07;
    let ink = fx_palette(pal, t);
    let ink2 = fx_palette(pal, t + 0.5);
    let inkE = fx_palette(pal, u.b.x + sideIdx * 0.07);
    let kick = u.b.z;
    let pulse = 0.8 + 0.9 * kick * nearK;
    let glow = fx_palette(pal, u.b.x + 0.25) * 0.02 * smoothstep(0.6, 0.0, r0);
    let edgeC = inkE * edge * pulse;
    let colS = edgeC * fogK + glow;
    let colT = (max(ink * ring * 0.8, edgeC) + ink2 * (panel + snareLit)) * fogK + glow;
    var det = ink2 * panelSub;
    if (f.misc.x > 0.5) { det += vec3f(1.0) * ring * edge * u.b.y * 0.8; }
    let colD = colT + det * fogK;
    let o0 = fx_tonemap(fx_grade(pal, colS), 0.9);
    let o1 = fx_tonemap(fx_grade(pal, colT), 0.9);
    let o2 = fx_tonemap(fx_grade(pal, colD), 0.9);
    let fastK = saturate(u.c.x);
    let slow = fx_wcag_layer_cap(o1, o2, 0.04, 0.03);
    let fastC = fx_wcag_layer_cap(o0, o2, 0.08, 0.045);
    var outc: vec3f;
    if (fastK >= 1.0) { outc = fastC; } else if (fastK <= 0.0) { outc = slow; } else { outc = mix(slow, fastC, fastK); }
    return vec4f(outc, 1.0);
}
