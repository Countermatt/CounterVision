// Extract faces from photos to transparent PNGs (macOS Vision, on-device).
// Usage: swiftc -O -o /tmp/extract-faces Scripts/photo-tools/extract-faces.swift
//        /tmp/extract-faces <inDir> <outDir> [--heads]
// --heads: taller / wider crop so hats, caps, beanies and hoods are kept (2026-11-28).
// Then: python3 -I Scripts/photo-tools/clean-edges.py <outDir> <finalDir>   (crisp edges, holes filled, trimmed).
// Private photos: keep inputs/outputs in a git-ignored folder (face_photo/, face_to_do/, face_to_filter/…).
// For each detected face: crop the head (face box + margin for hair), alpha = that person's instance mask
// (VNGeneratePersonInstanceMaskRequest; falls back to VNGeneratePersonSegmentationRequest), faded out below the chin.
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

let args = CommandLine.arguments
guard args.count == 3 || (args.count == 4 && args[3] == "--heads") else { print("usage: extract-faces <inDir> <outDir> [--heads]"); exit(2) }
let heads = args.count == 4
let inDir = URL(fileURLWithPath: args[1]), outDir = URL(fileURLWithPath: args[2])
let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
let exts: Set<String> = ["jpg", "jpeg", "png", "heic", "tif", "tiff"]
let files = (try? FileManager.default.contentsOfDirectory(at: inDir, includingPropertiesForKeys: nil))?
    .filter { exts.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

func writePNG(_ img: CIImage, _ url: URL) -> Bool {
    guard let cg = ctx.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, cg, nil)
    return CGImageDestinationFinalize(dest)
}

/// Low-res mask → full-res, edges snapped to the photo (CIEdgePreserveUpsampleFilter), then slightly tightened.
func refine(_ small: CIImage, guide: CIImage) -> CIImage {
    let up = CIFilter(name: "CIEdgePreserveUpsampleFilter", parameters: [
        kCIInputImageKey: guide, "inputSmallImage": small,
        "inputSpatialSigma": 3.0, "inputLumaSigma": 0.15])?.outputImage ?? small
    // Tighten the soft fringe a little: alpha' = clamp((a - 0.1) * 1.25).
    return up.cropped(to: guide.extent).applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: 1.25, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1.25, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: 1.25, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        "inputBiasVector": CIVector(x: -0.125, y: -0.125, z: -0.125, w: 0)]).applyingFilter("CIColorClamp")
}

/// Light denoise; long side to [1080, 2160] with Lanczos; unsharp mask when upscaled.
func enhance(_ img: CIImage) -> CIImage {
    let den = img.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.015, "inputSharpness": 0.5])
        .cropped(to: img.extent)
    let long = max(img.extent.width, img.extent.height)
    let scale = long < 1080 ? 1080 / long : (long > 2160 ? 2160 / long : 1)
    guard scale != 1 else { return den }
    var out = den.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
    if scale > 1 {
        out = out.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 1.2 * scale, kCIInputIntensityKey: 0.45])
    }
    return out.cropped(to: CGRect(x: 0, y: 0, width: (img.extent.width * scale).rounded(), height: (img.extent.height * scale).rounded()))
}

/// Fraction of clearly opaque pixels (skip empty false detections).
func coverage(_ img: CIImage) -> Double {
    let small = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 64 / max(img.extent.width, img.extent.height)])
    var buf = [UInt8](repeating: 0, count: 64 * 64 * 4)
    ctx.render(small, toBitmap: &buf, rowBytes: 64 * 4, bounds: CGRect(x: 0, y: 0, width: 64, height: 64), format: .RGBA8, colorSpace: nil)
    var n = 0, lit = 0
    let w = Int(small.extent.width.rounded(.down)), h = Int(small.extent.height.rounded(.down))
    for y in 0..<min(64, h) { for x in 0..<min(64, w) { n += 1; if buf[(y * 64 + x) * 4 + 3] > 128 { lit += 1 } } }
    return n == 0 ? 0 : Double(lit) / Double(n)
}

var total = 0
for url in files {
    guard var image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { print("skip (unreadable) \(url.lastPathComponent)"); continue }
    image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    let W = image.extent.width, H = image.extent.height
    guard let cg = ctx.createCGImage(image, from: image.extent) else { continue }
    let handler = VNImageRequestHandler(cgImage: cg, options: [:])
    let faceReq = VNDetectFaceRectanglesRequest()
    let instReq = VNGeneratePersonInstanceMaskRequest()
    let segReq = VNGeneratePersonSegmentationRequest(); segReq.qualityLevel = .accurate
    do { try handler.perform([faceReq, instReq]) } catch { print("vision failed \(url.lastPathComponent): \(error)"); continue }
    let faces = (faceReq.results ?? []).filter { $0.confidence > 0.6 && $0.boundingBox.width * W > 40 }
        .sorted { $0.boundingBox.minX < $1.boundingBox.minX }
    if faces.isEmpty { print("no face  \(url.lastPathComponent)"); continue }
    let inst = instReq.results?.first
    var segMask: CIImage? = nil
    let base = url.deletingPathExtension().lastPathComponent
    for (i, f) in faces.enumerated() {
        // Face box in pixels (CIImage coords: origin bottom-left, same as Vision's normalised box).
        let b = f.boundingBox
        let fx = b.minX * W, fy = b.minY * H, fw = b.width * W, fh = b.height * H
        let crop = (heads ? CGRect(x: fx - 0.9 * fw, y: fy - 0.45 * fh, width: fw * 2.8, height: fh * 3.1)
                          : CGRect(x: fx - 0.55 * fw, y: fy - 0.45 * fh, width: fw * 2.1, height: fh * 2.25)).integral
            .intersection(image.extent)
        // Person mask for this face.
        var mask: CIImage? = nil
        if let inst, !inst.allInstances.isEmpty {
            // Pick the instance covering the face centre.
            let cx = b.midX, cy = 1 - b.midY   // instance mask buffer has a top-left origin
            let lbl = inst.instanceMask
            CVPixelBufferLockBaseAddress(lbl, .readOnly)
            let lw = CVPixelBufferGetWidth(lbl), lh = CVPixelBufferGetHeight(lbl), rb = CVPixelBufferGetBytesPerRow(lbl)
            var chosen: Int = 0
            if let p = CVPixelBufferGetBaseAddress(lbl)?.assumingMemoryBound(to: UInt8.self) {
                var counts = [Int: Int]()
                for dy in -3...3 { for dx in -3...3 {
                    let x = min(lw - 1, max(0, Int(cx * Double(lw)) + dx * lw / 200)), y = min(lh - 1, max(0, Int(cy * Double(lh)) + dy * lh / 200))
                    let v = Int(p[y * rb + x]); if v > 0 { counts[v, default: 0] += 1 }
                } }
                chosen = counts.max { $0.value < $1.value }?.key ?? 0
            }
            CVPixelBufferUnlockBaseAddress(lbl, .readOnly)
            if chosen > 0, let pb = try? inst.generateMask(forInstances: IndexSet(integer: chosen)) {
                mask = refine(CIImage(cvPixelBuffer: pb), guide: image)
            }
        }
        if mask == nil {
            if segMask == nil, (try? handler.perform([segReq])) != nil, let pb = segReq.results?.first?.pixelBuffer {
                segMask = refine(CIImage(cvPixelBuffer: pb), guide: image)
            }
            mask = segMask
        }
        guard var m = mask else { print("no mask  \(base) face \(i + 1)"); continue }
        if m.extent.width != W || m.extent.height != H {
            m = m.transformed(by: CGAffineTransform(scaleX: W / m.extent.width, y: H / m.extent.height))
        }
        // Empty check on the person mask alone (false face detections have no person under them).
        let personCov = coverage(m.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .applyingFilter("CIMaskToAlpha"))
        if personCov < 0.12 { print(String(format: "empty    %@ face %d (person coverage %.3f), skipped", base, i + 1, personCov)); continue }
        // Keep the inner face opaque: a soft ellipse INSIDE the detected face box (always skin), so a mask dropout on
        // a cheek or forehead can't punch a hole, without adding any background outside the face outline.
        let rx = 0.40 * fw, ry = 0.48 * fh
        let ell = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: 0, y: 0), "inputRadius0": 0.8 * rx, "inputRadius1": rx,
            "inputColor0": CIColor.white, "inputColor1": CIColor.black])!.outputImage!
            .transformed(by: CGAffineTransform(scaleX: 1, y: ry / rx))
            .transformed(by: CGAffineTransform(translationX: b.midX * W, y: fy + 0.5 * fh))
            .cropped(to: image.extent)
        m = ell.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: m]).cropped(to: image.extent)
        // Fade out below the chin (keep head + a little neck): vertical gradient from the chin down.
        let fadeTop = fy + 0.05 * fh, fadeBottom = fy - 0.30 * fh
        let fade = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: fadeTop), "inputColor0": CIColor.white,
            "inputPoint1": CIVector(x: 0, y: fadeBottom), "inputColor1": CIColor.black])!.outputImage!.cropped(to: image.extent)
        let alpha = m.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: fade])
        let cut = image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: image.extent),
            kCIInputMaskImageKey: alpha])
        let raw = cut.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let out = enhance(raw)
        let name = faces.count == 1 ? "\(base).png" : "\(base)_face\(i + 1).png"
        if writePNG(out, outDir.appendingPathComponent(name)) { total += 1; print("ok       \(name)  \(Int(crop.width))x\(Int(crop.height)) -> \(Int(out.extent.width))x\(Int(out.extent.height))") }
        else { print("write failed \(name)") }
    }
}
print("done: \(total) face PNGs from \(files.count) photos")
