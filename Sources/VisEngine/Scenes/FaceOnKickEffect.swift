import Accelerate
import Foundation
import ImageIO
import Metal
import simd
import VisCore

/// Face on Kick (user request 2026-11-28) — the Invert on Kick variant that puts a photo where the inverted
/// region would be: on every `every`-th kick (default every kick; `EventGate` with a 0.2 s / ½-beat debounce) a face cut-out from the chosen folder
/// pops at a random position and random rotation (0–360°), stays fully visible for `hold` seconds (default 0.5 s), then fades out in 0.1 s
/// (a new face replaces the current one). The photo's box is ≤ 20 % of the frame by
/// construction (`size` ≤ 0.2), so it can never reach the 25 % flash area rule; the limiter still covers the output.
///
/// Photos: PNG (with alpha) / JPEG / HEIC from `folder`, loaded in `prepare` only (prepare queue, never the render
/// thread), aspect-fitted into a fixed-size square texture array (premultiplied BGRA, sRGB-encoded like slides),
/// at most `maxPhotos`. A missing / empty folder or unreadable files never fail `prepare`: the effect is then a
/// passthrough (bad files are skipped one by one). The folder is user content (real people's faces): it is read at
/// runtime from the operator's choice, never bundled or committed.
///
/// Ownership: `folder` is fixed at init (the app builds a new instance and re-prepares the post chain when the
/// operator picks another folder). `loadedCount` / `skipped` are written in `prepare` and read by the caller on the
/// same prepare queue afterwards; the render thread only reads the stored textures.
public final class FaceOnKickEffect: FXPostBase, @unchecked Sendable {
    public static let effectName = "Face on Kick"
    /// Photo slice side (px). 768 (2026-11-30, was 512): a face at maximum size is drawn ≈ 640–680 px wide at 1080p,
    /// so 512 was upscaled on screen. Mipmapped (built on the CPU at load), so small faces don't shimmer.
    public static let slicePixels = 768
    /// Mip levels of a slice (768 → … → 1).
    static var mipLevels: Int { Int(log2(Double(slicePixels)).rounded(.down)) + 1 }
    /// Photos loaded per folder (user request 2026-11-30: 200, was 64). ≈ 3.15 MB each at 768² + mips → ≈ 630 MB of
    /// unified memory for a full folder (a reload briefly holds the old set too).
    public static let maxPhotos = 200
    /// Shortest time between two faces (double-hit debounce).
    public static let debounceSeconds = 0.11
    /// Never skipped by the degradation ladder (~0.3 ms): a skipped frame would drop kicks and reset the gate.
    override public var skippableUnderLoad: Bool { false }
    /// Fade-out after the hold (s).
    public static let fadeSeconds: Float = 0.1
    /// Loading stops after this (remaining files are listed as skipped): a slow disk or many huge files can't hold
    /// up the prepare queue.
    /// Decode + upload budget per folder load (prepare queue; ≈ 21 ms per photo measured): 8 s fits 200 photos with
    /// margin. Photos past it are skipped and listed. (Was 3 s for 64.)
    public static let loadBudgetSeconds = 8.0
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "webp"]

    public let folder: URL?
    /// Photos in the texture array after `prepare` (0 = passthrough).
    public private(set) var loadedCount = 0
    /// File names that could not be loaded (unreadable / too many).
    public private(set) var skipped: [String] = []

    /// Tests: faces shown so far / kicks seen (render thread state; read after rendering).
    var facesShown: UInt32 { kick.accepted }
    var kicksSeen: UInt32 { tracker.kickHitSnaps }
    private(set) var lastEnvelope: Float = 0

    /// Read by Bouncing Face (shares these photos): written in prepare only, read-only afterwards.
    private(set) var photos: MTLTexture?
    private var kick = EventGate()
    private var lastSlice = -1
    /// A face comes back only after `noRepeatCount` others (user request 2026-11-30; all the others when the folder
    /// has ≤ 20 photos).
    public static let noRepeatCount = 20
    private let picker = NoRepeatPicker(window: noRepeatCount, capacity: maxPhotos)
    private var lastAccepted: UInt32 = 0
    private var cur = SIMD3<Float>(0, 0, 0)      // centre x, centre y, rotation (rad) of the face shown now
    private var hasPrev = false

    public init(folder: URL? = nil) {
        self.folder = folder
        super.init(name: Self.effectName, fragment: "fx_face_fragment", parameters: [
            // "opacity", not "amount": master Intensity scales every "amount" (reactive macro); the face's opacity
            // follows only its own slider (user request 2026-11-29).
            SceneParameter("opacity", default: 1),
            SceneParameter("size", default: 0.6, range: 0.04...0.2),        // photo box area (fraction of the frame)
            // Seconds a face stays fully visible (user request 2026-11-28: 0.5 s), then a 0.1 s fade. Default 0.5 s.
            SceneParameter("hold", default: (0.5 - 0.2) / 2.8, range: 0.2...3),
            // Random rotation (user request 2026-11-29: 0–360°): angle uniform in ±(rotation × 180°); 1 = any angle,
            // 0 = upright. Replaces "tilt" (±25° max); saved values migrate (on → 1).
            SceneParameter("rotation", default: 1),
            SceneParameter("invert", default: 0, range: 0...1, curve: .stepped(2)),  // show the photo inverted
            // One face every N kicks. Default 1: a face on every kick (user request 2026-11-28).
            SceneParameter("every", default: 0, range: 1...4, curve: .stepped(4)),
        ])
    }

    override func prepareExtra(_ context: ScenePrepareContext) throws {
        let (tex, n, skipped) = Self.loadPhotos(device: context.device, folder: folder)
        loadedCount = n
        self.skipped = skipped
        // Always a valid array (1 transparent slice when empty), so texture 1 is never unbound.
        if let tex { photos = tex } else { photos = Self.blankArray(context.device) }
    }

    override func bindExtra(_ enc: MTLRenderCommandEncoder) {
        if let photos { enc.setFragmentTexture(photos, index: 1) }
    }

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        // Every N kicks (default every kick), with only a 0.2 s / ½-beat debounce against double hits (Invert on Kick
        // keeps ≤ 1 per max(¾ beat, 0.45 s)). Flash safety is per pixel, not per frame: the limiter counts each pixel's
        // flashes over 1.1 s and dims when the pixels over budget reach 25 % of the output. What keeps that low here
        // is how often a pixel is covered: a box is ≤ 0.225 of the frame and each new face is placed away from the
        // previous one (farthest of 3 candidates), so a pixel is covered at most every other face. Measured worst
        // case (white faces, every kick, 0.2 s hold, max size, 260 BPM, 16:9 / 16:10 / 4:3): see FaceOnKickTests.
        // The limiter remains the guarantee.
        let every = UInt32(min(max(c.p(5).rounded(), 1), 4))
        kick.update(count: tracker.kickHitSnaps / every, now: c.clock.beat, bpm: c.clock.bpm, frame: c.frameIndex,
                    minBeats: 0.2, minSeconds: Self.debounceSeconds)
        guard kick.accepted > 0, loadedCount > 0 else { lastEnvelope = 0; return U() }
        // Age in seconds (beats → s at the current tempo): full for `hold`, then a 0.1 s linear fade.
        let bpm = c.clock.bpm.isFinite && c.clock.bpm > 1 ? c.clock.bpm : 120
        let age = Float(kick.age(c.clock.beat) * 60 / bpm)
        let hold = max(c.p(2), 0.05)
        let env = min(max(1 - (age - hold) / Self.fadeSeconds, 0), 1)
        let progress = min(age / (hold + Self.fadeSeconds), 1)   // drives the slow zoom-in
        lastEnvelope = env
        let k = kick.accepted
        func h(_ salt: UInt32) -> Float {
            var x = k &* 0x9E37_79B9 &+ salt &* 0x85EB_CA6B
            x ^= x >> 16; x &*= 0x7feb_352d; x ^= x >> 15; x &*= 0x846c_a68b; x ^= x >> 16
            return Float(x & 0xffffff) / 16_777_216
        }
        let aspect = Float(c.renderSize.x) / Float(max(c.renderSize.y, 1))
        let side = (min(max(c.p(1), 0), 0.2) * 4 * aspect).squareRoot()   // box side, area = size × frame
        // Photo and placement per accepted kick: deterministic from the event count; a photo only comes back after 20
        // others (NoRepeatPicker); the centre (whole box on screen) is the farthest of 3 candidates from the previous face.
        if k != lastAccepted {
            lastAccepted = k
            lastSlice = picker.pick(random: h(5), count: loadedCount)
            // Angle first, then a margin from it: the rotated box's half-extent is ½·side·(|cos θ| + |sin θ|) (1 upright,
            // 1.41 at 45°), so the whole photo stays on screen while small tilts can still sit close to the edges.
            let angle = (h(4) * 2 - 1) * min(max(c.p(3), 0), 1) * Float.pi
            let ext = 0.5 * side * (abs(cos(angle)) + abs(sin(angle))) * 1.02
            let rx = max(aspect - ext, 0), ry = max(1 - ext, 0)
            var best = SIMD2<Float>(0, 0), bestD: Float = -1
            for (sx, sy) in [(UInt32(2), UInt32(3)), (7, 8), (9, 10)] {
                let p = SIMD2((h(sx) * 2 - 1) * rx, (h(sy) * 2 - 1) * ry)
                let d = hasPrev ? simd_length_squared(p - SIMD2(cur.x, cur.y)) : 0
                if d > bestD { bestD = d; best = p }
            }
            cur = SIMD3(best.x, best.y, angle)
            hasPrev = true
        }
        let cx = cur.x, cy = cur.y, tilt = cur.z
        return U(a: SIMD4(env, Float(max(lastSlice, 0)), cx, cy), b: SIMD4(tilt, side, progress, 0))
    }

    // MARK: Loading (prepare queue only)

    static func blankArray(_ device: MTLDevice) -> MTLTexture? {
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .bgra8Unorm
        d.width = 1; d.height = 1; d.arrayLength = 1
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        var zero: UInt32 = 0
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: 0, withBytes: &zero, bytesPerRow: 4, bytesPerImage: 4)
        t.label = "face on kick (empty)"
        return t
    }

    /// Image files in `folder` (sorted, non-recursive, hidden files skipped).
    static func imageFiles(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])) ?? []
        return items.filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Decodes up to `maxPhotos` images into a `slicePixels`² premultiplied BGRA array (mipmapped), aspect-fitted and
    /// centred on transparent. Returns (nil, 0, skipped) when nothing loads.
    static func loadPhotos(device: MTLDevice, folder: URL?) -> (MTLTexture?, Int, [String]) {
        guard let folder else { return (nil, 0, []) }
        let files = imageFiles(in: folder)
        var skipped: [String] = files.dropFirst(maxPhotos).map(\.lastPathComponent)
        let S = slicePixels, bpr = S * 4
        // The texture is allocated up front for every candidate and each photo is uploaded (with its mips) as soon as
        // it is decoded — no CPU copy of the whole set (≈ 470 MB at 200 photos). Slices of photos that fail stay unused
        // (only the first `loaded` are ever sampled).
        let candidates = min(files.count, maxPhotos)
        guard candidates > 0 else { return (nil, 0, skipped) }
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .bgra8Unorm
        d.width = S; d.height = S; d.arrayLength = candidates
        d.mipmapLevelCount = mipLevels
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return (nil, 0, skipped + files.prefix(maxPhotos).map(\.lastPathComponent)) }
        t.label = "face on kick photos"
        var loaded = 0
        let start = ContinuousClock.now   // monotonic (a wall-clock change can't stretch the budget)
        for url in files.prefix(maxPhotos) {
            if ContinuousClock.now - start > .seconds(loadBudgetSeconds) { skipped.append("\(url.lastPathComponent) (time budget)"); continue }
            // iCloud "Optimise Mac Storage": an evicted file would block on a download here. Skip it (and ask for it).
            if let v = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
               v.isUbiquitousItem == true, let st = v.ubiquitousItemDownloadingStatus, st != .current {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                skipped.append("\(url.lastPathComponent) (in iCloud, not downloaded yet — press Reload)")
                continue
            }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: S,
                  ] as CFDictionary), img.width > 0, img.height > 0
            else { skipped.append(url.lastPathComponent); continue }
            var data = [UInt8](repeating: 0, count: bpr * S)
            let ok: Bool = data.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data: buf.baseAddress, width: S, height: S, bitsPerComponent: 8, bytesPerRow: bpr,
                                          space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                else { return false }
                ctx.interpolationQuality = .high
                let sc = min(Double(S) / Double(img.width), Double(S) / Double(img.height))
                let w = Double(img.width) * sc, hh = Double(img.height) * sc
                ctx.draw(img, in: CGRect(x: (Double(S) - w) / 2, y: (Double(S) - hh) / 2, width: w, height: hh))
                return true
            }
            guard ok else { skipped.append(url.lastPathComponent); continue }
            upload(data, to: t, slice: loaded)
            loaded += 1
        }
        guard loaded > 0 else { return (nil, 0, skipped) }
        return (t, loaded, skipped)
    }

    /// Uploads one decoded slice and its mip chain (prepare queue only).
    static func upload(_ s: [UInt8], to t: MTLTexture, slice i: Int) {
        var level = s, w = slicePixels
        for m in 0..<mipLevels {
            level.withUnsafeBytes { buf in
                if let base = buf.baseAddress {
                    t.replace(region: MTLRegionMake2D(0, 0, w, w), mipmapLevel: m, slice: i, withBytes: base,
                              bytesPerRow: w * 4, bytesPerImage: w * 4 * w)
                }
            }
            if m + 1 < mipLevels { (level, w) = Self.halve(level, side: w) }
        }
    }

    /// Next mip level of a square premultiplied BGRA8 image (half size, at least 1), resampled with vImage (fast in
    /// every build; filtering premultiplied texels keeps cut-out edges free of dark fringes).
    static func halve(_ src: [UInt8], side w: Int) -> ([UInt8], Int) {
        let n = max(1, w / 2)
        var out = [UInt8](repeating: 0, count: n * n * 4)
        var s = src
        let err: vImage_Error = s.withUnsafeMutableBytes { sb in
            out.withUnsafeMutableBytes { ob in
                var a = vImage_Buffer(data: sb.baseAddress, height: vImagePixelCount(w), width: vImagePixelCount(w), rowBytes: w * 4)
                var b = vImage_Buffer(data: ob.baseAddress, height: vImagePixelCount(n), width: vImagePixelCount(n), rowBytes: n * 4)
                return vImageScale_ARGB8888(&a, &b, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        if err != kvImageNoError { out = [UInt8](repeating: 0, count: n * n * 4) }   // transparent level rather than garbage
        // Lanczos rings at hard cut-out edges: keep the premultiplied invariant (colour ≤ alpha), else small faces get a
        // faint halo (and a dark fringe when inverted) — rt-review 2026-11-30 m1. BGRA: alpha is byte 3.
        out.withUnsafeMutableBufferPointer { o in
            var i = 0
            while i < o.count { let a = o[i + 3]; o[i] = min(o[i], a); o[i + 1] = min(o[i + 1], a); o[i + 2] = min(o[i + 2], a); i += 4 }
        }
        return (out, n)
    }
}

/// Picks photo indices so that a photo is shown again only after `window` others (or after all the others when there
/// are ≤ `window` photos). RT-SAFE: storage allocated at init, `pick` does not allocate (render thread).
final class NoRepeatPicker {
    private let window: Int
    private let capacity: Int
    private let recent: UnsafeMutablePointer<Int32>   // ring of the last shown indices
    private let blocked: UnsafeMutablePointer<Bool>   // index is in the ring
    private var fill = 0, pos = 0, lastCount = -1

    init(window: Int, capacity: Int) {
        self.window = max(1, window); self.capacity = max(1, capacity)
        recent = .allocate(capacity: self.window); recent.initialize(repeating: 0, count: self.window)
        blocked = .allocate(capacity: self.capacity); blocked.initialize(repeating: false, count: self.capacity)
    }
    deinit { recent.deallocate(); blocked.deallocate() }

    /// Next index in 0..<count from `r` (0…1): the random choice, or the first following index that isn't blocked.
    func pick(random r: Float, count n: Int) -> Int {
        let count = min(max(n, 0), capacity)
        guard count > 0 else { return 0 }
        if count != lastCount { reset(); lastCount = count }        // folder changed size: start fresh
        let w = min(window, count - 1)                              // ≤ 20 photos: every other photo first
        let r = r.isFinite ? min(max(r, 0), 1) : 0                   // NaN / ∞ must never trap on the render thread
        var s = min(Int(r * Float(count)), count - 1)
        var tries = 0
        while w > 0 && blocked[s] && tries < count { s = (s + 1) % count; tries += 1 }
        if w > 0 {
            if fill >= w {                                          // window full: the oldest becomes free again
                let old = Int(recent[pos]); if old < capacity { blocked[old] = false }
            } else { fill += 1 }
            recent[pos] = Int32(s); blocked[s] = true
            pos = (pos + 1) % w
        }
        return s
    }

    func reset() {
        blocked.update(repeating: false, count: capacity)
        fill = 0; pos = 0
    }
}
