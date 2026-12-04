// S3 — Render loop spike.
// Borderless fullscreen window on the external display (projector/TV), CAMetalDisplayLink pacing
// on a dedicated render thread, a psychedelic-geometric test shader, and real presentation timing.
//
//   spike-render [--seconds 20] [--screen external|main] [--load 1..8] [--windowed]
//   Press Esc to stop early.
import AppKit
import Metal
import SpikeKit

let seconds = Args.double("--seconds", 20)
let load = Float(Args.int("--load", 3))
let windowed = Args.flag("--windowed")

let shaderSource = """
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
vertex VOut vmain(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o; o.pos = float4(p * 2.0 - 1.0, 0, 1); o.uv = p; return o;
}
struct U { float time; float beat; float load; float aspect; };
float3 palette(float t) { return 0.5 + 0.5 * cos(6.28318 * (t + float3(0.0, 0.33, 0.67))); }
fragment float4 fmain(VOut in [[stage_in]], constant U& u [[buffer(0)]]) {
    float2 p = (in.uv - 0.5) * float2(u.aspect, 1.0) * 2.0;
    // kaleidoscope fold
    float a = atan2(p.y, p.x), r = length(p);
    float seg = 6.28318 / 8.0;
    a = abs(fmod(a + 100.0 * seg, seg) - seg * 0.5);
    p = float2(cos(a), sin(a)) * r;
    float pulse = exp(-4.0 * fract(u.beat));           // kick-like envelope
    float3 col = 0.0;
    int iters = int(8.0 * u.load);
    for (int i = 0; i < iters; i++) {                   // iterated fold = adjustable GPU load
        p = abs(p) / dot(p, p) - (0.85 + 0.1 * sin(u.time * 0.3));
        col += palette(length(p) * 0.2 + u.time * 0.05 + float(i) * 0.03) * 0.04;
    }
    col *= 0.6 + 0.8 * pulse;
    // glitch slice on every 4th beat
    if (fract(u.beat / 4.0) < 0.06 && fract(in.uv.y * 12.0 + u.time) < 0.3) col = col.bgr;
    return float4(col, 1.0);
}
"""

struct Uniforms { var time: Float; var beat: Float; var load: Float; var aspect: Float }

let h = DisplayHarness(windowed: windowed, preferExternal: Args.value("--screen") != "main")
// Spike only: runtime compile at load time (no `metal` compiler without full Xcode).
let lib = try! h.device.makeLibrary(source: shaderSource, options: nil)
let pd = MTLRenderPipelineDescriptor()
pd.vertexFunction = lib.makeFunction(name: "vmain")
pd.fragmentFunction = lib.makeFunction(name: "fmain")
pd.colorAttachments[0].pixelFormat = h.layer.pixelFormat
let pso = try! h.device.makeRenderPipelineState(descriptor: pd)

h.encode = { cb, drawable, presentTime in
    // visual time = *presentation* time, not "now"
    let t = presentTime - h.start
    let size = h.layer.drawableSize
    var u = Uniforms(time: Float(t), beat: Float(t * 174.0 / 60.0), load: load / 3.0,
                     aspect: Float(size.width / max(size.height, 1)))
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = drawable.texture
    rp.colorAttachments[0].loadAction = .dontCare
    rp.colorAttachments[0].storeAction = .store
    guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
    enc.setRenderPipelineState(pso)
    enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
}
h.run(seconds: seconds) { h.report(title: "S3 results, load \(Int(load))") }
