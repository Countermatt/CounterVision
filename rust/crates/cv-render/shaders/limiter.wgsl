// Flash limiter: a line-for-line port of the Swift engine's (Sources/VisEngine/Shaders/Engine.metal, "Flash limiter"
// and "Final output"). Read the definition, the budget, the area rule, the recovery mode and the gain policy there;
// this file keeps only the comments that explain port-specific choices.
//
// Port notes:
// - wgpu compiles Metal shaders with fast math (the Swift library uses mathMode = .safe). NaN / Inf tests are done
//   on the bit pattern (`vis_finite`), never with comparisons the compiler may fold, and every value is made finite
//   before any min / max / clamp (whose NaN behaviour is undefined in WGSL).
// - simd_sum is replaced by a workgroup tree reduction; the per-chunk float sums can differ from Metal in the last
//   bits (the full-field mean only). Pixel counts, histograms and V are integers: exact.
// - `unapproved` lives in its own atomic counter buffer (WGSL can't mix atomic and plain access to one struct).

const kHistBins: u32 = 64u;
const kChunkStride: u32 = 136u;   // 8 + 2 * kHistBins
const kChunkAxis: u32 = 2u;
const kBudgetWindow: f32 = 1.1;
const kBudgetUnits: u32 = 132u;
const kPreventMargin: f32 = 0.98;
const kGainDimmedMax: f32 = 0.9998;

struct MeasureParams {
    grid: vec2<u32>, brightness: f32, blackout: f32,
    deltaY: f32, darkMax: f32, deltaRed: f32, redRatio: f32,
    reset: u32, ageStep: u32, bucketShift: u32, bucketMode: u32,
    prevGrid: vec2<u32>, vLimit: u32, linearContent: u32,
    prevBlack: u32, outChanged: u32, outSize: vec2<u32>,
};

struct LimiterParams {
    time: f32, dt: f32, deltaY: f32, darkMax: f32,
    deltaRed: f32, redRatio: f32, partialCount: u32, sampleCount: u32,
    enabled: u32, vLimit: u32, timeShift: f32, areaFraction: f32,
    updateGroupsX: u32, updateGroupsY: u32, prevBlack: u32, pad0: u32,
};

struct LimiterState {
    displayedLuma: f32, gain: f32, measuredLuma: f32, head: u32,
    flashCount: u32, clampedFrames: u32, fullFlags: u32, recover: u32,
    displayedRed: f32, measuredRed: f32, fullExtY: f32, fullExtQ: f32,
    flashTimes: array<f32, 32>,
    flashedThisFrame: u32, flaggedArea: f32, areaFlashes: u32, gainBin: u32,
    recoverFrames: u32, fullInit: u32, pad0: u32, pad1: u32,
};

struct FinalParams { rect: vec2<u32>, outSize: vec2<u32>, brightness: f32, blackout: f32, encoded: u32, linearContent: u32 };

// ---- Helpers ---------------------------------------------------------------------------------------

fn vis_finite(x: f32) -> bool { return (bitcast<u32>(x) & 0x7f800000u) != 0x7f800000u; }
fn vis_finite3(c: vec3<f32>) -> bool { return vis_finite(c.x) && vis_finite(c.y) && vis_finite(c.z); }
fn vis_finite_or(v: f32, fallback: f32) -> f32 { return select(fallback, v, vis_finite(v)); }

fn vis_srgb_eotf1(c: f32) -> f32 { if (c <= 0.04045) { return c / 12.92; } return pow((c + 0.055) / 1.055, 2.4); }
fn vis_srgb_oetf1(l: f32) -> f32 { if (l <= 0.0031308) { return l * 12.92; } return 1.055 * pow(l, 1.0 / 2.4) - 0.055; }
fn vis_srgb_eotf(c: vec3<f32>) -> vec3<f32> { return vec3<f32>(vis_srgb_eotf1(c.x), vis_srgb_eotf1(c.y), vis_srgb_eotf1(c.z)); }
fn vis_srgb_oetf(l: vec3<f32>) -> vec3<f32> { return vec3<f32>(vis_srgb_oetf1(l.x), vis_srgb_oetf1(l.y), vis_srgb_oetf1(l.z)); }

/// THE display transform, shared by the measurement and the final pass: brightness, non-finite → black,
/// blackout → black, saturate. The raw value is tested too (fast math: Inf × brightness must not slip through).
fn vis_display_clamp(raw: vec3<f32>, brightness: f32, blackout: f32) -> vec3<f32> {
    let c = raw * brightness;
    if (!vis_finite3(raw) || !vis_finite3(c) || !vis_finite(brightness) || blackout > 0.5) { return vec3<f32>(0.0); }
    return clamp(c, vec3<f32>(0.0), vec3<f32>(1.0));
}

fn vis_nearest_texel(o: vec2<u32>, rect: vec2<u32>, out: vec2<u32>) -> vec2<u32> {
    let r = max(rect, vec2<u32>(1u));
    let n = max(out, vec2<u32>(1u));
    return min(((2u * o + 1u) * r) / (2u * n), r - 1u);
}

fn vis_first_out(t: u32, rect: u32, out: u32) -> u32 {
    let a = 2u * out * t;
    if (a <= rect) { return 0u; }
    return min((a - rect + 2u * rect - 1u) / (2u * rect), out);
}

fn vis_footprint(g: vec2<u32>, rect: vec2<u32>, out: vec2<u32>) -> u32 {
    let r = max(rect, vec2<u32>(1u));
    let n = max(out, vec2<u32>(1u));
    let wx = vis_first_out(g.x + 1u, r.x, n.x) - vis_first_out(g.x, r.x, n.x);
    let wy = vis_first_out(g.y + 1u, r.y, n.y) - vis_first_out(g.y, r.y, n.y);
    return wx * wy;
}

struct FlashPx { Y: f32, Q: f32, sat: bool };

fn vis_flash_px(lin: vec3<f32>, redRatio: f32) -> FlashPx {
    var o: FlashPx;
    o.Y = dot(lin, vec3<f32>(0.2126, 0.7152, 0.0722));
    o.Q = max(0.0, lin.x - lin.y - lin.z);
    let s = lin.x + lin.y + lin.z;
    o.sat = s > 1e-6 && lin.x >= redRatio * s;
    return o;
}

// Ages and buckets stay packed (port choice: the Metal version unpacks them into arrays; naga's MSL keeps such
// arrays in stack memory, which made the measure pass ~3× slower). a0 = ages 0–3 (one byte each), a1 = ages 4–6
// (bytes 0–2), bk = buckets 0–5 (5 bits each). Same values, same results as the array form.
struct FlashState { extY: f32, extQ: f32, flags: u32, a0: u32, a1: u32, bk: u32 };

fn vis_b(x: u32, i: u32) -> u32 { return (x >> (8u * i)) & 255u; }
fn vis_sat_add4(x: u32, s: u32) -> u32 {
    return min(vis_b(x, 0u) + s, 255u) | (min(vis_b(x, 1u) + s, 255u) << 8u)
         | (min(vis_b(x, 2u) + s, 255u) << 16u) | (min(vis_b(x, 3u) + s, 255u) << 24u);
}
fn vis_min4(x: u32, y: u32) -> u32 {
    return min(vis_b(x, 0u), vis_b(y, 0u)) | (min(vis_b(x, 1u), vis_b(y, 1u)) << 8u)
         | (min(vis_b(x, 2u), vis_b(y, 2u)) << 16u) | (min(vis_b(x, 3u), vis_b(y, 3u)) << 24u);
}
fn vis_lt4(x: u32, n: u32) -> u32 {
    return select(0u, 1u, vis_b(x, 0u) < n) + select(0u, 1u, vis_b(x, 1u) < n)
         + select(0u, 1u, vis_b(x, 2u) < n) + select(0u, 1u, vis_b(x, 3u) < n);
}
fn vis_k5(x: u32, i: u32) -> u32 { return (x >> (5u * i)) & 31u; }
fn vis_bk_sum(x: u32) -> u32 {
    return vis_k5(x, 0u) + vis_k5(x, 1u) + vis_k5(x, 2u) + vis_k5(x, 3u) + vis_k5(x, 4u) + vis_k5(x, 5u);
}
fn vis_bk_max(x: u32, y: u32) -> u32 {
    return max(vis_k5(x, 0u), vis_k5(y, 0u)) | (max(vis_k5(x, 1u), vis_k5(y, 1u)) << 5u)
         | (max(vis_k5(x, 2u), vis_k5(y, 2u)) << 10u) | (max(vis_k5(x, 3u), vis_k5(y, 3u)) << 15u)
         | (max(vis_k5(x, 4u), vis_k5(y, 4u)) << 20u) | (max(vis_k5(x, 5u), vis_k5(y, 5u)) << 25u);
}

fn vis_fresh_state() -> FlashState {
    return FlashState(0.0, 0.0, 0u, 0xFFFFFFFFu, 0xFFFFFFu, 0u);
}

fn vis_unpack(t: vec4<u32>) -> FlashState {
    var f: FlashState;
    f.extY = f32(t.x & 0xFFFFu) / 65535.0;
    f.extQ = f32(t.x >> 16u) / 65535.0;
    f.a0 = t.y;
    f.a1 = t.z & 0xFFFFFFu;
    f.flags = (t.z >> 24u) & 255u;
    f.bk = t.w & 0x3FFFFFFFu;
    return f;
}

fn vis_u16(v: f32, up: bool) -> u32 {
    let x = clamp(vis_finite_or(v, 0.0), 0.0, 1.0) * 65535.0;
    let r = select(floor(x + 0.01), ceil(x - 0.01), up);
    return u32(clamp(r, 0.0, 65535.0));
}

fn vis_pack(f: FlashState) -> vec4<u32> {
    var t: vec4<u32>;
    t.x = vis_u16(f.extY, (f.flags & 1u) != 0u && (f.flags & 8u) == 0u)
        | (vis_u16(f.extQ, (f.flags & 2u) != 0u && (f.flags & 16u) == 0u) << 16u);
    t.y = f.a0;
    t.z = (f.a1 & 0xFFFFFFu) | ((f.flags & 255u) << 24u);
    t.w = f.bk & 0x3FFFFFFFu;
    return t;
}

fn vis_record_transition(f: ptr<function, FlashState>) {
    // age[i] = age[i − 1], age[0] = 0 (the oldest drops out); bucket[0] += 1 (saturating at 31).
    (*f).a1 = (((*f).a1 << 8u) | ((*f).a0 >> 24u)) & 0xFFFFFFu;
    (*f).a0 = (*f).a0 << 8u;
    (*f).bk = ((*f).bk & ~31u) | min(((*f).bk & 31u) + 1u, 31u);
}

fn vis_pending1(up: bool, none: bool, ext: f32, delta: f32) -> u32 {
    let p = select(up, ext >= delta, none);
    return select(0u, 1u, p);
}
fn vis_pending(flags: u32, extY: f32, extQ: f32, dY: f32, dQ: f32) -> u32 {
    return vis_pending1((flags & 1u) != 0u, (flags & 8u) != 0u, extY, dY)
         + vis_pending1((flags & 2u) != 0u, (flags & 16u) != 0u, extQ, dQ);
}

fn vis_budget_k(f: FlashState, p: MeasureParams) -> u32 {
    var c = 0u;
    if (p.bucketMode != 0u) { c = vis_bk_sum(f.bk); }
    else { c = vis_lt4(f.a0, kBudgetUnits) + vis_lt4(f.a1 | 0xFF000000u, kBudgetUnits); }
    return c + vis_pending(f.flags, f.extY, f.extQ, p.deltaY, p.deltaRed);
}

struct Axis { ext: f32, up: bool, none: bool };

/// One axis of the transition state machine (+1 rise, −1 fall, 0).
fn vis_axis(a: ptr<function, Axis>, v: f32, delta: f32, darkMax: f32, allowed: bool) -> i32 {
    let rise = ((*a).none || !(*a).up) && v - (*a).ext >= delta && (*a).ext < darkMax && allowed;
    let fall = ((*a).none || (*a).up) && (*a).ext - v >= delta && v < darkMax && allowed;
    if (rise || fall) {
        (*a).up = rise; (*a).none = false; (*a).ext = v;
        return select(-1, 1, rise);
    }
    if (!(*a).none) { (*a).ext = select(min((*a).ext, v), max((*a).ext, v), (*a).up); }
    return 0;
}

struct FlashTr { riseY: bool, riseQ: bool, any: bool };

fn vis_transitions(f: ptr<function, FlashState>, v: FlashPx, deltaY: f32, darkMax: f32, deltaRed: f32) -> FlashTr {
    var o: FlashTr;
    var ay = Axis((*f).extY, ((*f).flags & 1u) != 0u, ((*f).flags & 8u) != 0u);
    var aq = Axis((*f).extQ, ((*f).flags & 2u) != 0u, ((*f).flags & 16u) != 0u);
    var satE = ((*f).flags & 4u) != 0u;
    let ty = vis_axis(&ay, v.Y, deltaY, darkMax, true);
    let oldQ = aq.ext;
    let oldNoneQ = aq.none;
    let tq = vis_axis(&aq, v.Q, deltaRed, 2.0, satE || v.sat);
    if (tq != 0 || (!oldNoneQ && aq.ext != oldQ)) { satE = v.sat; }
    (*f).extY = ay.ext;
    (*f).extQ = aq.ext;
    (*f).flags = select(0u, 1u, ay.up) | select(0u, 2u, aq.up) | select(0u, 4u, satE) | select(0u, 8u, ay.none)
        | select(0u, 16u, aq.none);
    o.riseY = ty > 0;
    o.riseQ = tq > 0;
    o.any = ty != 0 || tq != 0;
    if (o.any) { vis_record_transition(f); }
    return o;
}

struct MergeAxis { allNone: bool, anyDown: bool, anyPend: bool, minDown: f32, maxUp: f32 };

fn vis_merge_add(m: ptr<function, MergeAxis>, up: bool, none: bool, ext: f32, delta: f32) {
    (*m).allNone = (*m).allNone && none;
    if (none || !up) { (*m).anyDown = true; (*m).minDown = min((*m).minDown, ext); }
    else { (*m).maxUp = max((*m).maxUp, ext); }
    (*m).anyPend = (*m).anyPend || vis_pending1(up, none, ext, delta) != 0u;
}

/// Merged channel into `a`; true if a transition must be added (a source had a pending fall the merge loses).
fn vis_merge_end(m: MergeAxis, delta: f32, a: ptr<function, Axis>) -> bool {
    (*a).none = m.allNone;
    (*a).up = !m.anyDown;
    (*a).ext = select(m.maxUp, m.minDown, m.anyDown);
    return m.anyPend && vis_pending1((*a).up, (*a).none, (*a).ext, delta) == 0u;
}

// ---- Bindings: measure (pass 1) and update (pass 3) --------------------------------------------------

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var prevState: texture_2d<u32>;
@group(0) @binding(2) var nextState: texture_storage_2d<rgba32uint, write>;
@group(0) @binding(3) var<uniform> mp: MeasureParams;
@group(0) @binding(4) var<storage, read_write> partials: array<f32>;
@group(0) @binding(5) var<storage, read> stateR: LimiterState;
@group(0) @binding(6) var<storage, read_write> counters: array<atomic<u32>, 4>;   // [0] = unapproved

fn vis_prev_state(g: vec2<u32>) -> vec4<u32> {
    let p = mp;
    if (all(p.prevGrid == p.grid)) { return textureLoad(prevState, g, 0); }
    let pg = max(p.prevGrid, vec2<u32>(1u));
    let gr = max(p.grid, vec2<u32>(1u));
    let n = max(p.outSize, vec2<u32>(1u));
    var lo = min((g * pg) / gr, pg - 1u);
    var hi = clamp(((g + 1u) * pg + gr - 1u) / gr, lo + 1u, pg);
    let o0 = vec2<u32>(vis_first_out(g.x, gr.x, n.x), vis_first_out(g.y, gr.y, n.y));
    let o1 = vec2<u32>(vis_first_out(g.x + 1u, gr.x, n.x), vis_first_out(g.y + 1u, gr.y, n.y));
    if (p.outChanged == 0u && all(o1 > o0)) {
        lo = vis_nearest_texel(o0, pg, n);
        hi = vis_nearest_texel(o1 - 1u, pg, n) + 1u;
    }
    var m = vis_fresh_state();
    var my = MergeAxis(true, false, false, 1.0, 0.0);
    var mq = MergeAxis(true, false, false, 1.0, 0.0);
    var sat = false;
    for (var y = lo.y; y < hi.y; y++) {
        for (var x = lo.x; x < hi.x; x++) {
            let f = vis_unpack(textureLoad(prevState, vec2<u32>(x, y), 0));
            m.a0 = vis_min4(m.a0, f.a0);
            m.a1 = vis_min4(m.a1, f.a1);
            m.bk = vis_bk_max(m.bk, f.bk);
            vis_merge_add(&my, (f.flags & 1u) != 0u, (f.flags & 8u) != 0u, f.extY, p.deltaY);
            vis_merge_add(&mq, (f.flags & 2u) != 0u, (f.flags & 16u) != 0u, f.extQ, p.deltaRed);
            sat = sat || (f.flags & 4u) != 0u;
        }
    }
    var ay: Axis;
    var aq: Axis;
    let addY = vis_merge_end(my, p.deltaY, &ay);
    let addQ = vis_merge_end(mq, p.deltaRed, &aq);
    m.extY = ay.ext;
    m.extQ = aq.ext;
    m.flags = select(0u, 1u, ay.up) | select(0u, 2u, aq.up) | select(0u, 4u, sat) | select(0u, 8u, ay.none)
        | select(0u, 16u, aq.none);
    if (addY) { vis_record_transition(&m); }
    if (addQ) { vis_record_transition(&m); }
    return vis_pack(m);
}

fn vis_flash_sample(g: vec2<u32>) -> vec3<f32> {
    let c = vis_display_clamp(textureLoad(src, g, 0).rgb, mp.brightness, mp.blackout);
    if (mp.linearContent != 0u) { return c; }
    return vis_srgb_eotf(c);
}

struct FlashStep { next: vec4<u32>, rise: bool, kNow: u32, kNext: u32, gs: f32 };

fn vis_flash_step(lin: vec3<f32>, gain: f32, t: vec4<u32>) -> FlashStep {
    let p = mp;
    var o: FlashStep;
    let v = vis_flash_px(lin * gain, p.redRatio);
    if (p.reset != 0u) {
        var f = vis_fresh_state();
        f.extY = v.Y; f.extQ = v.Q; f.flags = select(0u, 4u, v.sat) | 8u | 16u;
        o.next = vis_pack(f); o.rise = false; o.kNow = 0u; o.kNext = 0u; o.gs = 1.0;
        return o;
    }
    var f = vis_unpack(t);
    f.a0 = vis_sat_add4(f.a0, p.ageStep);
    f.a1 = vis_sat_add4(f.a1, p.ageStep) & 0xFFFFFFu;
    // bucket[i] = bucket[i − shift] (0 below); shift ≤ 6 (6 empties all six buckets).
    f.bk = (f.bk << (5u * min(p.bucketShift, 6u))) & 0x3FFFFFFFu;
    if (p.prevBlack != 0u) {
        _ = vis_transitions(&f, FlashPx(0.0, 0.0, false), p.deltaY, p.darkMax, p.deltaRed);
    }
    o.kNow = vis_budget_k(f, p);
    let extY = f.extY;
    let extQ = f.extQ;
    let tr = vis_transitions(&f, v, p.deltaY, p.darkMax, p.deltaRed);
    o.rise = tr.riseY || tr.riseQ;
    o.kNext = vis_budget_k(f, p);
    let gy = select(1.0, (extY + kPreventMargin * p.deltaY) / max(v.Y, 1e-6), tr.riseY);
    let gq = select(1.0, (extQ + kPreventMargin * p.deltaRed) / max(v.Q, 1e-6), tr.riseQ);
    o.gs = clamp(vis_finite_or(min(gy, gq), 0.0), 0.0, 1.0);
    o.next = vis_pack(f);
    return o;
}

fn vis_flash_slot(o: FlashStep) -> i32 {
    if (!o.rise) { return -1; }
    let bin = i32(min(u32(o.gs * f32(kHistBins)), kHistBins - 1u));
    if (o.kNow >= mp.vLimit) { return i32(kHistBins) + bin; }
    if (o.kNext >= mp.vLimit) { return bin; }
    return -1;
}

var<workgroup> hist: array<atomic<u32>, 128>;
var<workgroup> redAcc: array<vec4<f32>, 256>;
var<workgroup> redV: array<u32, 256>;

// Pass 1: 16×16 workgroups of 16×16 threads (8×8 tiles × 2×2 chunks).
@compute @workgroup_size(16, 16)
fn vis_flash_measure(@builtin(workgroup_id) tg3: vec3<u32>, @builtin(local_invocation_id) t3: vec3<u32>,
                     @builtin(local_invocation_index) tidx: u32) {
    let p = mp;
    if (tidx < 2u * kHistBins) { atomicStore(&hist[tidx], 0u); }
    workgroupBarrier();
    let tg = tg3.xy;
    let t2 = t3.xy;
    let tile = tg / kChunkAxis;
    let chunk = tg % kChunkAxis;
    let x0 = tile.x * p.grid.x / 8u;
    let x1 = (tile.x + 1u) * p.grid.x / 8u;
    let y0 = tile.y * p.grid.y / 8u;
    let y1 = (tile.y + 1u) * p.grid.y / 8u;
    let cx0 = x0 + (x1 - x0) * chunk.x / kChunkAxis;
    let cx1 = x0 + (x1 - x0) * (chunk.x + 1u) / kChunkAxis;
    let cy0 = y0 + (y1 - y0) * chunk.y / kChunkAxis;
    let cy1 = y0 + (y1 - y0) * (chunk.y + 1u) / kChunkAxis;
    var acc = vec4<f32>(0.0);
    var inV = 0u;
    var runSlot = -1;
    var runCount = 0u;
    for (var y = cy0 + t2.y; y < cy1; y += 16u) {
        for (var x = cx0 + t2.x; x < cx1; x += 16u) {
            let g = vec2<u32>(x, y);
            let w = vis_footprint(g, p.grid, p.outSize);
            let lin = vis_flash_sample(g);
            acc += vec4<f32>(lin, 1.0) * f32(w);
            var t = vec4<u32>(0u);
            if (p.reset == 0u) { t = vis_prev_state(g); }
            let o = vis_flash_step(lin, 1.0, t);
            textureStore(nextState, g, o.next);
            if (p.reset != 0u || w == 0u) { continue; }
            if (o.kNow >= p.vLimit) { inV += w; }
            let slot = vis_flash_slot(o);
            if (slot < 0) { continue; }
            if (runCount > 0u && slot != runSlot) {
                atomicAdd(&hist[u32(runSlot)], runCount);
                runCount = 0u;
            }
            runSlot = slot;
            runCount += w;
        }
    }
    if (runCount > 0u) { atomicAdd(&hist[u32(runSlot)], runCount); }
    redAcc[tidx] = acc;
    redV[tidx] = inV;
    workgroupBarrier();
    for (var s = 128u; s > 0u; s >>= 1u) {
        if (tidx < s) {
            redAcc[tidx] += redAcc[tidx + s];
            redV[tidx] += redV[tidx + s];
        }
        workgroupBarrier();
    }
    let base = ((tile.y * 8u + tile.x) * kChunkAxis * kChunkAxis + chunk.y * kChunkAxis + chunk.x) * kChunkStride;
    if (tidx == 0u) {
        let total = redAcc[0];
        partials[base + 0u] = total.x;
        partials[base + 1u] = total.y;
        partials[base + 2u] = total.z;
        partials[base + 3u] = total.w;
        partials[base + 4u] = f32(redV[0]);
        partials[base + 5u] = 0.0;
        partials[base + 6u] = 0.0;
        partials[base + 7u] = 0.0;
    }
    if (tidx < 2u * kHistBins) { partials[base + 8u + tidx] = f32(atomicLoad(&hist[tidx])); }
}

// Pass 3 (dispatched only when dimmed, indirect): re-records the state with the displayed values.
@compute @workgroup_size(16, 16)
fn vis_flash_update(@builtin(global_invocation_id) g3: vec3<u32>) {
    let g = g3.xy;
    let p = mp;
    if (g.x >= p.grid.x || g.y >= p.grid.y) { return; }
    let gain = clamp(vis_finite_or(stateR.gain, 0.0), 0.0, 1.0);
    let lin = vis_flash_sample(g);
    var t = vec4<u32>(0u);
    if (p.reset == 0u) { t = vis_prev_state(g); }
    let shown = vis_flash_step(lin, gain, t);
    textureStore(nextState, g, shown.next);
    if (p.reset != 0u || !shown.rise) { return; }
    let slot = vis_flash_slot(vis_flash_step(lin, 1.0, t));
    if (slot < 0) { return; }
    let refresh = slot >= i32(kHistBins);
    let bin = u32(slot) % kHistBins;
    if ((!refresh || stateR.recover != 0u) && bin >= stateR.gainBin) { atomicAdd(&counters[0], 1u); }
}

// ---- Pass 2: the limiter (own bind group) ------------------------------------------------------------

@group(1) @binding(0) var<uniform> lp: LimiterParams;
@group(1) @binding(1) var<storage, read> partialsR: array<f32>;
@group(1) @binding(2) var<storage, read_write> st: LimiterState;
@group(1) @binding(3) var<storage, read_write> indirect: array<u32, 3>;

struct FullStep { rise: bool, kNext: u32, gs: f32, extY: f32, extQ: f32, flags: u32, any: bool };

fn vis_full_step(Ym: f32, Qm: f32, sat: bool, extY0: f32, extQ0: f32, flags: u32, count: u32) -> FullStep {
    var o: FullStep;
    var ay = Axis(extY0, (flags & 1u) != 0u, (flags & 8u) != 0u);
    var aq = Axis(extQ0, (flags & 2u) != 0u, (flags & 16u) != 0u);
    var satE = (flags & 4u) != 0u;
    let ty = vis_axis(&ay, Ym, lp.deltaY, lp.darkMax, true);
    let oldNoneQ = aq.none;
    let tq = vis_axis(&aq, Qm, lp.deltaRed, 2.0, satE || sat);
    if (tq != 0 || (!oldNoneQ && aq.ext != extQ0)) { satE = sat; }
    let gy = select(1.0, (extY0 + kPreventMargin * lp.deltaY) / max(Ym, 1e-6), ty > 0);
    let gq = select(1.0, (extQ0 + kPreventMargin * lp.deltaRed) / max(Qm, 1e-6), tq > 0);
    o.gs = clamp(vis_finite_or(min(gy, gq), 0.0), 0.0, 1.0);
    o.flags = select(0u, 1u, ay.up) | select(0u, 2u, aq.up) | select(0u, 4u, satE) | select(0u, 8u, ay.none)
        | select(0u, 16u, aq.none);
    o.any = ty != 0 || tq != 0;
    o.rise = ty > 0 || tq > 0;
    o.kNext = count + select(0u, 1u, o.any) + vis_pending(o.flags, ay.ext, aq.ext, lp.deltaY, lp.deltaRed);
    o.extY = ay.ext;
    o.extQ = aq.ext;
    return o;
}

fn vis_full_record(time: f32) {
    st.flashTimes[st.head % 32u] = time;
    st.head = (st.head + 1u) % 32u;
}

var<workgroup> histT: array<f32, 128>;
var<workgroup> totals: array<f32, 5>;

@compute @workgroup_size(256)
fn vis_limiter(@builtin(local_invocation_index) tidx: u32) {
    if (tidx < 2u * kHistBins) {
        var h = 0.0;
        for (var c = 0u; c < lp.partialCount; c++) { h += partialsR[c * kChunkStride + 8u + tidx]; }
        histT[tidx] = h;
    } else if (tidx < 2u * kHistBins + 5u) {
        let k = tidx - 2u * kHistBins;
        var t = 0.0;
        for (var c = 0u; c < lp.partialCount; c++) { t += partialsR[c * kChunkStride + k]; }
        totals[k] = t;
    }
    workgroupBarrier();
    if (tidx != 0u) { return; }

    if (lp.timeShift != 0.0) {
        for (var i = 0u; i < 32u; i++) { st.flashTimes[i] -= lp.timeShift; }
    }
    let totN = totals[3];
    let totV = totals[4];
    let n = max(totN, 1.0);
    let mean = clamp(vec3<f32>(vis_finite_or(totals[0] / n, 0.0), vis_finite_or(totals[1] / n, 0.0),
                               vis_finite_or(totals[2] / n, 0.0)), vec3<f32>(0.0), vec3<f32>(1.0));
    let Ym = dot(mean, vec3<f32>(0.2126, 0.7152, 0.0722));
    let Qm = max(0.0, mean.x - mean.y - mean.z);
    let ssum = mean.x + mean.y + mean.z;
    let satm = ssum > 1e-6 && mean.x >= lp.redRatio * ssum;
    st.measuredLuma = Ym;
    st.measuredRed = Qm;

    var extY = vis_finite_or(st.fullExtY, 0.0);
    var extQ = vis_finite_or(st.fullExtQ, 0.0);
    var flags = st.fullFlags;
    if (st.fullInit == 0u) { extY = Ym; extQ = Qm; flags = select(0u, 4u, satm) | 8u | 16u; st.fullInit = 1u; }
    var count = 0u;
    for (var i = 0u; i < 32u; i++) {
        let age = lp.time - vis_finite_or(st.flashTimes[i], -1000.0);
        if (age < kBudgetWindow) { count++; }
    }
    if (lp.prevBlack != 0u) {
        let b = vis_full_step(0.0, 0.0, false, extY, extQ, flags, count);
        extY = b.extY; extQ = b.extQ; flags = b.flags;
        if (b.any) { vis_full_record(lp.time); count++; }
    }

    var area = 0.0;
    if (totN > 0.0) { area = vis_finite_or(totV / totN, 1.0); }
    st.flaggedArea = area;
    let limit = lp.areaFraction * totN;
    let recover = totN > 0.0 && totV >= limit;
    st.recover = select(0u, 1u, recover);
    if (recover) { st.recoverFrames += 1u; }

    var g = 1.0;
    var cut = kHistBins;
    var flash = false;
    if (lp.enabled != 0u) {
        if (recover) {
            for (var k = 0u; k < kHistBins; k++) {
                if (histT[k] + histT[kHistBins + k] > 0.0) { cut = k; break; }
            }
        } else {
            let allowance = max(limit - totV - 1.0, 0.0);
            var cum = 0.0;
            for (var k = 0u; k < kHistBins; k++) {
                cum += histT[k];
                if (cum > allowance) { cut = k; break; }
            }
        }
        if (cut < kHistBins) { g = f32(cut) / f32(kHistBins); st.areaFlashes += 1u; }
        let f = vis_full_step(Ym * g, Qm * g, satm, extY, extQ, flags, count);
        if (f.rise) {
            if (f.kNext >= lp.vLimit) { g = min(g, g * f.gs); } else { flash = true; }
        }
    }
    g = clamp(vis_finite_or(g, 0.0), 0.0, 1.0);
    if (g < 1.0) { g = min(g, kGainDimmedMax); }
    st.gainBin = cut;
    if (g < 1.0) { st.clampedFrames += 1u; }
    if (flash) { st.flashCount += 1u; }
    st.gain = g;
    st.flashedThisFrame = select(0u, 1u, flash);
    let shownY = Ym * g;
    let shownQ = Qm * g;
    let f2 = vis_full_step(shownY, shownQ, satm, extY, extQ, flags, count);
    if (f2.any) { vis_full_record(lp.time); }
    st.fullExtY = f2.extY;
    st.fullExtQ = f2.extQ;
    st.fullFlags = f2.flags;
    st.displayedLuma = shownY;
    st.displayedRed = shownQ;
    let dimmed = g < 1.0;
    indirect[0] = select(0u, lp.updateGroupsX, dimmed);
    indirect[1] = select(0u, lp.updateGroupsY, dimmed);
    indirect[2] = 1u;
}

// ---- Final output: internal rect → output (nearest texel), brightness, blackout, limiter gain ------------

@group(2) @binding(0) var finalSrc: texture_2d<f32>;
@group(2) @binding(1) var<uniform> fp: FinalParams;
@group(2) @binding(2) var<storage, read> finalState: LimiterState;

@vertex
fn vis_final_vertex(@builtin(vertex_index) vi: u32) -> @builtin(position) vec4<f32> {
    let uv = vec2<f32>(f32((vi << 1u) & 2u), f32(vi & 2u));
    return vec4<f32>(uv * vec2<f32>(2.0, -2.0) + vec2<f32>(-1.0, 1.0), 0.0, 1.0);
}

@fragment
fn vis_final_fragment(@builtin(position) pos: vec4<f32>) -> @location(0) vec4<f32> {
    let t = vis_nearest_texel(vec2<u32>(pos.xy), fp.rect, fp.outSize);
    let c = vis_display_clamp(textureLoad(finalSrc, t, 0).rgb, fp.brightness, fp.blackout);
    let g = clamp(vis_finite_or(finalState.gain, 0.0), 0.0, 1.0);
    let sameSpace = (fp.linearContent != 0u) == (fp.encoded == 0u);
    if (sameSpace && g >= 1.0) { return vec4<f32>(c, 1.0); }
    var lin = c;
    if (fp.linearContent == 0u) { lin = vis_srgb_eotf(c); }
    lin = lin * g;
    if (fp.encoded != 0u) { return vec4<f32>(vis_srgb_oetf(lin), 1.0); }
    return vec4<f32>(lin, 1.0);
}
