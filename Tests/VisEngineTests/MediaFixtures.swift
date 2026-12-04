import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Generated media fixtures (cached in the temp dir across runs; regenerated if incomplete).
enum MediaFixtures {
    static let version = "v2"
    static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("vis-media-fixtures-\(version)") }
    /// 24 × 1080p30 H.264 clips (1–5 s, keyframe every 15 frames like S5) + 2 images + corrupt files.
    static var deck: URL { root.appendingPathComponent("deck") }
    /// One mid-grey 640×360 clip + one pure red PNG (colour-conversion checks).
    static var solid: URL { root.appendingPathComponent("solid") }

    static let lock = NSLock()

    static func ensure() throws {
        lock.lock(); defer { lock.unlock() }
        let marker = root.appendingPathComponent("complete")
        if FileManager.default.fileExists(atPath: marker.path) { return }
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: deck, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: solid, withIntermediateDirectories: true)
        for i in 0..<24 {
            try writeClip(deck.appendingPathComponent(String(format: "clip%02d.mp4", i)), w: 1920, h: 1080,
                          seconds: 1 + i % 5, hue: Double(i) / 24, moving: true)
        }
        try writeImage(deck.appendingPathComponent("photo-large.png"), w: 2400, h: 1600, rgb: (0.1, 0.6, 0.9), type: .png)
        try writeImage(deck.appendingPathComponent("photo-small.jpg"), w: 800, h: 600, rgb: (0.9, 0.5, 0.1), type: .jpeg)
        // Corrupt / unsupported files: must be skipped and reported, never fatal.
        try Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 7919) }).write(to: deck.appendingPathComponent("broken.mp4"))
        let clip = try Data(contentsOf: deck.appendingPathComponent("clip03.mp4"))
        try clip.prefix(30_000).write(to: deck.appendingPathComponent("truncated.mov"))
        try Data("not media".utf8).write(to: deck.appendingPathComponent("readme.txt"))
        try Data([0xFF, 0xD8, 0x00, 0x01]).write(to: deck.appendingPathComponent("bad-image.jpg"))

        try writeClip(solid.appendingPathComponent("a-grey.mp4"), w: 640, h: 360, seconds: 2, hue: -1, moving: false)
        try writeImage(solid.appendingPathComponent("b-red.png"), w: 320, h: 180, rgb: (1, 0, 0), type: .png)
        try Data().write(to: marker)
    }

    /// hue < 0 → flat mid grey (sRGB 0.5).
    static func writeClip(_ url: URL, w: Int, h: Int, seconds: Int, hue: Double, moving: Bool) throws {
        try? FileManager.default.removeItem(at: url)
        let fps: Int32 = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 15, AVVideoAverageBitRateKey: 12_000_000],
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let (r, g, b) = hue < 0 ? (0.5, 0.5, 0.5) : hsv(hue, 0.9, 0.4)
        for f in 0..<(seconds * Int(fps)) {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            guard let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
            var pbOut: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
            guard let pb = pbOut else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb),
               let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                if moving {
                    let t = Double(f) / Double(fps)
                    let x = Double(w) / 2 + Double(w) * 0.3 * sin(t * 2)
                    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                    ctx.fill(CGRect(x: x - 150, y: Double(h) / 2 - 150, width: 300, height: 300))
                    // frame counter bar (visible frame drops)
                    ctx.fill(CGRect(x: 0, y: 0, width: Double(w) * Double(f % 30) / 30, height: 20))
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    static func writeImage(_ url: URL, w: Int, h: Int, rgb: (Double, Double, Double), type: UTType) throws {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
        ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    static func hsv(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
        let i = Int(h * 6) % 6, f = h * 6 - Double(Int(h * 6))
        let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
        switch i {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }
}
