import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import Metal
import Synchronization

/// Media engine counters (any thread).
public struct MediaCounters: Sendable, Equatable {
    /// AVAssetReaders created by the streaming decoder (show time). Deck loading is not counted.
    public var readersCreated: UInt64 = 0
    /// Streamed shots served by re-aiming a pooled reader (seek, no new decoder).
    public var readersReused: UInt64 = 0
    /// Streaming loops done by rewinding an existing reader (no new decoder).
    public var loopResets: UInt64 = 0
    public var framesStreamed: UInt64 = 0
    public var decodeErrors: UInt64 = 0
    /// Frames decoded into cut-head caches while loading decks.
    public var headFramesDecoded: UInt64 = 0
}

public struct MediaConfiguration: Sendable {
    /// GPU memory for all loaded decks' cut-head caches. Default 3 GB (user decision: gig Mac has 24 GB).
    public var memoryBudget = 3 << 30
    /// Largest decoded size: clips/images larger than this are downscaled by the decoder, and the slide
    /// shader scales them to the render size. Library default 720p (~2.25× more cached clip time than 1080p).
    /// **The app decodes at 1080p** (user decision 2026-12-04, review E2: sharper slides over more cached
    /// clips): `EngineBuild.build` sets this to the internal render size.
    public var maxRenderSize = SIMD2<Int>(1280, 720)
    /// Cut-head length per clip is the budget split evenly, capped at this many seconds.
    public var maxHeadSeconds = 1.0
    /// Every clip gets at least this many cached frames, or is skipped as "over memory budget".
    public var minHeadFrames = 2
    /// Timeout for reading one file's metadata.
    public var metadataTimeout = 10.0
    /// Timeout for decoding one clip's cut head while loading (the reader is cancelled, the file skipped).
    public var headDecodeTimeout = 20.0
    /// Timeout for one GPU upload (NV12 blit). Loading: the file is skipped. Streaming: the frame is
    /// dropped and counted in `decodeErrors` (a hung GPU starves the stream, it never freezes the decoder).
    public var uploadTimeout = 1.0
    /// A streaming read (`copyNextSampleBuffer`) taking longer than this marks its slot dead: SlideScene stops
    /// using it (shots play from the cached heads) until the read returns. Other slots keep streaming.
    public var streamReadTimeout = 2.0
    public init() {}
}

/// Media engine (FEATURES.md §5.4 (media engine)): loads slide decks (folders of clips + images) off-thread into GPU
/// cut-head caches, and runs one decode thread that streams frames for shots longer than their cached
/// head. A cut never waits on the disk or a decoder:
/// - every slide's first `headSeconds` are decoded to GPU textures (NV12, decoder-scaled to ≤ render size)
///   when the deck loads, so the first frame of every cut is always resident;
/// - shots shorter than the head (every beat / ½ / ¼ beat at hard-techno tempos) never touch a decoder;
/// - longer shots get a streaming reader prepared one shot ahead (preload ring of 2 slots per SlideScene),
///   reading a window of the clip sized to the shot; a drained reader is pooled per slide and re-aimed
///   (`resetForReadingTimeRanges`, only with its documented preconditions met) for later shots of the
///   same slide and for loops, instead of opening a new decoder. Shots of a slide with no pooled reader
///   open one on the decode thread (never on the render thread).
/// Corrupt or unsupported files are skipped and reported in `MediaDeck.skipped`, never fatal.
public final class MediaEngine: @unchecked Sendable {
    public static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    public static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif"]

    public let device: MTLDevice
    public let configuration: MediaConfiguration
    /// Deck loading's own texture cache + command queue (never shared with the decode thread).
    private let loadUploader: NV12Uploader
    private let worker: DecodeWorker
    let memory = MediaMemory()
    /// Decks loaded and not yet `unload`ed (the engine's own references).
    private let owned = Mutex<[UInt32: MediaDeck]>([:])
    private let loadQueue = DispatchQueue(label: "vis.media.load", qos: .utility)
    /// Render threads hand retired decks / bindings here; released on the janitor queue.
    let retireQueue = RetireQueue<AnyObject>(capacity: 64)
    private let janitor: DispatchSourceTimer

    public init(device: MTLDevice, configuration: MediaConfiguration = MediaConfiguration()) throws {
        self.device = device
        self.configuration = configuration
        loadUploader = try NV12Uploader(device: device, label: "vis.media.load-upload")
        worker = try DecodeWorker(device: device, uploader: try NV12Uploader(device: device, label: "vis.media.stream-upload"),
                                  uploadTimeout: configuration.uploadTimeout, readTimeout: configuration.streamReadTimeout)
        let rq = retireQueue
        janitor = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "vis.media.janitor", qos: .utility))
        janitor.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
        janitor.setEventHandler { rq.drain() }
        janitor.resume()
        worker.start()
    }

    deinit {
        worker.stop()
        janitor.cancel()
    }

    /// GPU bytes actually held by media: loaded decks still alive (including unloaded decks a SlideScene
    /// still shows) and stream rings (2 per prepared SlideScene). Decks are budgeted against this.
    public var residentBytes: Int { memory.resident }
    public var counters: MediaCounters { worker.counters() }

    // MARK: Decks

    /// Loads a deck asynchronously on the media load queue. `completion` runs on that queue.
    /// `replacing`: the deck this load will replace (a reload of the same folder), see the blocking variant.
    public func loadDeck(at folder: URL, name: String? = nil, replacing: MediaDeck? = nil,
                         completion: @escaping @Sendable (Result<MediaDeck, Error>) -> Void) {
        loadQueue.async { [self] in
            completion(Result { try loadDeck(at: folder, name: name, replacing: replacing) })
        }
    }

    /// Loads a deck (blocking; never call on the render thread). Throws only if the folder can't be read
    /// or nothing in it is usable; individual bad files are reported in `MediaDeck.skipped`.
    /// `replacing`: a deck the caller unloads once this one is loaded (a reload). While the engine still owns
    /// it, its bytes don't count against the budget, so a reload gets the same budget as the first load
    /// instead of the budget minus the old copy (review E2). Both copies are resident for the length of the load.
    public func loadDeck(at folder: URL, name: String? = nil, replacing: MediaDeck? = nil) throws -> MediaDeck {
        let t0 = Date()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw VisEngineError.resourcesNotFound("media folder \(folder.path)")
        }
        var skipped: [SkippedMedia] = []
        var candidates: [Candidate] = []
        for url in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let file = url.lastPathComponent
            if file.hasPrefix(".") { continue }
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true { continue }
            let ext = url.pathExtension.lowercased()
            do {
                if Self.videoExtensions.contains(ext) {
                    candidates.append(try videoMetadata(url))
                } else if Self.imageExtensions.contains(ext) {
                    candidates.append(try imageMetadata(url))
                } else {
                    skipped.append(SkippedMedia(file: file, reason: "unsupported file type"))
                }
            } catch {
                skipped.append(SkippedMedia(file: file, reason: Self.reason(error)))
            }
        }

        // Memory budget: images at their decoded size, then an even split of clip seconds.
        let replacedBytes = replacing.map { old in owned.withLock { $0[old.id] === old } ? old.residentBytes : 0 } ?? 0
        let available = max(0, configuration.memoryBudget - max(0, memory.resident - replacedBytes))
        var imageBytes = 0
        for c in candidates where !c.isVideo { imageBytes += textureBytes(c, frames: 1) }
        // Exact allocation size per frame (row alignment etc.), from the device.
        let videoBytesPerSecond = candidates.filter(\.isVideo).reduce(0.0) { $0 + Double(textureBytes($1, frames: 1)) * $1.fps }
        let headSeconds = videoBytesPerSecond > 0
            ? min(configuration.maxHeadSeconds, Double(max(0, available - imageBytes)) * 0.97 / videoBytesPerSecond)
            : 0

        var slides: [Slide] = []
        var used = 0
        for c in candidates {
            let file = c.url.lastPathComponent
            let frames = c.isVideo
                ? max(configuration.minHeadFrames, Int(min((headSeconds * c.fps).rounded(.down), (c.duration * c.fps).rounded(.up) + 1, 100_000)))
                : 1
            let planned = textureBytes(c, frames: frames)
            if used + planned > available {
                skipped.append(SkippedMedia(file: file, reason: "over memory budget (\(configuration.memoryBudget >> 20) MB)"))
                continue
            }
            do {
                let s = c.isVideo ? try decodeHeadWithTimeout(c, frames: frames) : try decodeImage(c)
                guard used + s.bytes <= available else {
                    skipped.append(SkippedMedia(file: file, reason: "over memory budget (\(configuration.memoryBudget >> 20) MB)"))
                    continue
                }
                slides.append(s)
                used += s.bytes
            } catch {
                skipped.append(SkippedMedia(file: file, reason: Self.reason(error)))
            }
        }
        guard !slides.isEmpty else {
            throw VisEngineError.resourcesNotFound("no usable media in \(folder.path) (skipped: \(skipped.map(\.file)))")
        }
        for s in slides { s.attach(memory) }
        let deck = try worker.register { id in
            MediaDeck(id: id, name: name ?? folder.lastPathComponent, folder: folder, slides: slides,
                      skipped: skipped, loadSeconds: Date().timeIntervalSince(t0))
        }
        owned.withLock { $0[deck.id] = deck }
        return deck
    }

    /// Drops the engine's reference to a deck (idempotent). Its GPU memory is freed — and leaves
    /// `residentBytes` — once nothing else holds it; a SlideScene still showing it keeps streaming from it.
    public func unload(_ deck: MediaDeck) {
        _ = owned.withLock { $0.removeValue(forKey: deck.id) }
    }

    // MARK: Slots (prepare time)

    /// A stream ring (counted in `residentBytes`, so decks loaded afterwards get less budget).
    /// Tests: stall the streaming (decode-thread) uploads until `event` reaches `value`.
    func stallStreamUploadsForTests(_ event: MTLSharedEvent, value: UInt64) { worker.stallUploadsForTests(event, value: value) }

    func makeSlot() throws -> StreamSlot {
        let s = try StreamSlot(device: device, size: configuration.maxRenderSize, memory: memory)
        worker.add(s)
        return s
    }
    func removeSlot(_ s: StreamSlot) { worker.remove(s) }

    // MARK: Loading helpers (load queue / caller thread)

    struct Candidate: @unchecked Sendable {
        let url: URL
        let isVideo: Bool
        let size: SIMD2<Int>      // decoded (fitted, even for video)
        let duration: Double
        let fps: Double
        let asset: AVURLAsset?
        let track: AVAssetTrack?
    }

    func fitted(_ w: Double, _ h: Double, even: Bool) -> SIMD2<Int> {
        let m = configuration.maxRenderSize
        let s = min(1, min(Double(m.x) / max(w, 1), Double(m.y) / max(h, 1)))
        var x = max(2, Int((w * s).rounded())), y = max(2, Int((h * s).rounded()))
        if even { x &= ~1; y &= ~1 }
        return SIMD2(x, y)
    }

    private func videoMetadata(_ url: URL) throws -> Candidate {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        struct Meta: @unchecked Sendable { let track: AVAssetTrack; let duration: Double; let size: CGSize; let fps: Float }
        let meta = try blocking(timeout: configuration.metadataTimeout) { () -> Meta in
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let t = tracks.first else { throw MediaError.noVideoTrack }
            let d = try await asset.load(.duration)
            let (size, fps) = try await t.load(.naturalSize, .nominalFrameRate)
            return Meta(track: t, duration: CMTimeGetSeconds(d), size: size, fps: fps)
        }
        guard meta.duration.isFinite, meta.duration > 0 else { throw MediaError.badDuration }
        guard meta.size.width >= 2, meta.size.height >= 2 else { throw MediaError.badSize }
        let fps = meta.fps.isFinite && meta.fps > 1 ? Double(meta.fps) : 30
        return Candidate(url: url, isVideo: true, size: fitted(meta.size.width, meta.size.height, even: true),
                         duration: meta.duration, fps: fps, asset: asset, track: meta.track)
    }

    private func imageMetadata(_ url: URL) throws -> Candidate {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { throw MediaError.unreadableImage }
        let o = props[kCGImagePropertyOrientation] as? Int ?? 1
        let (ow, oh) = o >= 5 ? (h, w) : (w, h)   // EXIF 5–8 rotate by 90°
        return Candidate(url: url, isVideo: false, size: fitted(Double(ow), Double(oh), even: false),
                         duration: 0, fps: 0, asset: nil, track: nil)
    }

    /// `copyNextSampleBuffer()` blocks with no timeout and AVAssetReader can't be cancelled from another
    /// thread safely (measured: intermittent crash). So the head decode runs on its own worker and the
    /// loader waits with a timeout; on timeout the file is skipped and the worker is told to abandon —
    /// it stops at its next frame and cancels its reader on its own thread. A decoder stuck inside
    /// AVFoundation forever costs one parked worker, never the load (or the show).
    private func decodeHeadWithTimeout(_ c: Candidate, frames: Int) throws -> Slide {
        final class Box: @unchecked Sendable { var result: Result<Slide, Error>? }
        let box = Box(), sem = DispatchSemaphore(value: 0), abandon = Flag()
        let job = UncheckedBox((self, c))
        DispatchQueue.global(qos: .userInitiated).async {
            let (engine, cand) = job.value
            box.result = Result { try engine.decodeHead(cand, frames: frames, abandon: abandon) }
            sem.signal()
        }
        guard sem.wait(timeout: .now() + max(configuration.headDecodeTimeout, 0.001)) == .success, let r = box.result else {
            abandon.set(true)
            throw MediaError.timeout
        }
        return try r.get()
    }

    private func decodeHead(_ c: Candidate, frames: Int, abandon: Flag) throws -> Slide {
        guard let asset = c.asset, let track = c.track else { throw MediaError.noVideoTrack }
        let (reader, output) = try Self.makeReader(asset: asset, track: track, size: c.size, randomAccess: false)
        let headDur = min(c.duration, Double(frames) / c.fps + 0.5 / c.fps)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: headDur, preferredTimescale: 600))
        guard reader.startReading() else { throw MediaError.reader(reader.error.map { "\($0)" } ?? "cannot start") }
        defer { reader.cancelReading() }   // same thread as the reads
        let y = try makeArray(.r8Unorm, c.size.x, c.size.y, frames, "head Y \(c.url.lastPathComponent)")
        let cc = try makeArray(.rg8Unorm, c.size.x / 2, c.size.y / 2, frames, "head CbCr \(c.url.lastPathComponent)")
        // Counted while this decode is in flight — including a worker abandoned by the load timeout, which
        // may hold these arrays for a long time. The finished slide is counted again when attached to a deck.
        let inFlightBytes = y.allocatedSize + cc.allocatedSize
        memory.add(inFlightBytes)
        defer { memory.free(inFlightBytes) }
        var pts: [Double] = []
        var matrix: UInt32 = 0
        while pts.count < frames, !abandon.value, let sb = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            if pts.isEmpty { matrix = Self.matrix(of: pb) }
            guard loadUploader.blit(pb, y: y, c: cc, slice: pts.count, timeout: configuration.uploadTimeout) else {
                throw MediaError.reader("GPU upload failed or timed out")
            }
            let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            pts.append(t.isFinite ? max(t, pts.last ?? 0) : (pts.last ?? 0) + 1 / c.fps)
        }
        if abandon.value { throw MediaError.timeout }
        if reader.status == .failed, pts.isEmpty { throw MediaError.reader(reader.error.map { "\($0)" } ?? "decode failed") }
        guard !pts.isEmpty else { throw MediaError.noFrames }
        worker.noteHeadFrames(pts.count)
        return Slide(url: c.url, isVideo: true, duration: c.duration, fps: c.fps, size: c.size, matrix: matrix,
                     headY: y, headC: cc, headPTS: pts, asset: asset, track: track)
    }

    private func decodeImage(_ c: Candidate) throws -> Slide {
        guard let src = CGImageSourceCreateWithURL(c.url as CFURL, nil) else { throw MediaError.unreadableImage }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(c.size.x, c.size.y),
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw MediaError.unreadableImage }
        let w = img.width, h = img.height
        let bpr = w * 4
        var data = [UInt8](repeating: 0, count: bpr * h)
        let ok: Bool = data.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw MediaError.unreadableImage }
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .bgra8Unorm
        d.width = w
        d.height = h
        d.arrayLength = 1
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { throw VisEngineError.allocation("image \(c.url.lastPathComponent)") }
        t.label = "image \(c.url.lastPathComponent)"
        data.withUnsafeBytes { buf in
            if let base = buf.baseAddress {
                t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, slice: 0, withBytes: base,
                          bytesPerRow: bpr, bytesPerImage: bpr * h)
            }
        }
        return Slide(url: c.url, isVideo: false, duration: 0, fps: 0, size: SIMD2(w, h), matrix: 0,
                     headY: t, headC: nil, headPTS: [0], asset: nil, track: nil)
    }

    /// Exact GPU bytes for a slide's cache (`heapTextureSizeAndAlign`, i.e. what allocation will cost).
    func textureBytes(_ c: Candidate, frames: Int) -> Int {
        func one(_ f: MTLPixelFormat, _ w: Int, _ h: Int, _ n: Int) -> Int {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.pixelFormat = f
            d.width = max(w, 1)
            d.height = max(h, 1)
            d.arrayLength = max(n, 1)
            d.usage = [.shaderRead]
            d.storageMode = c.isVideo ? .private : .shared
            let sa = device.heapTextureSizeAndAlign(descriptor: d)
            return (sa.size + sa.align - 1) / sa.align * sa.align
        }
        return c.isVideo ? one(.r8Unorm, c.size.x, c.size.y, frames) + one(.rg8Unorm, c.size.x / 2, c.size.y / 2, frames)
            : one(.bgra8Unorm, c.size.x, c.size.y, 1)
    }

    private func makeArray(_ f: MTLPixelFormat, _ w: Int, _ h: Int, _ n: Int, _ label: String) throws -> MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = f
        d.width = max(w, 1)
        d.height = max(h, 1)
        d.arrayLength = max(n, 1)
        d.usage = [.shaderRead]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { throw VisEngineError.allocation(label) }
        t.label = label
        return t
    }

    static func makeReader(asset: AVAsset, track: AVAssetTrack, size: SIMD2<Int>, randomAccess: Bool) throws
        -> (AVAssetReader, AVAssetReaderTrackOutput) {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw MediaError.reader("\(error)") }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: size.x,
            kCVPixelBufferHeightKey as String: size.y,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        out.alwaysCopiesSampleData = false
        out.supportsRandomAccess = randomAccess
        guard reader.canAdd(out) else { throw MediaError.reader("cannot decode this video format") }
        reader.add(out)
        return (reader, out)
    }

    /// Short, operator-readable reason for a skipped file.
    static func reason(_ error: Error) -> String {
        if let e = error as? MediaError { return e.description }
        if let e = error as? VisEngineError { return e.description }
        let ns = error as NSError
        return ns.localizedFailureReason.map { "\(ns.localizedDescription) \($0)" } ?? ns.localizedDescription
    }

    static func matrix(of pb: CVPixelBuffer) -> UInt32 {
        guard let m = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String else { return 0 }
        if m == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) || m == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String) { return 1 }
        if m == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) { return 2 }
        return 0
    }
}

enum MediaError: Error, CustomStringConvertible {
    case noVideoTrack, badDuration, badSize, unreadableImage, noFrames, timeout
    case reader(String)
    var description: String {
        switch self {
        case .noVideoTrack: "no video track (corrupt or unsupported file)"
        case .badDuration: "invalid duration"
        case .badSize: "invalid video size"
        case .unreadableImage: "unreadable image"
        case .noFrames: "no decodable video frames"
        case .timeout: "timed out reading the file"
        case .reader(let s): "decoder error: \(s)"
        }
    }
}

/// Runs an async operation synchronously with a timeout (load queue only — never the render thread).
private final class ResultBox<T>: @unchecked Sendable { var result: Result<T, Error>? }

func blocking<T: Sendable>(timeout: Double, _ op: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.result = .success(try await op()) } catch { box.result = .failure(error) }
        sem.signal()
    }
    guard sem.wait(timeout: .now() + timeout) == .success, let r = box.result else { throw MediaError.timeout }
    return try r.get()
}

// MARK: - Decode worker

final class WeakDeck: @unchecked Sendable {
    weak var deck: MediaDeck?
    init(_ d: MediaDeck) { deck = d }
}

/// Producer-side state of a StreamSlot (decode thread only).
struct ProducerState {
    var generation: UInt32 = .max
    var reader: AVAssetReader?
    var output: AVAssetReaderTrackOutput?
    var slide: Slide?
    var loopOffset = 0.0
    /// Clip seconds wanted per window (from the request; 0 = to the clip end).
    var span = 0.0
    /// End (clip s) of the range the reader was last set to.
    var windowEnd = 0.0
    /// copyNextSampleBuffer() returned nil while the reader was still `.reading`: the window is fully read,
    /// so `resetForReadingTimeRanges` is legal (header preconditions) and the reader can be pooled.
    var drained = false
    var active: Bool { output != nil }
}

/// A drained stream reader kept for reuse (decode thread only). The slide is held weakly so a pooled
/// reader never keeps a freed deck's GPU memory alive.
struct PooledReader {
    weak var slide: Slide?
    let slideID: ObjectIdentifier
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
}

/// The media decode thread: services every StreamSlot round-robin, decoding ahead into the slot rings.
final class DecodeWorker: @unchecked Sendable {
    private let device: MTLDevice
    private let uploader: NV12Uploader               // decode thread only: own cache + queue, no shared lock
    private let uploadTimeout: Double
    private let slots = Mutex<[StreamSlot]>([])
    /// Every live deck by id, held weakly: a deck stays reachable for streaming as long as anyone holds it.
    private let decks = Mutex<[UInt32: WeakDeck]>([:])
    private var nextID: UInt32 = 0                  // under `decks`
    private let running = Atomic<Bool>(false)
    private let readers = Atomic<UInt64>(0)
    private let loops = Atomic<UInt64>(0)
    private let reused = Atomic<UInt64>(0)
    private let streamed = Atomic<UInt64>(0)
    private let errors = Atomic<UInt64>(0)
    private let headFrames = Atomic<UInt64>(0)

    private let readTimeout: Double
    private var monitor: DispatchSourceTimer?

    init(device: MTLDevice, uploader: NV12Uploader, uploadTimeout: Double, readTimeout: Double) {
        self.device = device
        self.uploader = uploader
        self.uploadTimeout = uploadTimeout
        self.readTimeout = readTimeout
    }

    func counters() -> MediaCounters {
        MediaCounters(readersCreated: readers.load(ordering: .relaxed), readersReused: reused.load(ordering: .relaxed),
                      loopResets: loops.load(ordering: .relaxed),
                      framesStreamed: streamed.load(ordering: .relaxed), decodeErrors: errors.load(ordering: .relaxed),
                      headFramesDecoded: headFrames.load(ordering: .relaxed))
    }
    func noteHeadFrames(_ n: Int) { headFrames.add(UInt64(n), ordering: .relaxed) }

    /// Picks an id (1…4095) no live deck uses, creates the deck with it and registers it, atomically.
    func register(_ make: (UInt32) -> MediaDeck) throws -> MediaDeck {
        try decks.withLock { map -> MediaDeck in
            for _ in 0..<4095 {
                nextID = nextID % 4095 + 1
                if map[nextID]?.deck == nil {
                    let d = make(nextID)
                    map[nextID] = WeakDeck(d)
                    return d
                }
            }
            throw VisEngineError.allocation("deck id: 4095 decks alive")
        }
    }
    func deck(_ id: UInt32) -> MediaDeck? { decks.withLock { $0[id]?.deck } }
    func stallUploadsForTests(_ e: MTLSharedEvent, value: UInt64) { uploader.stallForTests(e, value: value) }
    /// Each slot gets its own decode thread, so a read stuck inside AVFoundation blocks only that slot.
    func add(_ s: StreamSlot) {
        slots.withLock { $0.append(s) }
        s.attached.store(true, ordering: .releasing)
        guard running.load(ordering: .relaxed) else { return }
        let t = Thread { [self] in runSlot(s) }
        t.name = "vis.media.decode"
        t.qualityOfService = .userInitiated
        t.start()
    }
    func remove(_ s: StreamSlot) {
        s.attached.store(false, ordering: .releasing)
        slots.withLock { $0.removeAll { $0 === s } }
    }

    func start() {
        guard !running.exchange(true, ordering: .relaxed) else { return }
        // Read watchdog: a slot whose current read has run longer than readTimeout is marked dead.
        let m = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "vis.media.read-watchdog", qos: .utility))
        m.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        m.setEventHandler { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            for s in slots.withLock({ $0 }) where Self.claimHungRead(s, now: now, timeout: readTimeout) {
                Self.markDead(s)
                errors.add(1, ordering: .relaxed)
            }
            uploader.flush()
        }
        m.resume()
        monitor = m
    }
    func stop() {
        running.store(false, ordering: .relaxed)
        monitor?.cancel()
    }

    /// Watchdog step 1: claim THIS read (CAS t0 → `readHung`) if it has run longer than `timeout`. If the read
    /// returned in between, the CAS fails and nothing is marked.
    static func claimHungRead(_ s: StreamSlot, now: UInt64, timeout: Double) -> Bool {
        let t0 = s.readStartedNs.load(ordering: .acquiring)
        guard t0 != 0, t0 != StreamSlot.readHung, now > t0, Double(now - t0) / 1e9 > timeout else { return false }
        return s.readStartedNs.compareExchange(expected: t0, desired: StreamSlot.readHung, ordering: .acquiringAndReleasing).exchanged
    }

    /// Watchdog step 2 (after a successful claim): mark the slot dead, then re-check. The decode thread may have
    /// returned between the claim and this store (its `exchange(0)` saw `readHung` and already stored
    /// dead = false, which this store would overwrite): if the sentinel is gone, the read is over → not dead.
    /// Any interleaving ends with dead == (a hung read is still in flight).
    static func markDead(_ s: StreamSlot) {
        s.dead.store(true, ordering: .sequentiallyConsistent)
        if s.readStartedNs.load(ordering: .sequentiallyConsistent) != StreamSlot.readHung {
            s.dead.store(false, ordering: .sequentiallyConsistent)
        }
    }

    /// Decode-thread side of a read's end (see `service`): true if the watchdog had declared it hung.
    static func finishRead(_ s: StreamSlot) -> Bool {
        s.readStartedNs.exchange(0, ordering: .sequentiallyConsistent) == StreamSlot.readHung
    }

    private func runSlot(_ s: StreamSlot) {
        while running.load(ordering: .relaxed), s.attached.load(ordering: .acquiring) {
            if !service(s) { Thread.sleep(forTimeInterval: 0.001) }
        }
        s.producer.reader?.cancelReading()
        s.producer = ProducerState()
        if !running.load(ordering: .relaxed) { drainPool() }
    }

    // MARK: Reader pool (decode thread only)

    static let poolCapacity = 4
    private let poolLock = Mutex<Void>(())           // guards `poolItems` (shared by the slot threads)
    private var poolItems: [PooledReader] = []

    /// Keeps a producer's reader for reuse if it is drained and healthy, else cancels it (on the thread that
    /// read from it). Pooled readers are handed between slot threads under the pool lock (never concurrently).
    private func retireReader(_ p: ProducerState) {
        guard let r = p.reader, let o = p.output else { return }
        guard p.drained, r.status == .reading, let slide = p.slide else { r.cancelReading(); return }
        var evicted: [AVAssetReader] = []
        poolLock.withLock { _ in
            poolItems.removeAll { e in
                let stale = e.slide == nil || e.slideID == ObjectIdentifier(slide)
                if stale { evicted.append(e.reader) }
                return stale
            }
            if poolItems.count >= Self.poolCapacity { evicted.append(poolItems.removeFirst().reader) }
            poolItems.append(PooledReader(slide: slide, slideID: ObjectIdentifier(slide), reader: r, output: o))
        }
        for e in evicted { e.cancelReading() }
    }

    private func takePooled(_ slide: Slide) -> PooledReader? {
        var taken: PooledReader?
        poolLock.withLock { _ in
            if let i = poolItems.firstIndex(where: { $0.slideID == ObjectIdentifier(slide) && $0.slide === slide }) {
                taken = poolItems.remove(at: i)
            }
        }
        return taken
    }

    private func drainPool() {
        var all: [PooledReader] = []
        poolLock.withLock { _ in all = poolItems; poolItems.removeAll() }
        for e in all { e.reader.cancelReading() }
    }

    /// Clip range [start, end) for a window, validated against every `resetForReadingTimeRanges`
    /// precondition we can check (numeric, non-negative, non-empty). nil = don't touch the reader.
    static func window(_ slide: Slide, start: Double, span: Double) -> CMTimeRange? {
        let frame = 1 / max(slide.fps, 1)
        guard slide.duration.isFinite, slide.duration > frame, start.isFinite, span.isFinite else { return nil }
        let s = min(max(start, 0), slide.duration - frame)
        let e = span > 0 ? min(slide.duration, s + max(span, 2 * frame)) : slide.duration
        let r = CMTimeRange(start: CMTime(seconds: s, preferredTimescale: 600), end: CMTime(seconds: e, preferredTimescale: 600))
        guard r.start.isNumeric, r.duration.isNumeric, r.duration > .zero else { return nil }
        return r
    }

    /// Re-aims a drained reader at `range` (no new decoder). Only with every documented precondition met:
    /// random access on, reading started, all samples of the last range read (copy returned nil), not
    /// failed / cancelled, never `markConfigurationAsFinal`. Otherwise false (caller opens a new reader).
    private func reset(_ o: AVAssetReaderTrackOutput, reader r: AVAssetReader, drained: Bool, to range: CMTimeRange) -> Bool {
        guard drained, o.supportsRandomAccess, r.status == .reading else { return false }
        o.reset(forReadingTimeRanges: [NSValue(timeRange: range)])
        return true
    }

    /// One step for one slot. Returns true if it did work.
    private func service(_ s: StreamSlot) -> Bool {
        let req = s.loadRequest()
        var p = s.producer
        if req.generation != p.generation {
            // New request with no read in flight: the slot is usable (a hung read clears it when it returns).
            if s.readStartedNs.load(ordering: .acquiring) == 0 { s.dead.store(false, ordering: .releasing) }
            retireReader(p)
            p = ProducerState()
            p.generation = req.generation
            if !req.isStop, let deck = deck(req.deck), Int(req.clip) < deck.slides.count {
                let slide = deck.slides[Int(req.clip)]
                p.span = s.span(for: req.generation)
                if slide.isVideo, let asset = slide.asset, let track = slide.track,
                   let range = Self.window(slide, start: req.start, span: p.span) {
                    if let e = takePooled(slide), reset(e.output, reader: e.reader, drained: true, to: range) {
                        reused.add(1, ordering: .relaxed)
                        p.reader = e.reader
                        p.output = e.output
                    } else {
                        do {
                            let (r, o) = try MediaEngine.makeReader(asset: asset, track: track, size: slide.size, randomAccess: true)
                            r.timeRange = range
                            if r.startReading() {
                                readers.add(1, ordering: .relaxed)
                                p.reader = r
                                p.output = o
                            } else {
                                errors.add(1, ordering: .relaxed)
                            }
                        } catch {
                            errors.add(1, ordering: .relaxed)
                        }
                    }
                    if p.reader != nil {
                        p.slide = slide
                        p.windowEnd = CMTimeGetSeconds(range.end)
                    }
                }
            }
            s.producer = p
            return true
        }
        guard p.active, s.canWrite, let out = p.output, let slide = p.slide, let reader = p.reader else { return false }
        if p.drained {
            // Window fully read. Continue only once the consumer is down to the last decoded frame (the shot
            // really outlasts its planned window, e.g. the cut mode changed); a shot that ends inside its
            // 15 % margin leaves the reader drained, so it can be pooled and re-aimed.
            guard s.written.load(ordering: .relaxed) &- s.released.load(ordering: .acquiring) <= 1 else { return false }
            let frame = 1 / max(slide.fps, 1)
            let wrap = p.windowEnd >= slide.duration - frame
            let start = wrap ? 0 : p.windowEnd
            if let range = Self.window(slide, start: start, span: p.span),
               reset(out, reader: reader, drained: true, to: range) {
                if wrap { p.loopOffset += slide.duration; loops.add(1, ordering: .relaxed) }
                p.windowEnd = CMTimeGetSeconds(range.end)
                p.drained = false
            } else {
                errors.add(1, ordering: .relaxed)      // can't continue legally: stop this stream
                reader.cancelReading()
                p.reader = nil
                p.output = nil
            }
            s.producer = p
            return true
        }
        s.readStartedNs.store(DispatchTime.now().uptimeNanoseconds, ordering: .releasing)
        let delayMs = s.testReadDelayMs.load(ordering: .relaxed)                 // tests: simulate a hung read
        if delayMs > 0 { Thread.sleep(forTimeInterval: Double(delayMs) / 1000) }
        let next = out.copyNextSampleBuffer()
        if Self.finishRead(s) {
            // The read came back after the slot was declared dead: drop this reader, the slot is usable again.
            // (If the watchdog's dead = true lands after this, its re-check clears it — see markDead.)
            reader.cancelReading()
            p.reader = nil
            p.output = nil
            s.producer = p
            s.dead.store(false, ordering: .sequentiallyConsistent)
            return true
        }
        if let sb = next {
            if let pb = CMSampleBufferGetImageBuffer(sb) {
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                if uploader.blit(pb, y: s.y, c: s.c, slice: s.writeSlice, timeout: uploadTimeout) {
                    if s.loadRequest().generation == p.generation {
                        s.publish(generation: p.generation, pts: (pts.isFinite ? pts : 0) + p.loopOffset)
                        streamed.add(1, ordering: .relaxed)
                    }
                } else {
                    errors.add(1, ordering: .relaxed)     // upload failed / GPU timed out: drop this frame
                }
            }
        } else if reader.status == .reading {
            p.drained = true                               // all samples of the window read
        } else {
            if reader.status == .failed { errors.add(1, ordering: .relaxed) }
            p.reader = nil
            p.output = nil
        }
        s.producer = p
        return true
    }
}

/// A Bool shared across threads (closures can't capture a noncopyable `Atomic`).
final class Flag: Sendable {
    private let v = Atomic<Bool>(false)
    var value: Bool { v.load(ordering: .acquiring) }
    func set(_ b: Bool) { v.store(b, ordering: .releasing) }
}

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}

/// NV12 → texture-array uploader with its OWN CVMetalTextureCache and command queue. One per user (deck
/// loading, decode thread), so a slow or hung GPU upload in one never blocks the other. The lock only
/// serialises texture-cache calls among threads sharing this uploader (several concurrent deck loads);
/// the GPU wait happens outside it, with a timeout.
final class NV12Uploader: @unchecked Sendable {
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let lock = Mutex<Void>(())

    init(device: MTLDevice, label: String) throws {
        guard let q = device.makeCommandQueue() else { throw VisEngineError.allocation("\(label) queue") }
        q.label = label
        queue = q
        var c: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &c)
        guard let c else { throw VisEngineError.allocation("CVMetalTextureCache") }
        cache = c
    }

    func flush() { lock.withLock { _ in CVMetalTextureCacheFlush(cache, 0) } }

    /// Tests: stall this uploader's queue until `event` reaches `value` (simulates a hung GPU).
    func stallForTests(_ event: MTLSharedEvent, value: UInt64) {
        guard let cb = queue.makeCommandBuffer() else { return }
        cb.encodeWaitForEvent(event, value: value)
        cb.commit()
    }

    /// Copies both planes of an NV12 pixel buffer into `slice` of the destination arrays and waits for the
    /// GPU up to `timeout` s (completion handler + semaphore, never `waitUntilCompleted`). False on failure
    /// or timeout; on timeout the blit may still land later — callers never publish that slice.
    func blit(_ pb: CVPixelBuffer, y: MTLTexture, c: MTLTexture, slice: Int, timeout: Double) -> Bool {
        guard CVPixelBufferGetPlaneCount(pb) == 2 else { return false }
        let sem = DispatchSemaphore(value: 0)
        let ok = Flag()
        let committed = lock.withLock { _ -> Bool in
            var ty: CVMetalTexture?, tc: CVMetalTexture?
            let w0 = CVPixelBufferGetWidthOfPlane(pb, 0), h0 = CVPixelBufferGetHeightOfPlane(pb, 0)
            let w1 = CVPixelBufferGetWidthOfPlane(pb, 1), h1 = CVPixelBufferGetHeightOfPlane(pb, 1)
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r8Unorm, w0, h0, 0, &ty)
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rg8Unorm, w1, h1, 1, &tc)
            guard let ty, let tc, let sy = CVMetalTextureGetTexture(ty), let sc = CVMetalTextureGetTexture(tc),
                  let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return false }
            blit.copy(from: sy, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: min(w0, y.width), height: min(h0, y.height), depth: 1),
                      to: y, destinationSlice: slice, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.copy(from: sc, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: min(w1, c.width), height: min(h1, c.height), depth: 1),
                      to: c, destinationSlice: slice, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            let keep = CVTexturePair(ty, tc, pb)       // source textures + buffer live until the GPU is done
            cb.addCompletedHandler { cb in
                withExtendedLifetime(keep) { ok.set(cb.status == .completed) }
                sem.signal()
            }
            cb.commit()
            return true
        }
        guard committed else { return false }
        guard sem.wait(timeout: .now() + max(timeout, 0.01)) == .success else { return false }
        return ok.value
    }
}

private final class CVTexturePair: @unchecked Sendable {
    let a: CVMetalTexture, b: CVMetalTexture, buffer: CVPixelBuffer
    init(_ a: CVMetalTexture, _ b: CVMetalTexture, _ buffer: CVPixelBuffer) { self.a = a; self.b = b; self.buffer = buffer }
}
