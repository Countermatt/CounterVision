// Engine.metal — composite, transitions, flash limiter, final output, built-in post effect.
// Compiled once at RenderEngine init with VisCommon.metal prepended.

// ---- Layer composite (fixed-function blending does the dst part; see BlendMode in Swift) ----
struct CompositeParams { float opacity; uint mode; float pad0; float pad1; };

fragment float4 vis_composite_fragment(VisVertexOut in [[stage_in]],
                                       texture2d<float> layer [[texture(0)]],
                                       constant CompositeParams& c [[buffer(2)]]) {
    float4 s = layer.read(uint2(in.position.xy));
    float op = c.opacity;
    switch (c.mode) {
        case 0: return s * op;                                      // alpha:   one, 1-srcA
        case 1: return float4(s.rgb * op, 0.0);                     // add:     one, one
        case 2: { float3 v = saturate(s.rgb) * op; return float4(v, 0.0); } // screen: one, 1-srcColor
        default: return float4(mix(float3(1.0), s.rgb, op), 1.0);   // multiply: zero, srcColor
    }
}

// ---- Scene transitions ----
struct TransitionParams { float progress; uint kind; float softness; float pad; };

fragment float4 vis_transition_fragment(VisVertexOut in [[stage_in]],
                                        texture2d<float> from [[texture(0)]],
                                        texture2d<float> to [[texture(1)]],
                                        constant TransitionParams& t [[buffer(2)]]) {
    uint2 px = uint2(in.position.xy);
    float4 a = from.read(px);
    float4 b = to.read(px);
    float p = saturate(t.progress);
    if (t.kind == 2) { // wipe, left -> right with soft edge
        float s = max(t.softness, 1e-4);
        float e = p * (1.0 + s);
        float m = 1.0 - smoothstep(e - s, e, in.uv.x);
        return mix(a, b, m);
    }
    return mix(a, b, p); // crossfade
}

// ---- Flash limiter -----------------------------------------------------------------------------------
// This library is compiled with mathMode = .safe so isnan/isinf are honoured (NaN must never bypass it).
//
// Definition (CLAUDE.md §1b, user decision 2026-11-16: WCAG 2.x), evaluated per pixel on the DISPLAYED values
// in linear light (internal values are sRGB-encoded unless MeasureParams.linearContent; sRGB EOTF).
//
// Displayed = measured (rt-review 5 B1): the final pass shows every output pixel as exactly ONE internal texel
// (nearest texel, `vis_nearest_texel`), through the same clamp / EOTF as the measurement (`vis_display_clamp`),
// times the gain in linear light. A filtered upscale can't be measured at internal resolution: bilinear blends
// create output transitions no texel makes — sub-threshold swings next to bright texels, exempt bright swings
// next to black, fp16 values > 1 that measure as a constant 1, and (even in linear light, where the blend is
// convex) texels that flash at DIFFERENT times, each within its budget, add up in the blended output pixel.
// Each texel is weighted by its output footprint (`vis_footprint`: the output pixels showing it), so the area
// rule and the full-field mean are in OUTPUT pixels.
//
//  - relative luminance Y = 0.2126 R + 0.7152 G + 0.0722 B (linear Rec.709 / sRGB primaries);
//  - GENERAL transition: Y moved by ≥ ΔY against its running extreme since the last transition (the minimum
//    after a fall, the maximum after a rise), with the darker of the two states < darkMax;
//  - RED transition (WCAG 2.2 / Trace Center): q = max(0, R − G − B) (linear; WCAG's (R−G−B)×320 ≥ 20 ⇔
//    Δq ≥ 0.0625) moved by ≥ Δq against its running extreme, and either state is saturated red,
//    R / (R + G + B) ≥ redRatio (0.8);
//  - a FLASH is a pair of opposing transitions: a pixel flashes more than `cap` (3) times in a second when it
//    makes ≥ 2·cap + 1 (7) transitions in it. A frame's Y and red transitions of one pixel count as one.
// Detection thresholds carry a margin for the 8-bit output quantisation (±½ code moves Y by ≤ 0.0045 per state;
// q by ≈ 0.010 for the worst PAIR of states near the threshold, see FlashDefinition): ΔY 0.09 (WCAG 0.1),
// darkMax 0.81 (0.8), Δq 0.05 (0.0625), redRatio 0.78 (0.8) — the GPU counts at least every transition the
// displayed 8-bit frames make. darkMax 0.81 is sound because an output pixel shows exactly one texel (no blend
// can turn a texel's exempt bright swing into a darker one): a measured darker state ≥ 0.81 is displayed ≥ 0.805.
// Running extremes (no hold window, no time-out) catch creeping swings in steps of any size.
//
// Budget (per pixel and for the full-field mean): K = transitions within kBudgetWindow (1.1 s) + PENDING falls
// (one per channel whose last transition was a rise — a fall can't be prevented, so it is counted up front).
// A pixel is "in V" when K ≥ vLimit = 2·cap + 1. Only RISES can be prevented (dimming can't stop a fall) and a
// rise adds 2 to K (3 when Y and red rise together), a fall adds 0 (transition − pending), aging only lowers it:
// V grows only through rises of pixels that reach vLimit with them ("joins").
// The area rule — a HARD invariant: V < areaFraction (25 %) of the output area after every frame (V, N in output
// pixels, footprint-weighted):
//   joins allowed this frame ≤ areaFraction·N − V − 1 (histogram J of the footprint of the joins by the gain
//   each needs, the largest gain keeping the joins within the allowance); rises of pixels already in V
//   (histogram R) don't grow V and pass. Nothing else grows V, so normal operation never reaches the limit.
//   RECOVERY: V ≥ the limit — reachable only when V is re-based: a render-rect change (merged history, see
//   vis_prev_state), an output-size change (new footprints), "strobe allowed" switched off (smaller budget) or
//   a stricter operator flashThreshold (lower Δ: pending falls are re-evaluated, K can grow by up to 2).
//   Every J and R rise is prevented until V < the limit: K then only ages (falls add 0), so V never grows and
//   within 1.1 s every K is back under vLimit. After the exit, joins are allowed again but only up to
//   V ≤ limit − 1 (the normal allowance), so recovery can't re-trigger by itself.
//   LimiterState.recover = 1 while recovering (UI flag: FrameStatsSnapshot.limiterRecovering). The engine
//   defers GOVERNOR scale changes while ≥ half the limit is over budget (≤ 1.2 s, RenderEngine.governedScale).
// Effective budget: a rise is allowed while K ≤ 2·cap − 2 (4) → 3 flashes per 1.1–1.2 s ≈ 2.5–2.7 flashes/s.
// Full field: the mean linear RGB of the frame through the same state machine and budget, with thresholds of
// at least areaFraction (what 25 % of the area swinging fully gives; LimiterParams.deltaY/deltaRed):
// catches finely interleaved flashing that no single pixel's budget sees.
//
// Gain policy (monotone): the final pass applies the gain in LINEAR light (out = OETF(g · EOTF(c)) for an
// encoded output), so displayed Y = g·Y and displayed q = g·q exactly and the saturated-red ratio doesn't change.
// The stored gain is exactly 1 (not dimmed) or ≤ kGainDimmedMax; every pass tests "dimmed" as g < 1.
// A rise at gain g needs g·Y − ext ≥ ΔY (or g·q − ext ≥ Δq): monotone in g, so the rises at the chosen gain are
// a subset of the rises at gain 1 (pass 1). A pixel's rises are all prevented at g ≤ gs = min over its rising
// channels of (ext + 0.98·Δ) / value, i.e. its displayed swing stays below 0.98 of the detection threshold
// (< 0.1 ΔY / 0.0625 Δq after 8-bit rounding). The frame gain is a histogram bin's lower edge k/64 ≤ gs of every
// prevented pixel. A dip of the gain makes bright pixels FALL (transitions, K unchanged) and their return is a
// rise counted against their budget like any other (the limiter's own pumping is part of the accounting).
//
// Dispatches (one serial compute encoder):
//  1. vis_flash_measure — per pixel at gain 1: next state, K before, rise → join (J) / refresh (R) histograms
//     of gs; partial sums per chunk (8×8 tiles × 2×2 chunks): Σ linear RGB, pixels, pixels in V — all weighted
//     by the pixel's output footprint.
//  2. vis_limiter — area rule + full-field rule → one gain; writes the indirect dispatch size of pass 3:
//     the whole grid if gain < 1, else 0 threadgroups (a valid empty dispatch).
//  3. vis_flash_update — only when dimmed: recomputes the next state with the displayed values. Records
//     every displayed transition (truthful); counts any displayed rise the limiter didn't approve in
//     LimiterState.unapproved (must stay 0 — a test invariant).
//
// Per-pixel state: one rgba32Uint texel (16 B) at internal resolution, double-buffered (read the previous —
// merged over the source footprint after a render-rect change — write the other):
//   x = extY (unorm16) | extQ (unorm16) << 16             running extremes (min rounded down, max rounded up)
//   y = age0 | age1 << 8 | age2 << 16 | age3 << 24         ages of the last 7 transitions, newest first,
//   z = age4 | age5 << 8 | age6 << 16 | flags << 24        1/120 s units (exact integer steps from the CPU clock),
//                                                           255 = none; flags: 1 = Y rising, 2 = q rising,
//                                                           4 = the q extreme is saturated red, 8 / 16 = Y / q
//                                                           has made no transition yet (extreme = first value,
//                                                           either direction counts; pending counted as 1)
//   w = 6 × 5-bit transition counts in 0.22 s buckets (newest first): the "strobe allowed" budget (cap > 3,
//       2·cap + 1 > 7 ages) sums them = transitions within 1.1–1.32 s (conservative).
// Both budgets are maintained every frame, so toggling "strobe allowed" never reinterprets state.

constant uint kHistBins = 64;
constant uint kChunkStride = 8 + 2 * kHistBins;  // per chunk: ΣR, ΣG, ΣB, pixels, pixels in V, -, -, -, J[64], R[64]
constant uint kChunkAxis = 2;                     // chunks per tile axis: 8×8 tiles × 2×2 chunks = 256 threadgroups
constant float kBudgetWindow = 1.1;               // seconds over which flash budgets count transitions
constant uint kBudgetUnits = 132;                 // kBudgetWindow in 1/120 s units
constant float kPreventMargin = 0.98;             // prevented swings stay below 98 % of the detection threshold
constant float kGainDimmedMax = 0.9998;           // a dimmed frame's gain is ≤ this (so "dimmed" ⇔ gain < 1 everywhere)

struct MeasureParams {
    float4 uvScale; uint2 grid; float brightness; float blackout;
    float deltaY; float darkMax; float deltaRed; float redRatio;
    uint reset; uint ageStep; uint bucketShift; uint bucketMode;  // bucketMode: 1 = strobe budget (buckets)
    uint2 prevGrid; uint vLimit; uint linearContent;
    uint prevBlack; uint outChanged; uint2 outSize;               // prevBlack: last frame was displayed black;
};                                                                // outSize: main output (footprint weights);
                                                                  // outChanged: outSize differs from last frame

inline float vis_finite_or(float v, float fallback) { return (isnan(v) || isinf(v)) ? fallback : v; }

inline float vis_srgb_eotf1(float c) { return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4); }
inline float vis_srgb_oetf1(float l) { return l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1.0 / 2.4) - 0.055; }
inline float3 vis_srgb_eotf(float3 c) { return float3(vis_srgb_eotf1(c.r), vis_srgb_eotf1(c.g), vis_srgb_eotf1(c.b)); }
inline float3 vis_srgb_oetf(float3 l) { return float3(vis_srgb_oetf1(l.r), vis_srgb_oetf1(l.g), vis_srgb_oetf1(l.b)); }

/// THE display transform, shared by the measurement and the final pass (so they can't drift): brightness,
/// non-finite → black, blackout → black, saturate. Result in the content's own space (sRGB-encoded unless
/// linearContent).
inline float3 vis_display_clamp(float3 raw, float brightness, float blackout) {
    float3 c = raw * brightness;
    if (any(isnan(c)) || any(isinf(c)) || blackout > 0.5) return float3(0.0);
    return saturate(c);
}

/// Output pixel o → the ONE internal texel it shows: floor((2o + 1)·rect / (2·out)) per axis (the texel under
/// the output pixel's centre). Mirrored in UpscaleFlashTests.texel.
inline uint2 vis_nearest_texel(uint2 o, uint2 rect, uint2 out) {
    uint2 r = max(rect, uint2(1)), n = max(out, uint2(1));
    return min(((2u * o + 1u) * r) / (2u * n), r - 1u);
}

/// First output index (one axis) showing texel t or a later one: ceil((2·out·t − rect) / (2·rect)), ≥ 0, ≤ out.
inline uint vis_first_out(uint t, uint rect, uint out) {
    uint a = 2u * out * t;
    return a <= rect ? 0u : min((a - rect + 2u * rect - 1u) / (2u * rect), out);
}

/// Output pixels showing texel g (its footprint; 0 if none, e.g. when the output is smaller than the rect).
inline uint vis_footprint(uint2 g, uint2 rect, uint2 out) {
    uint2 r = max(rect, uint2(1)), n = max(out, uint2(1));
    uint wx = vis_first_out(g.x + 1u, r.x, n.x) - vis_first_out(g.x, r.x, n.x);
    uint wy = vis_first_out(g.y + 1u, r.y, n.y) - vis_first_out(g.y, r.y, n.y);
    return wx * wy;
}

/// Displayed linear RGB of a source pixel at gain 1 (exactly what the final pass shows for it).
inline float3 vis_flash_sample(texture2d<float> src, uint2 g, constant MeasureParams& p) {
    float3 c = vis_display_clamp(src.read(g).rgb, p.brightness, p.blackout);
    return p.linearContent != 0 ? c : vis_srgb_eotf(c);
}

struct FlashPx { float Y; float Q; bool sat; };

inline FlashPx vis_flash_px(float3 lin, float redRatio) {
    FlashPx o;
    o.Y = dot(lin, float3(0.2126, 0.7152, 0.0722));
    o.Q = max(0.0, lin.r - lin.g - lin.b);
    float s = lin.r + lin.g + lin.b;
    o.sat = s > 1e-6 && lin.r >= redRatio * s;
    return o;
}

struct FlashState { float extY; float extQ; uint flags; uint age[7]; uint bucket[6]; };

inline FlashState vis_unpack(uint4 t) {
    FlashState f;
    f.extY = float(t.x & 0xFFFFu) / 65535.0;
    f.extQ = float(t.x >> 16) / 65535.0;
    for (uint i = 0; i < 4; i++) f.age[i] = (t.y >> (8u * i)) & 255u;
    for (uint i = 0; i < 3; i++) f.age[4 + i] = (t.z >> (8u * i)) & 255u;
    f.flags = (t.z >> 24) & 255u;
    for (uint i = 0; i < 6; i++) f.bucket[i] = (t.w >> (5u * i)) & 31u;
    return f;
}

/// Extremes are stored conservatively: a minimum (channel falling/idle) rounded down, a maximum (rising) up.
inline uint vis_u16(float v, bool up) {
    float x = saturate(vis_finite_or(v, 0.0)) * 65535.0;   // ±0.01: an unpacked k/65535 re-packs to k (no drift)
    return uint(clamp(up ? ceil(x - 0.01) : floor(x + 0.01), 0.0, 65535.0));
}

inline uint4 vis_pack(FlashState f) {
    uint4 t;
    t.x = vis_u16(f.extY, (f.flags & 1u) != 0 && (f.flags & 8u) == 0) | vis_u16(f.extQ, (f.flags & 2u) != 0 && (f.flags & 16u) == 0) << 16;
    t.y = f.age[0] | f.age[1] << 8 | f.age[2] << 16 | f.age[3] << 24;
    t.z = f.age[4] | f.age[5] << 8 | f.age[6] << 16 | (f.flags & 255u) << 24;
    t.w = 0;
    for (uint i = 0; i < 6; i++) t.w |= min(f.bucket[i], 31u) << (5u * i);
    return t;
}

inline void vis_record_transition(thread FlashState& f) {
    for (uint i = 6; i > 0; i--) f.age[i] = f.age[i - 1];
    f.age[0] = 0;
    f.bucket[0] = min(f.bucket[0] + 1, 31u);
}

/// Pending (unpreventable) falls: one per channel that is rising, or that hasn't made a transition yet and
/// could still fall from its first value (extreme ≥ the threshold).
inline uint vis_pending1(bool up, bool none, float ext, float delta) { return (none ? ext >= delta : up) ? 1u : 0u; }
inline uint vis_pending(uint flags, float extY, float extQ, float dY, float dQ) {
    return vis_pending1((flags & 1u) != 0, (flags & 8u) != 0, extY, dY)
         + vis_pending1((flags & 2u) != 0, (flags & 16u) != 0, extQ, dQ);
}

/// K: transitions within the budget window + pending falls (see the header).
inline uint vis_budget_k(FlashState f, constant MeasureParams& p) {
    uint c = 0;
    if (p.bucketMode != 0) { for (uint i = 0; i < 6; i++) c += f.bucket[i]; }
    else { for (uint i = 0; i < 7; i++) c += f.age[i] < kBudgetUnits ? 1u : 0u; }
    return c + vis_pending(f.flags, f.extY, f.extQ, p.deltaY, p.deltaRed);
}

/// One axis of the transition state machine. `none`: no transition yet — the extreme stays the first value and
/// a change of ≥ delta either way is a transition. Returns +1 rise, −1 fall, 0.
inline int vis_axis(thread float& ext, thread bool& up, thread bool& none, float v, float delta, float darkMax,
                    bool allowed) {
    bool rise = (none || !up) && v - ext >= delta && ext < darkMax && allowed;
    bool fall = (none || up) && ext - v >= delta && v < darkMax && allowed;
    if (rise || fall) { up = rise; none = false; ext = v; return rise ? 1 : -1; }
    if (!none) ext = up ? max(ext, v) : min(ext, v);
    return 0;
}

struct FlashTr { bool riseY; bool riseQ; bool any; };

/// One displayed frame (Y, q, sat) through the per-pixel transition state machine.
inline FlashTr vis_transitions(thread FlashState& f, FlashPx v, constant MeasureParams& p) {
    FlashTr o;
    bool upY = (f.flags & 1u) != 0, upQ = (f.flags & 2u) != 0, satE = (f.flags & 4u) != 0;
    bool noneY = (f.flags & 8u) != 0, noneQ = (f.flags & 16u) != 0;
    int ty = vis_axis(f.extY, upY, noneY, v.Y, p.deltaY, p.darkMax, true);
    float oldQ = f.extQ;
    bool oldNoneQ = noneQ;
    int tq = vis_axis(f.extQ, upQ, noneQ, v.Q, p.deltaRed, 2.0, satE || v.sat);
    if (tq != 0 || (!oldNoneQ && f.extQ != oldQ)) satE = v.sat;   // the extreme's state moved: its saturation
    f.flags = (upY ? 1u : 0u) | (upQ ? 2u : 0u) | (satE ? 4u : 0u) | (noneY ? 8u : 0u) | (noneQ ? 16u : 0u);
    o.riseY = ty > 0;
    o.riseQ = tq > 0;
    o.any = ty != 0 || tq != 0;
    if (o.any) vis_record_transition(f);
    return o;
}

/// Merge accumulator of one channel over a footprint.
struct MergeAxis { bool allNone; bool anyDown; bool anyPend; float minDown; float maxUp; };

inline void vis_merge_add(thread MergeAxis& m, bool up, bool none, float ext, float delta) {
    m.allNone = m.allNone && none;
    if (none || !up) { m.anyDown = true; m.minDown = min(m.minDown, ext); }
    else m.maxUp = max(m.maxUp, ext);
    m.anyPend = m.anyPend || vis_pending1(up, none, ext, delta) != 0;
}

/// Merged channel: flags bits (up, none) and extreme; true if a transition must be added (a source had a
/// pending fall the merged state doesn't have).
inline bool vis_merge_end(MergeAxis m, float delta, thread float& ext, thread bool& up, thread bool& none) {
    none = m.allNone;
    up = !m.anyDown;                       // a falling / fresh source wins: most sensitive to the next rise
    ext = m.anyDown ? m.minDown : m.maxUp;
    return m.anyPend && vis_pending1(up, none, ext, delta) == 0;
}

/// Previous state of pixel g. After a render-rect change: merged conservatively over the pixel's source
/// footprint in the old rect — per age slot the most recent, per bucket the largest count, OR of the
/// saturated flag; per channel a falling (or fresh) source wins with the min of those extremes (most sensitive
/// to the next rise), else the max of the maxima; if that drops a source's pending fall, one transition is
/// added at age 0 for the channel. K of the merged pixel ≥ K of every source pixel, so V can only grow (the
/// recovery mode then brings it back under the limit).
/// Source footprint (same output size): the old texels the OUTPUT pixels now showing g showed last frame —
/// exactly the histories those output pixels carry (a contiguous range: the mapping is monotone). Output size
/// changed too (or g isn't displayed): the geometric overlap of g's span with the old texels (a superset).
/// ≤ ⌈old / new⌉² + 1 pixels per axis, only on the change frame.
inline uint4 vis_prev_state(texture2d<uint, access::read> prev, uint2 g, constant MeasureParams& p) {
    if (all(p.prevGrid == p.grid)) return prev.read(g);
    uint2 pg = max(p.prevGrid, uint2(1)), gr = max(p.grid, uint2(1)), n = max(p.outSize, uint2(1));
    uint2 lo = min((g * pg) / gr, pg - 1u);
    uint2 hi = clamp(((g + 1u) * pg + gr - 1u) / gr, lo + 1u, pg);
    uint2 o0 = uint2(vis_first_out(g.x, gr.x, n.x), vis_first_out(g.y, gr.y, n.y));
    uint2 o1 = uint2(vis_first_out(g.x + 1u, gr.x, n.x), vis_first_out(g.y + 1u, gr.y, n.y));
    if (p.outChanged == 0 && all(o1 > o0)) {
        lo = vis_nearest_texel(o0, pg, n);
        hi = vis_nearest_texel(o1 - 1u, pg, n) + 1u;
    }
    FlashState m;
    for (uint i = 0; i < 7; i++) m.age[i] = 255u;
    for (uint i = 0; i < 6; i++) m.bucket[i] = 0u;
    MergeAxis my = { true, false, false, 1.0, 0.0 }, mq = { true, false, false, 1.0, 0.0 };
    bool sat = false;
    for (uint y = lo.y; y < hi.y; y++) {
        for (uint x = lo.x; x < hi.x; x++) {
            FlashState f = vis_unpack(prev.read(uint2(x, y)));
            for (uint i = 0; i < 7; i++) m.age[i] = min(m.age[i], f.age[i]);
            for (uint i = 0; i < 6; i++) m.bucket[i] = max(m.bucket[i], f.bucket[i]);
            vis_merge_add(my, (f.flags & 1u) != 0, (f.flags & 8u) != 0, f.extY, p.deltaY);
            vis_merge_add(mq, (f.flags & 2u) != 0, (f.flags & 16u) != 0, f.extQ, p.deltaRed);
            sat = sat || (f.flags & 4u) != 0;
        }
    }
    bool upY, noneY, upQ, noneQ;
    bool addY = vis_merge_end(my, p.deltaY, m.extY, upY, noneY);
    bool addQ = vis_merge_end(mq, p.deltaRed, m.extQ, upQ, noneQ);
    m.flags = (upY ? 1u : 0u) | (upQ ? 2u : 0u) | (sat ? 4u : 0u) | (noneY ? 8u : 0u) | (noneQ ? 16u : 0u);
    if (addY) vis_record_transition(m);
    if (addQ) vis_record_transition(m);
    return vis_pack(m);
}

struct FlashStep {
    uint4 next;      // state after this frame
    bool rise;       // a (preventable) rise happened
    uint kNow;       // K before this frame's transitions
    uint kNext;      // K after
    float gs;        // largest gain at which none of this frame's rises happens (1 if none)
};

/// One pixel's frame: aging, the black frame first if the limiter couldn't run last frame, then the
/// displayed values `v` (= measured × gain). `gs` is computed against these values (pass 1: gain 1).
inline FlashStep vis_flash_step(float3 lin, float gain, uint4 t, constant MeasureParams& p) {
    FlashStep o;
    FlashPx v = vis_flash_px(lin * gain, p.redRatio);
    if (p.reset != 0) {   // first frame: fresh state at the current values, no history, no transitions
        FlashState f;
        f.extY = v.Y; f.extQ = v.Q; f.flags = (v.sat ? 4u : 0u) | 8u | 16u;
        for (uint i = 0; i < 7; i++) f.age[i] = 255u;
        for (uint i = 0; i < 6; i++) f.bucket[i] = 0u;
        o.next = vis_pack(f); o.rise = false; o.kNow = 0; o.kNext = 0; o.gs = 1.0;
        return o;
    }
    FlashState f = vis_unpack(t);
    for (uint i = 0; i < 7; i++) f.age[i] = min(f.age[i] + p.ageStep, 255u);
    uint sh = min(p.bucketShift, 6u);
    for (int i = 5; i >= 0; i--) f.bucket[i] = uint(i) >= sh ? f.bucket[uint(i) - sh] : 0u;
    if (p.prevBlack != 0) { FlashPx b; b.Y = 0.0; b.Q = 0.0; b.sat = false; (void)vis_transitions(f, b, p); }
    o.kNow = vis_budget_k(f, p);
    float extY = f.extY, extQ = f.extQ;
    FlashTr tr = vis_transitions(f, v, p);
    o.rise = tr.riseY || tr.riseQ;
    o.kNext = vis_budget_k(f, p);
    float gy = tr.riseY ? (extY + kPreventMargin * p.deltaY) / max(v.Y, 1e-6) : 1.0;
    float gq = tr.riseQ ? (extQ + kPreventMargin * p.deltaRed) / max(v.Q, 1e-6) : 1.0;
    o.gs = saturate(vis_finite_or(min(gy, gq), 0.0));
    o.next = vis_pack(f);
    return o;
}

/// Histogram slot of a rise at gain 1: 0..63 = join (bin of gs), 64..127 = refresh of a pixel in V, -1 = free.
inline int vis_flash_slot(FlashStep o, constant MeasureParams& p) {
    if (!o.rise) return -1;
    int bin = int(min(uint(o.gs * float(kHistBins)), kHistBins - 1));
    if (o.kNow >= p.vLimit) return int(kHistBins) + bin;
    if (o.kNext >= p.vLimit) return bin;
    return -1;
}

kernel void vis_flash_measure(texture2d<float> src [[texture(0)]],
                              texture2d<uint, access::read> prevState [[texture(1)]],
                              texture2d<uint, access::write> nextState [[texture(2)]],
                              constant MeasureParams& p [[buffer(0)]],
                              device float* partials [[buffer(1)]],
                              uint2 tg [[threadgroup_position_in_grid]],
                              uint2 t2 [[thread_position_in_threadgroup]],
                              uint tidx [[thread_index_in_threadgroup]],
                              uint simdLane [[thread_index_in_simdgroup]],
                              uint simdIndex [[simdgroup_index_in_threadgroup]]) {
    threadgroup atomic_uint hist[2 * kHistBins];
    if (tidx < 2 * kHistBins) atomic_store_explicit(&hist[tidx], 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint2 tile = tg / kChunkAxis, chunk = tg % kChunkAxis;
    uint x0 = tile.x * p.grid.x / 8, x1 = (tile.x + 1) * p.grid.x / 8;
    uint y0 = tile.y * p.grid.y / 8, y1 = (tile.y + 1) * p.grid.y / 8;
    uint cx0 = x0 + (x1 - x0) * chunk.x / kChunkAxis, cx1 = x0 + (x1 - x0) * (chunk.x + 1) / kChunkAxis;
    uint cy0 = y0 + (y1 - y0) * chunk.y / kChunkAxis, cy1 = y0 + (y1 - y0) * (chunk.y + 1) / kChunkAxis;
    float4 acc = float4(0.0);
    uint inV = 0;
    int runSlot = -1;
    uint runCount = 0;   // histogram run-length cache: one atomic per run of equal slots (footprint-weighted)
    for (uint y = cy0 + t2.y; y < cy1; y += 16) {
        for (uint x = cx0 + t2.x; x < cx1; x += 16) {
            uint2 g = uint2(x, y);
            uint w = vis_footprint(g, p.grid, p.outSize);   // output pixels showing this texel
            float3 lin = vis_flash_sample(src, g, p);
            acc += float4(lin, 1.0) * float(w);
            uint4 t = p.reset == 0 ? vis_prev_state(prevState, g, p) : uint4(0u);
            FlashStep o = vis_flash_step(lin, 1.0, t, p);   // gain 1 (pass 3 redoes it if dimmed)
            nextState.write(o.next, g);
            if (p.reset != 0 || w == 0) continue;
            if (o.kNow >= p.vLimit) inV += w;
            int slot = vis_flash_slot(o, p);
            if (slot < 0) continue;
            if (runCount > 0 && slot != runSlot) {
                atomic_fetch_add_explicit(&hist[runSlot], runCount, memory_order_relaxed);
                runCount = 0;
            }
            runSlot = slot;
            runCount += w;
        }
    }
    if (runCount > 0) atomic_fetch_add_explicit(&hist[runSlot], runCount, memory_order_relaxed);
    threadgroup float4 sums[8];
    threadgroup uint vsums[8];
    float4 sg = float4(simd_sum(acc.x), simd_sum(acc.y), simd_sum(acc.z), simd_sum(acc.w));
    uint vs = simd_sum(inV);
    if (simdLane == 0) { sums[simdIndex] = sg; vsums[simdIndex] = vs; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint base = ((tile.y * 8 + tile.x) * kChunkAxis * kChunkAxis + chunk.y * kChunkAxis + chunk.x) * kChunkStride;
    if (tidx == 0) {
        float4 total = float4(0.0);
        uint vt = 0;
        for (uint i = 0; i < 8; i++) { total += sums[i]; vt += vsums[i]; }
        partials[base + 0] = total.x;
        partials[base + 1] = total.y;
        partials[base + 2] = total.z;
        partials[base + 3] = total.w;
        partials[base + 4] = float(vt);
        partials[base + 5] = 0.0; partials[base + 6] = 0.0; partials[base + 7] = 0.0;
    }
    if (tidx < 2 * kHistBins) partials[base + 8 + tidx] = float(atomic_load_explicit(&hist[tidx], memory_order_relaxed));
}

struct LimiterParams {
    float time; float dt; float deltaY; float darkMax;
    float deltaRed; float redRatio; uint partialCount; uint sampleCount;
    uint enabled; uint vLimit; float timeShift; float areaFraction;
    uint updateGroupsX; uint updateGroupsY; uint prevBlack; uint pad0;   // pass-3 grid when dimmed
};

struct LimiterState {
    float displayedLuma; float gain; float measuredLuma; uint head;
    uint flashCount; uint clampedFrames; uint fullFlags; uint recover;
    float displayedRed; float measuredRed; float fullExtY; float fullExtQ;
    float flashTimes[32];
    uint flashedThisFrame; float flaggedArea; uint areaFlashes; uint gainBin;
    uint unapproved; uint recoverFrames; uint fullInit; float pad0;
};

/// Full-field mean through the same state machine (its transition times in flashTimes, a 32-entry ring).
struct FullStep { bool rise; uint kNext; float gs; float extY; float extQ; uint flags; bool any; };

inline FullStep vis_full_step(float Ym, float Qm, bool sat, float extY, float extQ, uint flags, uint count,
                              constant LimiterParams& p) {
    FullStep o;
    bool upY = (flags & 1u) != 0, upQ = (flags & 2u) != 0, satE = (flags & 4u) != 0;
    bool noneY = (flags & 8u) != 0, noneQ = (flags & 16u) != 0;
    float eY0 = extY, eQ0 = extQ;
    int ty = vis_axis(extY, upY, noneY, Ym, p.deltaY, p.darkMax, true);
    bool oldNoneQ = noneQ;
    int tq = vis_axis(extQ, upQ, noneQ, Qm, p.deltaRed, 2.0, satE || sat);
    if (tq != 0 || (!oldNoneQ && extQ != eQ0)) satE = sat;
    float gy = ty > 0 ? (eY0 + kPreventMargin * p.deltaY) / max(Ym, 1e-6) : 1.0;
    float gq = tq > 0 ? (eQ0 + kPreventMargin * p.deltaRed) / max(Qm, 1e-6) : 1.0;
    o.gs = saturate(vis_finite_or(min(gy, gq), 0.0));
    o.flags = (upY ? 1u : 0u) | (upQ ? 2u : 0u) | (satE ? 4u : 0u) | (noneY ? 8u : 0u) | (noneQ ? 16u : 0u);
    o.any = ty != 0 || tq != 0;
    o.rise = ty > 0 || tq > 0;
    o.kNext = count + (o.any ? 1u : 0u) + vis_pending(o.flags, extY, extQ, p.deltaY, p.deltaRed);
    o.extY = extY; o.extQ = extQ;
    return o;
}

inline void vis_full_record(device LimiterState& s, float time) {
    s.flashTimes[s.head % 32] = time;
    s.head = (s.head + 1) % 32;
}

// Single threadgroup of 256 threads. flaggedArea = pixels in V / pixels (kept < areaFraction);
// areaFlashes = frames the area rule dimmed; flashCount = allowed full-field rises.
kernel void vis_limiter(constant LimiterParams& p [[buffer(0)]],
                        device const float* partials [[buffer(1)]],
                        device LimiterState& s [[buffer(2)]],
                        device uint* indirect [[buffer(3)]],
                        uint tidx [[thread_index_in_threadgroup]]) {
    threadgroup float histT[2 * kHistBins];
    threadgroup float totals[5];
    if (tidx < 2 * kHistBins) {                     // one thread per bin, one per total: fixed order
        float h = 0.0;
        for (uint c = 0; c < p.partialCount; c++) h += partials[c * kChunkStride + 8 + tidx];
        histT[tidx] = h;
    } else if (tidx < 2 * kHistBins + 5) {
        uint k = tidx - 2 * kHistBins;
        float t = 0.0;
        for (uint c = 0; c < p.partialCount; c++) t += partials[c * kChunkStride + k];
        totals[k] = t;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tidx != 0) return;

    if (p.timeShift != 0.0) {
        for (uint i = 0; i < 32; i++) s.flashTimes[i] -= p.timeShift;
    }
    float totN = totals[3], totV = totals[4];
    float n = max(totN, 1.0);
    float3 mean = saturate(float3(vis_finite_or(totals[0] / n, 0.0), vis_finite_or(totals[1] / n, 0.0),
                                  vis_finite_or(totals[2] / n, 0.0)));
    float Ym = dot(mean, float3(0.2126, 0.7152, 0.0722));
    float Qm = max(0.0, mean.r - mean.g - mean.b);
    float ssum = mean.r + mean.g + mean.b;
    bool satm = ssum > 1e-6 && mean.r >= p.redRatio * ssum;
    s.measuredLuma = Ym;
    s.measuredRed = Qm;

    // Full-field state (fresh on the first frame), then the black frame if the limiter couldn't run last frame.
    float extY = vis_finite_or(s.fullExtY, 0.0), extQ = vis_finite_or(s.fullExtQ, 0.0);
    uint flags = s.fullFlags;
    if (s.fullInit == 0) { extY = Ym; extQ = Qm; flags = (satm ? 4u : 0u) | 8u | 16u; s.fullInit = 1; }
    uint count = 0;
    for (uint i = 0; i < 32; i++) {
        // A negative age (time went backwards: never expected, the engine keeps the limiter clock monotonic)
        // counts as recent — conservative.
        float age = p.time - vis_finite_or(s.flashTimes[i], -1000.0);
        if (age < kBudgetWindow) count++;
    }
    if (p.prevBlack != 0) {
        FullStep b = vis_full_step(0.0, 0.0, false, extY, extQ, flags, count, p);
        extY = b.extY; extQ = b.extQ; flags = b.flags;
        if (b.any) { vis_full_record(s, p.time); count++; }
    }

    float area = totN > 0.0 ? vis_finite_or(totV / totN, 1.0) : 0.0;
    s.flaggedArea = area;
    float limit = p.areaFraction * totN;
    // Recovery: V re-based to ≥ the limit (rect / output-size change, strobe switched off): prevent every J and R
    // rise until V < the limit. Normal operation can't get here (joins keep V ≤ limit − 1).
    bool recover = totN > 0.0 && totV >= limit;
    s.recover = recover ? 1u : 0u;
    if (recover) s.recoverFrames += 1;

    float g = 1.0;
    uint cut = kHistBins;
    bool flash = false;
    if (p.enabled != 0) {
        if (recover) {
            for (uint k = 0; k < kHistBins; k++) {
                if (histT[k] + histT[kHistBins + k] > 0.0) { cut = k; break; }
            }
        } else {
            // Joins allowed: V must stay strictly below the limit (V + joins ≤ limit − 1, in output pixels). Rises
            // with gs < g still happen: the largest g (bin lower edge) whose cumulative join footprint stays
            // within the allowance.
            float allowance = max(limit - totV - 1.0, 0.0);
            float cum = 0.0;
            for (uint k = 0; k < kHistBins; k++) {
                cum += histT[k];
                if (cum > allowance) { cut = k; break; }
            }
        }
        if (cut < kHistBins) { g = float(cut) / float(kHistBins); s.areaFlashes += 1; }
        // Full field: a rise that still happens at g and would reach vLimit is prevented.
        FullStep f = vis_full_step(Ym * g, Qm * g, satm, extY, extQ, flags, count, p);
        if (f.rise) {
            if (f.kNext >= p.vLimit) g = min(g, g * f.gs);
            else flash = true;
        }
    }
    g = saturate(vis_finite_or(g, 0.0));
    if (g < 1.0) g = min(g, kGainDimmedMax);   // dimmed ⇔ g < 1 in every pass (a lower gain prevents more)
    s.gainBin = cut;
    if (g < 1.0) s.clampedFrames += 1;
    if (flash) s.flashCount += 1;
    s.gain = g;
    s.flashedThisFrame = flash ? 1 : 0;
    float shownY = Ym * g, shownQ = Qm * g;
    FullStep f = vis_full_step(shownY, shownQ, satm, extY, extQ, flags, count, p);
    if (f.any) vis_full_record(s, p.time);
    s.fullExtY = f.extY;
    s.fullExtQ = f.extQ;
    s.fullFlags = f.flags;
    s.displayedLuma = shownY;
    s.displayedRed = shownQ;
    // Pass 3 only when dimmed (pass 1 already wrote the gain-1 state).
    bool dimmed = g < 1.0;
    indirect[0] = dimmed ? p.updateGroupsX : 0u;
    indirect[1] = dimmed ? p.updateGroupsY : 0u;
    indirect[2] = 1u;
}

kernel void vis_flash_update(texture2d<float> src [[texture(0)]],
                             texture2d<uint, access::read> prevState [[texture(1)]],
                             texture2d<uint, access::write> nextState [[texture(2)]],
                             constant MeasureParams& p [[buffer(0)]],
                             device LimiterState& s [[buffer(1)]],
                             uint2 g [[thread_position_in_grid]]) {
    if (g.x >= p.grid.x || g.y >= p.grid.y) return;
    float gain = saturate(vis_finite_or(s.gain, 0.0));
    float3 lin = vis_flash_sample(src, g, p);
    uint4 t = p.reset == 0 ? vis_prev_state(prevState, g, p) : uint4(0u);
    FlashStep shown = vis_flash_step(lin, gain, t, p);      // displayed values: recorded as they are
    nextState.write(shown.next, g);
    if (p.reset != 0 || !shown.rise) return;
    // Approval check (diagnostic invariant): a displayed rise of a joining pixel (or, in recovery, of a pixel
    // in V) must be in a bin below the cut. Never expected; counted for tests.
    int slot = vis_flash_slot(vis_flash_step(lin, 1.0, t, p), p);
    if (slot < 0) return;
    bool refresh = slot >= int(kHistBins);
    uint bin = uint(slot) % kHistBins;
    if ((!refresh || s.recover != 0) && bin >= s.gainBin) {
        atomic_fetch_add_explicit(reinterpret_cast<device atomic_uint*>(&s.unapproved), 1u, memory_order_relaxed);
    }
}

// ---- Final output: internal rect -> output (nearest texel), master brightness, blackout, limiter gain ----
// Every output pixel shows exactly ONE texel through the measurement's own transform (vis_display_clamp), so the
// displayed values are the measured ones × gain (see "Displayed = measured" above). Used for the projector output
// AND the operator preview (any other consumer of the internal image must use this pass too).
// linearContent: the internal values are linear light (main output is an _srgb format); encoded: THIS target stores
// sRGB-encoded values. The gain is applied in linear light.
struct FinalParams { uint2 rect; uint2 outSize; float brightness; float blackout; uint encoded; uint linearContent; };

fragment float4 vis_final_fragment(VisVertexOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   constant FinalParams& p [[buffer(2)]],
                                   device const LimiterState& s [[buffer(3)]]) {
    uint2 t = vis_nearest_texel(uint2(in.position.xy), p.rect, p.outSize);
    float3 c = vis_display_clamp(src.read(t).rgb, p.brightness, p.blackout);
    float g = saturate(vis_finite_or(s.gain, 0.0));
    bool sameSpace = (p.linearContent != 0) == (p.encoded == 0);   // the target stores the content's own space
    if (sameSpace && g >= 1.0) return float4(c, 1.0);
    float3 lin = (p.linearContent != 0 ? c : vis_srgb_eotf(c)) * g;
    return float4(p.encoded != 0 ? vis_srgb_oetf(lin) : lin, 1.0);
}

// ---- Built-in post effect (exercises the post chain; real glitch pack comes from visual-fx) ----
fragment float4 vis_post_rgbsplit_fragment(VisVertexOut in [[stage_in]],
                                           texture2d<float> src [[texture(0)]],
                                           constant FrameUniforms& f [[buffer(0)]],
                                           constant SceneParams& prm [[buffer(1)]]) {
    float amount = vis_param(prm, 0);           // max split in rect UV
    float scan = vis_param(prm, 1);             // scanline depth 0..1
    float k = f.perc.x;                         // kick envelope drives the split
    float2 off = float2(amount * (0.25 + k), 0.0);
    float r = vis_sample_rect(src, in.uv + off, f.uvScale).r;
    float4 g = vis_sample_rect(src, in.uv, f.uvScale);
    float b = vis_sample_rect(src, in.uv - off, f.uvScale).b;
    float line = 1.0 - scan * (0.5 + 0.5 * sin(in.uv.y * f.viewport.y * 3.14159));
    return float4(float3(r, g.g, b) * line, g.a);
}
