// Enhance face cut-outs (transparent PNGs) in place of quality, on-device (Core Image; nothing uploaded). 2026-11-30.
// Usage: swiftc -O -o /tmp/enhance-faces Scripts/photo-tools/enhance-faces.swift
//        /tmp/enhance-faces <inDir> <outDir> [--min-long 1024]
// Private photos: keep inputs/outputs in git-ignored folders (face_photo/, face_photo_original/, …).
//
// Per image (the alpha channel is kept EXACTLY — only the colour changes):
//  1. long side < --min-long → Lanczos upscale to it (alpha scaled the same way); never downscales
//  2. colours bled outward under the transparent area (normalized-convolution blur), so the filters below don't pull
//     dark / foreign colour in at the cut-out's edge
//  3. light noise reduction, gentle shadow lift, fine luminance sharpening (stronger when upscaled), a little vibrance
//     (ENHANCE_STAGES=nr,hs,sharp,vib picks stages, for testing)
//  4. original alpha re-applied → PNG (sRGB, RGBA8)
// Upscaling can't invent detail that isn't in the photo; this makes what is there crisper and clearer.
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

var args = Array(CommandLine.arguments.dropFirst())
var minLong: CGFloat = 1024
if let i = args.firstIndex(of: "--min-long"), i + 1 < args.count, let v = Double(args[i + 1]) { minLong = CGFloat(v); args.removeSubrange(i...(i + 1)) }
guard args.count == 2 else { print("usage: enhance-faces <inDir> <outDir> [--min-long 1024]"); exit(2) }
let inDir = URL(fileURLWithPath: args[0]), outDir = URL(fileURLWithPath: args[1])
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CIContext(options: [.workingColorSpace: srgb])

/// Blur of the premultiplied image, unpremultiplied (= colour of the nearby opaque pixels), made opaque.
func bleed(_ img: CIImage, radius: Double) -> CIImage {
    img.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
        .cropped(to: img.extent).applyingFilter("CIUnpremultiply")
        .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                     "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
}

func enhance(_ src: CIImage) -> CIImage {
    var img = src
    let long = max(img.extent.width, img.extent.height)
    var scale: CGFloat = 1
    if long < minLong {
        scale = minLong / long
        img = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
        img = img.cropped(to: CGRect(x: 0, y: 0, width: (src.extent.width * scale).rounded(), height: (src.extent.height * scale).rounded()))
    }
    let extent = img.extent
    let L = Double(max(extent.width, extent.height))   // colour-bleed radii scale with the image
    // 2. opaque version: original over its own colour bleed (wide, then narrow)
    let opaque = img.composited(over: bleed(img, radius: L * 0.01).composited(over: bleed(img, radius: L * 0.04)))
        .cropped(to: extent)
    // 3. enhancement on the opaque image
    let stages = ProcessInfo.processInfo.environment["ENHANCE_STAGES"].map { Set($0.split(separator: ",").map(String.init)) }
    func on(_ s: String) -> Bool { stages?.contains(s) ?? true }
    var e = opaque
    if on("nr") { e = e.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.012, "inputSharpness": 0.45]) }
    if on("hs") { e = e.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputShadowAmount": 0.2, "inputHighlightAmount": 0.95,
                                                               kCIInputRadiusKey: L * 0.01]) }
    // (No wide "clarity" pass: CIUnsharpMask at a ~20 px radius darkened faces by ~0.1 and clipped ~20 % of pixels, and
    // CIMix clamps the negative amount a manual version needs — measured 2026-11-30.)
    if on("sharp") {
        e = e.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [
            "inputSharpness": scale > 1.01 ? 0.55 : 0.35, kCIInputRadiusKey: max(1.2, 1.0 * Double(scale))]).cropped(to: extent)
    }
    if on("vib") { e = e.applyingFilter("CIVibrance", parameters: ["inputAmount": 0.12]).cropped(to: extent) }
    // 4. exact original alpha back: source-in = enhanced colour × the (scaled) original's alpha
    return e.applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: extent)
}

let files = ((try? FileManager.default.contentsOfDirectory(at: inDir, includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension.lowercased() == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
var done = 0, failed: [String] = []
for url in files {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        failed.append(url.lastPathComponent); continue
    }
    let out = enhance(CIImage(cgImage: cg))
    let dst = outDir.appendingPathComponent(url.lastPathComponent)
    guard let ocg = ctx.createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: srgb),
          let d = CGImageDestinationCreateWithURL(dst as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        failed.append(url.lastPathComponent); continue
    }
    CGImageDestinationAddImage(d, ocg, nil)
    if CGImageDestinationFinalize(d) { done += 1 } else { failed.append(url.lastPathComponent) }
}
print("enhanced \(done) of \(files.count)" + (failed.isEmpty ? "" : "; failed: \(failed.joined(separator: ", "))"))
