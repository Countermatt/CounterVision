import AVFoundation
import Foundation
import Metal
import Synchronization

/// GPU bytes actually held by media (deck caches + stream rings). Added when memory is attached, subtracted
/// in `deinit` of the owner, i.e. when the textures are really freed — never before.
final class MediaMemory: Sendable {
    private let bytes = Atomic<Int>(0)
    var resident: Int { bytes.load(ordering: .relaxed) }
    func add(_ n: Int) { bytes.add(n, ordering: .relaxed) }
    func free(_ n: Int) { bytes.subtract(n, ordering: .relaxed) }
}

/// Public description of one loaded slide.
public struct MediaItemInfo: Sendable, Equatable {
    public let name: String
    public let isVideo: Bool
    /// Seconds (0 for images).
    public let duration: Double
    public let fps: Double
    /// Decoded size in pixels (≤ the engine's render size; even for video).
    public let decodedSize: SIMD2<Int>
    /// Frames held in the GPU cut-head cache.
    public let headFrames: Int
    /// Clip time covered by the cut-head cache (s).
    public let headSeconds: Double
    /// The whole clip is in the cache (never needs a decoder at show time).
    public let fullyCached: Bool
}

/// A file that was not loaded, and why. Loading never fails because of one bad file.
public struct SkippedMedia: Sendable, Equatable {
    public let file: String
    public let reason: String
}

/// Immutable after loading: GPU textures for every slide's cut head (+ metadata). Safe to share between
/// scenes and threads. Load with `MediaEngine.loadDeck(at:)`; `MediaEngine.unload(_:)` drops the engine's
/// registration — the GPU memory is freed (and leaves `MediaEngine.residentBytes`) when the last holder
/// (app, SlideScene showing it, decoder) lets go. The id is never reused while the deck is alive.
public final class MediaDeck: @unchecked Sendable {
    /// 1…4095, used by stream requests (packed into one atomic word).
    public let id: UInt32
    public let name: String
    public let folder: URL
    public let items: [MediaItemInfo]
    public let skipped: [SkippedMedia]
    /// Bytes of GPU memory held by this deck.
    public let residentBytes: Int
    public let loadSeconds: Double
    let slides: [Slide]

    init(id: UInt32, name: String, folder: URL, slides: [Slide], skipped: [SkippedMedia], loadSeconds: Double) {
        self.id = id
        self.name = name
        self.folder = folder
        self.slides = slides
        self.skipped = skipped
        self.loadSeconds = loadSeconds
        residentBytes = slides.reduce(0) { $0 + $1.bytes }
        items = slides.map { $0.info }
    }

    public var count: Int { slides.count }
}

/// One slide's GPU data. Immutable after load.
final class Slide: @unchecked Sendable {
    let url: URL
    let isVideo: Bool
    let duration: Double
    let fps: Double
    let size: SIMD2<Int>
    /// 0 = BT.709, 1 = BT.601, 2 = BT.2020.
    let matrix: UInt32
    /// Video: luma planes (r8Unorm 2D array). Image: BGRA8 2D array with 1 slice.
    let headY: MTLTexture
    /// Video: chroma planes (rg8Unorm 2D array, half size). nil for images.
    let headC: MTLTexture?
    /// Presentation time (s, from clip start) of every cached frame, increasing.
    let headPTS: [Double]
    let bytes: Int
    /// Kept for the streaming decoder (opening a reader on an already-loaded asset is fast).
    let asset: AVURLAsset?
    let track: AVAssetTrack?
    /// Set once (before the deck is published) when the slide's bytes are counted as resident.
    private var memory: MediaMemory?

    func attach(_ m: MediaMemory) {
        guard memory == nil else { return }
        memory = m
        m.add(bytes)
    }
    deinit { memory?.free(bytes) }

    init(url: URL, isVideo: Bool, duration: Double, fps: Double, size: SIMD2<Int>, matrix: UInt32,
         headY: MTLTexture, headC: MTLTexture?, headPTS: [Double], asset: AVURLAsset?, track: AVAssetTrack?) {
        self.asset = asset
        self.track = track
        self.url = url
        self.isVideo = isVideo
        self.duration = duration
        self.fps = fps
        self.size = size
        self.matrix = matrix
        self.headY = headY
        self.headC = headC
        self.headPTS = headPTS
        bytes = headY.allocatedSize + (headC?.allocatedSize ?? 0)
    }

    /// Clip time up to which the cache has frames.
    var headEnd: Double { (headPTS.last ?? 0) + 1 / max(fps, 1) }
    var fullyCached: Bool { !isVideo || headEnd >= duration - 0.5 / max(fps, 1) }

    var info: MediaItemInfo {
        MediaItemInfo(name: url.lastPathComponent, isVideo: isVideo, duration: duration, fps: fps, decodedSize: size,
                      headFrames: headPTS.count, headSeconds: isVideo ? min(headEnd, duration) : 0, fullyCached: fullyCached)
    }

    /// Index of the newest cached frame with pts ≤ t (0 if t is before the first frame).
    @inline(__always) func headIndex(at t: Double, hint: Int) -> Int {
        let n = headPTS.count
        guard n > 1 else { return 0 }
        var i = min(max(hint, 0), n - 1)
        if headPTS[i] > t { i = 0 }
        while i + 1 < n, headPTS[i + 1] <= t { i += 1 }
        return i
    }
}
