// S5 — Beat-cut video spike.
// Cuts between short clips (1–5 s loops) on EVERY beat at up to 250 BPM, decoding with the hardware
// video engine into Metal textures, with a preload ring so a cut never waits on the disk or decoder.
//
//   spike-video --make-clips 24 [--dir Spikes/output/clips]     generate 1080p test clips (H.264)
//   spike-video [--dir DIR] [--bpm 250] [--every 1] [--seconds 30] [--slots 4] [--windowed]
import AVFoundation
import AppKit
import CoreVideo
import Metal
import SpikeKit

let dir = URL(fileURLWithPath: Args.value("--dir") ?? "Spikes/output/clips")

// MARK: - Test clip generator
if let nStr = Args.value("--make-clips"), let n = Int(nStr) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let w = 1920, h = 1080, fps: Int32 = 30
    for i in 0..<n {
        let secs = 1 + (i % 5)  // 1–5 s
        let url = dir.appendingPathComponent(String(format: "clip%02d.mp4", i))
        try? FileManager.default.removeItem(at: url)
        let writer = try! AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 15, AVVideoAverageBitRateKey: 12_000_000],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let hue = CGFloat(i) / CGFloat(n)
        for f in 0..<(secs * Int(fps)) {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.setFillColor(NSColor(hue: hue, saturation: 0.9, brightness: 0.35, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            // moving geometric shape so frame drops are visible
            let t = CGFloat(f) / CGFloat(fps)
            ctx.setStrokeColor(NSColor(hue: (hue + 0.5).truncatingRemainder(dividingBy: 1), saturation: 1, brightness: 1, alpha: 1).cgColor)
            ctx.setLineWidth(18)
            let cx = CGFloat(w) / 2 + 600 * sin(t * 2), cy = CGFloat(h) / 2
            ctx.strokeEllipse(in: CGRect(x: cx - 220, y: cy - 220, width: 440, height: 440))
            let label = NSAttributedString(string: "CLIP \(i)  ·  \(f)", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 110, weight: .black), .foregroundColor: NSColor.white])
            let line = CTLineCreateWithAttributedString(label)
            ctx.textPosition = CGPoint(x: 80, y: 80)
            CTLineDraw(line, ctx)
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        say("wrote \(url.lastPathComponent)  (\(secs) s)")
    }
    exit(0)
}

// MARK: - Clip list
let exts = ["mp4", "mov", "m4v"]
let clips = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
    .filter { exts.contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path }
guard clips.count >= 2 else {
    say("Need at least 2 clips in \(dir.path). Run: spike-video --make-clips 24"); exit(1)
}
let bpm = Args.double("--bpm", 250)
let every = Args.double("--every", 1)  // beats per cut
let seconds = Args.double("--seconds", 30)
let slotCount = Args.int("--slots", 4)
say("\(clips.count) clips · \(bpm) BPM · cut every \(every) beat(s) = every \(Int(60_000 / bpm * every)) ms · preload slots \(slotCount)")

// MARK: - Decoding (one decode thread feeding a ring of slots)
let h = DisplayHarness(windowed: Args.flag("--windowed"))
var texCache: CVMetalTextureCache?
CVMetalTextureCacheCreate(nil, nil, h.device, nil, &texCache)

struct Frame { let pts: Double; let tex: CVMetalTexture }

final class Slot {
    let lock = NSLock()
    var clip = 0
    var generation = 0          // bumped when reassigned; decoder restarts the reader
    var readerGen = -1
    var reader: AVAssetReader?
    var output: AVAssetReaderTrackOutput?
    var frames: [Frame] = []    // decoded, not yet shown
    var duration = 1.0
    var loopOffset = 0.0        // pts offset for looping
    var lastPts = 0.0
}
let slots = (0..<slotCount).map { i -> Slot in let s = Slot(); s.clip = i % clips.count; s.generation = 1; return s }
let maxQueued = 6
var decodeTimes = Stats()
var slowDecodes: [(Double, Double)] = []
let decodeLock = NSLock()

func openReader(_ s: Slot) {
    let asset = AVURLAsset(url: clips[s.clip])
    let sem = DispatchSemaphore(value: 0)
    var track: AVAssetTrack?
    asset.loadTracks(withMediaType: .video) { t, _ in track = t?.first; sem.signal() }
    sem.wait()
    guard let track, let r = try? AVAssetReader(asset: asset) else { s.reader = nil; return }
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ])
    out.alwaysCopiesSampleData = false
    r.add(out)
    r.startReading()
    s.reader = r
    s.output = out
    s.duration = max(CMTimeGetSeconds(asset.duration), 0.1)
}

let decoder = Thread {
    while true {
        var didWork = false
        for s in slots {
            s.lock.lock()
            let gen = s.generation, queued = s.frames.count
            s.lock.unlock()
            if gen != s.readerGen {
                s.lock.lock(); s.frames.removeAll(); s.loopOffset = 0; s.lock.unlock()
                openReader(s); s.readerGen = gen; didWork = true
            }
            guard queued < maxQueued, let out = s.output else { continue }
            let t0 = now()
            if let sb = out.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sb) {
                var cvTex: CVMetalTexture?
                CVMetalTextureCacheCreateTextureFromImage(nil, texCache!, pb, nil, .bgra8Unorm,
                                                          CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &cvTex)
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                let dt = (now() - t0) * 1000
                decodeLock.lock(); decodeTimes.add(dt); if dt > 20, slowDecodes.count < 10 { slowDecodes.append((now() - h.start, dt)) }; decodeLock.unlock()
                if let cvTex {
                    s.lock.lock()
                    if s.generation == gen { s.frames.append(Frame(pts: pts + s.loopOffset, tex: cvTex)) }
                    s.lock.unlock()
                }
                didWork = true
            } else if s.reader?.status == .completed {  // loop the clip
                let offset = s.loopOffset + s.duration
                openReader(s)
                s.lock.lock(); s.loopOffset = offset; s.lock.unlock()
                didWork = true
            }
        }
        if !didWork { CVMetalTextureCacheFlush(texCache!, 0); Thread.sleep(forTimeInterval: 0.001) }
    }
}
decoder.name = "decode"
decoder.qualityOfService = .userInitiated
decoder.start()

// MARK: - Rendering
let shader = """
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
vertex VOut vmain(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o; o.pos = float4(p * 2.0 - 1.0, 0, 1); o.uv = float2(p.x, 1.0 - p.y); return o;
}
fragment float4 fmain(VOut in [[stage_in]], texture2d<float> t [[texture(0)]], constant float& flash [[buffer(0)]]) {
    constexpr sampler s(filter::linear);
    return float4(t.sample(s, in.uv).rgb + flash * 0.15, 1.0);
}
"""
let lib = try! h.device.makeLibrary(source: shader, options: nil)
let pd = MTLRenderPipelineDescriptor()
pd.vertexFunction = lib.makeFunction(name: "vmain")
pd.fragmentFunction = lib.makeFunction(name: "fmain")
pd.colorAttachments[0].pixelFormat = h.layer.pixelFormat
let pso = try! h.device.makeRenderPipelineState(descriptor: pd)

var current = 0            // index into slots
var nextClip = slotCount % clips.count
var cutIndex = -1
var cutTime = 0.0
var lastTex: CVMetalTexture?
var cuts = 0, cutMisses = 0, starvedFrames = 0, shownFrames = 0
var lastShownPts = 0.0
var starveTimes: [Double] = []
// Clip starts at a varied point for variety: here we just start at 0 (preloaded frames).

h.encode = { cb, drawable, presentTime in
    let t = presentTime - h.start
    let beatLen = 60.0 / bpm * every
    let idx = Int(t / beatLen)
    if idx != cutIndex {
        if cutIndex >= 0 {
            // reassign the slot we're leaving to the clip after the preload window
            let leaving = slots[current]
            leaving.lock.lock(); leaving.clip = nextClip; leaving.generation += 1; leaving.lock.unlock()
            nextClip = (nextClip + 1) % clips.count
            current = (current + 1) % slotCount
            cuts += 1
            slots[current].lock.lock()
            if slots[current].frames.isEmpty { cutMisses += 1 }
            slots[current].lock.unlock()
        }
        cutIndex = idx
        cutTime = Double(idx) * beatLen
    }
    // pick the newest frame whose pts <= time since cut
    let local = t - cutTime
    let s = slots[current]
    s.lock.lock()
    var picked: CVMetalTexture?
    while let f = s.frames.first, f.pts <= local { picked = f.tex; s.lastPts = f.pts; s.frames.removeFirst() }
    if picked == nil, lastTex == nil || local < 0.001, let f = s.frames.first { picked = f.tex; s.lastPts = f.pts; s.frames.removeFirst() }
    s.lock.unlock()
    if let picked { lastTex = picked; shownFrames += 1 }
    if let p = picked.flatMap({ _ in s.lastPts }) { lastShownPts = p }
    if idx != cutIndex || local < 0.001 { lastShownPts = 0 }
    // starved = the frame that should be on screen now (30 fps clip) has not been decoded yet
    if picked == nil && local - lastShownPts > 1.5 / 30 && t > 1 {
        starvedFrames += 1
        if starveTimes.count < 10 { starveTimes.append(t) }
    }
    guard let cvTex = lastTex, let tex = CVMetalTextureGetTexture(cvTex) else { return }

    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = drawable.texture
    rp.colorAttachments[0].loadAction = .dontCare
    rp.colorAttachments[0].storeAction = .store
    guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
    var flash: Float = local < 0.03 ? 1 : 0   // tiny brightness accent on the cut (not a strobe)
    enc.setRenderPipelineState(pso)
    enc.setFragmentTexture(tex, index: 0)
    enc.setFragmentBytes(&flash, length: 4, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    let keep = cvTex
    cb.addCompletedHandler { _ in _ = keep }  // keep the CVMetalTexture alive until the GPU is done
}

h.run(seconds: seconds) {
    h.report(title: "S5 results, \(Int(bpm)) BPM, cut every \(every) beat(s)")
    decodeLock.lock()
    say("Decode time/frame: \(decodeTimes.summary())")
    decodeLock.unlock()
    say("Slow decodes (>20 ms): " + slowDecodes.map { String(format: "%.2fs→%.0fms", $0.0, $0.1) }.joined(separator: "  "))
    say("Cuts: \(cuts)   cut misses (next clip not ready): \(cutMisses)   starved frames (due frame not decoded): \(starvedFrames)")
    if !starveTimes.isEmpty { say("Starved at: " + starveTimes.map { String(format: "%.2fs", $0) }.joined(separator: " ")) }
    verdict(starvedFrames == 0, "decoder always kept up")
    verdict(cuts > 0 && cutMisses == 0, "every cut had its first frame ready")
}
