// Builds the app icon (App/AppIcon.icns) from the COUNTERMATT logo: the white logo over a circular, neon
// audio spectrum (the "visualiser" part) on a dark macOS rounded square. Deterministic (fixed bar heights).
// Usage: swift Scripts/make-icon.swift            (from the repo root; needs iconutil, part of macOS)
//        swift Scripts/make-icon.swift --png out.png   (one 1024 px preview only)
import AppKit
import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let logoURL = root.appendingPathComponent("logo/logo_countermatt_transparent.png")
guard let logo = NSImage(contentsOf: logoURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write(Data("logo not found at \(logoURL.path)\n".utf8)); exit(1)
}

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }

/// Neon palette around the circle: cyan → violet → magenta → orange → cyan.
func neon(_ t: CGFloat) -> CGColor {
    let stops: [(CGFloat, CGFloat, CGFloat)] = [(0.0, 0.95, 1.0), (0.55, 0.25, 1.0), (1.0, 0.15, 0.75), (1.0, 0.55, 0.1), (0.0, 0.95, 1.0)]
    let x = (t - floor(t)) * CGFloat(stops.count - 1)
    let i = min(Int(x), stops.count - 2), f = x - CGFloat(i)
    let a = stops[i], b = stops[i + 1]
    return rgb(a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f)
}

/// Spectrum-like bar heights: a few smooth "bands" plus fixed jitter (no randomness: reproducible).
/// Mirrored left / right like the logo (bar i and n − i match).
func barHeight(_ i: Int, _ n: Int) -> CGFloat {
    let i = min(i, (n - i) % n)
    let a = CGFloat(i) / CGFloat(n) * 2 * .pi
    let smooth = 0.55 + 0.25 * sin(3 * a + 0.6) + 0.15 * sin(7 * a + 1.9)
    let jitter = 0.2 * sin(CGFloat(i * i) * 12.9898).truncatingRemainder(dividingBy: 1)
    return max(0.12, min(1, smooth + jitter))
}

func render(size px: Int) -> CGImage {
    let s = CGFloat(px) / 1024   // everything is laid out on Apple's 1024 grid
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s, y: s)
    let c = CGPoint(x: 512, y: 512)

    // Rounded square (macOS grid: 824 pt body, 100 pt margin), soft drop shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0, 0, 0, 0.45))
    ctx.addPath(shape); ctx.setFillColor(rgb(0.03, 0.01, 0.06)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    // Background: deep violet glow in the middle fading to near black.
    let bg = CGGradient(colorsSpace: nil, colors: [rgb(0.30, 0.08, 0.50), rgb(0.10, 0.03, 0.20), rgb(0.02, 0.0, 0.05)] as CFArray,
                        locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(bg, startCenter: c, startRadius: 0, endCenter: c, endRadius: 560, options: .drawsAfterEndLocation)

    // Faint concentric rings (sound waves).
    for (i, r) in [200.0, 262, 326, 392].enumerated() {
        ctx.setStrokeColor(rgb(0.7, 0.5, 1.0, 0.10 - CGFloat(i) * 0.018))
        ctx.setLineWidth(3)
        ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
    }

    // Circular spectrum: bars radiating from just outside the logo's disc, neon with glow.
    let n = 72, r0: CGFloat = 150, maxLen: CGFloat = 215
    for pass in 0..<2 {   // glow pass, then crisp pass
        for i in 0..<n {
            let t = CGFloat(i) / CGFloat(n)
            let a = t * 2 * .pi + .pi / 2
            let len = maxLen * barHeight(i, n)
            ctx.saveGState()
            ctx.translateBy(x: c.x, y: c.y); ctx.rotate(by: a)
            let w: CGFloat = 2 * .pi * r0 / CGFloat(n) * 0.62
            let bar = CGPath(roundedRect: CGRect(x: r0, y: -w / 2, width: len, height: w), cornerWidth: w / 2, cornerHeight: w / 2, transform: nil)
            ctx.addPath(bar)
            if pass == 0 {
                ctx.setShadow(offset: .zero, blur: 26, color: neon(t))
                ctx.setFillColor(neon(t).copy(alpha: 0.55)!)
            } else {
                let g = CGGradient(colorsSpace: nil, colors: [neon(t), neon(t).copy(alpha: 0.85)!, rgb(1, 1, 1, 0.95)] as CFArray,
                                   locations: [0, 0.75, 1])!
                ctx.clip()
                ctx.drawLinearGradient(g, start: CGPoint(x: r0, y: 0), end: CGPoint(x: r0 + len, y: 0), options: [])
                ctx.restoreGState()
                continue
            }
            ctx.fillPath()
            ctx.restoreGState()
        }
    }

    // Logo on top: a dark halo separates it from the bars, then a soft white glow.
    let logoRect = CGRect(x: c.x - 330, y: c.y - 330, width: 660, height: 660)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 22, color: rgb(0.02, 0.0, 0.05, 1))
    ctx.draw(logo, in: logoRect); ctx.draw(logo, in: logoRect)
    ctx.restoreGState()
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 14, color: rgb(0.85, 0.8, 1.0, 0.8))
    ctx.draw(logo, in: logoRect)
    ctx.restoreGState()

    // Subtle top highlight (glass).
    let hl = CGGradient(colorsSpace: nil, colors: [rgb(1, 1, 1, 0.10), rgb(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(hl, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 600), options: [])
    ctx.restoreGState()

    // Hairline edge.
    ctx.addPath(shape); ctx.setStrokeColor(rgb(1, 1, 1, 0.12)); ctx.setLineWidth(2); ctx.strokePath()
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: img)
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--png"), i + 1 < args.count {
    try writePNG(render(size: 1024), URL(fileURLWithPath: args[i + 1]))
    exit(0)
}

// Full iconset → App/AppIcon.icns.
let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(getpid()).iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try writePNG(render(size: base), set.appendingPathComponent("icon_\(base)x\(base).png"))
    try writePNG(render(size: base * 2), set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let out = root.appendingPathComponent("App/AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out.path]
try p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
guard p.terminationStatus == 0 else { FileHandle.standardError.write(Data("iconutil failed\n".utf8)); exit(1) }
print("wrote \(out.path)")
