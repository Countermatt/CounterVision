// Stage UI building blocks: large hit targets, dark, low luminance for dark booths (no white surfaces, no
// animation, no flashing). Colour themes (2026-12-04, SETUP › Colour theme): Neon (magenta / deep purple),
// Graphite (black / grey, monochrome), Matrix (green on black, monospaced). Status colours (ok / warn / fail /
// info) are the same in every theme so their meaning never changes.
import AppKit
import IOSurface
import SwiftUI

/// Operator UI colour theme. A UI preference (UserDefaults), not part of the show file.
enum UITheme: String, CaseIterable, Sendable {
    case neon, graphite, matrix
    static let storageKey = "ui.theme"
    /// Thread-safe read (UserDefaults); the window root observes the same key and rebuilds on change.
    static var current: UITheme { UITheme(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .neon }

    var title: String {
        switch self {
        case .neon: "Neon"
        case .graphite: "Graphite"
        case .matrix: "Matrix"
        }
    }

    struct Palette: Sendable {
        let bg, bg2, panel, elevated, input: UInt32
        let border, borderSubtle, borderActive: UInt32
        let accent, accent2, highlight: UInt32
        let text, dim, muted: UInt32
        let auto: UInt32
    }

    var palette: Palette {
        switch self {
        case .neon:
            Palette(bg: 0x080609, bg2: 0x0D0A10, panel: 0x110D14, elevated: 0x17111C, input: 0x0A080D,
                    border: 0x302039, borderSubtle: 0x211829, borderActive: 0x8D35A5,
                    accent: 0xC52BD9, accent2: 0x792DAB, highlight: 0xE04BEF,
                    text: 0xE5DDE9, dim: 0xB9B2BD, muted: 0x77707D, auto: 0xA56BDB)
        case .graphite:
            Palette(bg: 0x09090A, bg2: 0x0E0E10, panel: 0x131315, elevated: 0x1A1A1D, input: 0x0B0B0C,
                    border: 0x2E2E33, borderSubtle: 0x1F1F23, borderActive: 0x6E6E77,
                    accent: 0xC9C9D0, accent2: 0x85858E, highlight: 0xE6E6EA,
                    text: 0xE2E2E5, dim: 0xA9A9B0, muted: 0x6C6C74, auto: 0x9C9CA6)
        case .matrix:
            Palette(bg: 0x020503, bg2: 0x030A05, panel: 0x05100A, elevated: 0x09170E, input: 0x020704,
                    border: 0x143A1F, borderSubtle: 0x0C2414, borderActive: 0x1F8A3F,
                    accent: 0x22CF5C, accent2: 0x15843A, highlight: 0x5CF58A,
                    text: 0xB9F2C9, dim: 0x7DBB90, muted: 0x4A7858, auto: 0x2BB257)
        }
    }

    /// Matrix uses monospaced text throughout.
    var fontDesign: Font.Design { self == .matrix ? .monospaced : .default }
}

enum Stage {
    private static func hex(_ v: UInt32) -> Color {
        Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
    private static var p: UITheme.Palette { UITheme.current.palette }
    // Surfaces
    static var bg: Color { hex(p.bg) }
    static var bg2: Color { hex(p.bg2) }
    static var panel: Color { hex(p.panel) }
    static var elevated: Color { hex(p.elevated) }
    static var input: Color { hex(p.input) }
    // Borders
    static var border: Color { hex(p.border) }
    static var borderSubtle: Color { hex(p.borderSubtle) }
    static var borderActive: Color { hex(p.borderActive) }
    // Accents
    static var accent: Color { hex(p.accent) }
    static var accent2: Color { hex(p.accent2) }
    static var highlight: Color { hex(p.highlight) }
    // Text
    static var text: Color { hex(p.text) }
    static var dim: Color { hex(p.dim) }
    static var muted: Color { hex(p.muted) }
    // Status: identical in every theme (meaning never changes); dimmed for night use.
    static let ok = hex(0x3DCC74)
    static let warn = hex(0xE8B23C)
    static let fail = hex(0xF04A55)
    static let info = hex(0x6FA6E8)
    static var auto: Color { hex(p.auto) }
    static let manual = hex(0xE8903A)

    /// Window background (AppKit), for the area behind SwiftUI during resizes.
    static var nsBackground: NSColor {
        let v = p.bg
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static func color(_ s: Severity) -> Color {
        switch s {
        case .ok: ok
        case .info: info
        case .warn: warn
        case .fail: fail
        }
    }
}

struct Panel<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        let radius: CGFloat = 10
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Capsule().fill(Stage.accent).frame(width: 3, height: 11)
                Text(title.uppercased()).font(.system(size: 11, weight: .bold, design: .monospaced)).tracking(1.5)
                    .foregroundStyle(Stage.muted)
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stage.panel, in: RoundedRectangle(cornerRadius: radius))
        .overlay(RoundedRectangle(cornerRadius: radius).stroke(Stage.borderSubtle, lineWidth: 1))
    }
}

/// Big toggle / action button.
struct BigButton: View {
    let title: String
    var subtitle: String? = nil
    var active = false
    var activeColor: Color = Stage.accent
    var enabled = true
    var minHeight: CGFloat = 52
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(title).font(.system(size: 16, weight: .bold))
                if let subtitle { Text(subtitle).font(.system(size: 11, weight: .semibold)).opacity(0.85) }
            }
            .frame(maxWidth: .infinity, minHeight: minHeight)
            // Active: tinted surface + coloured border and text + a faint glow (no large bright fill: dark booths).
            .foregroundStyle(active ? activeColor : Stage.text)
            .background(active ? activeColor.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .background(Stage.elevated, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(active ? activeColor : Stage.border, lineWidth: active ? 1.5 : 1))
            .shadow(color: active ? activeColor.opacity(0.35) : .clear, radius: 4)
            .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

struct LabeledSlider: View {
    let label: String
    let value: Double
    var enabled = true
    var tint: Color = Stage.accent
    var badge: (text: String, color: Color)? = nil
    let set: @MainActor (Double) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Stage.text)
                .frame(width: 110, alignment: .leading).lineLimit(1)
            Slider(value: Binding(get: { value }, set: { v in MainActor.assumeIsolated { set(v) } }), in: 0...1).tint(tint).disabled(!enabled)
            Text(String(format: "%3.0f", value * 100)).font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(Stage.dim).frame(width: 30)
            if let badge {
                Text(badge.text).font(.system(size: 10, weight: .heavy)).foregroundStyle(.black)
                    .padding(.horizontal, 4).padding(.vertical, 1).background(badge.color, in: Capsule())
            }
        }
        .opacity(enabled ? 1 : 0.4)
    }
}

struct AutoBadge: View {
    let manual: Bool
    var body: some View {
        Text(manual ? "MANUAL" : "AUTO").font(.system(size: 10, weight: .heavy)).foregroundStyle(.black)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(manual ? Stage.manual : Stage.auto, in: Capsule())
    }
}

struct LevelMeter: View {
    let level: Double   // 0–1
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Rectangle().fill(Stage.input)
                Rectangle().fill(level > 0.9 ? Stage.fail : level > 0.15 ? Stage.accent : Stage.warn)
                    .frame(width: g.size.width * min(max(level, 0), 1))
            }
        }
        .frame(height: 10)
        .clipShape(RoundedRectangle(cornerRadius: 2))
        .overlay(RoundedRectangle(cornerRadius: 2).stroke(Stage.borderSubtle, lineWidth: 1))
    }
}

/// Four (quantum) beat cells; the current one is lit, bar line in a stronger colour.
struct PhaseMeter: View {
    let beat: Double
    let quantum: Double
    let stale: Bool
    var body: some View {
        // No trapping conversions: non-finite input shows an empty meter.
        let qd = quantum.isFinite ? min(max(quantum.rounded(), 1), 16) : 4
        let q = Int(qd)
        let p = beat.isFinite ? beat.truncatingRemainder(dividingBy: qd) : -1
        let cur = p.isFinite && p >= -qd ? Int(min(max((p < 0 ? p + qd : p).rounded(.down), 0), qd - 1)) : -1
        HStack(spacing: 3) {
            ForEach(0..<q, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(stale ? Stage.borderSubtle : (i == cur ? (i == 0 ? Stage.highlight : Stage.accent2) : Stage.border))
                    .frame(width: 22, height: 14)
            }
        }
    }
}

/// Shows the engine's IOSurface preview without Metal in the UI (CALayer.contents = IOSurface). The surface
/// is acquired here, at the moment the layer is updated, so the displayed slot stays protected.
struct PreviewView: NSViewRepresentable {
    let tick: UInt64
    let acquire: @MainActor () -> IOSurface?

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        // Operator-only preview: linear-filtered and NOT held to output-pixel units (the audience output is).
        v.layer?.contentsGravity = .resizeAspect
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        guard let layer = v.layer, let s = acquire() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Same IOSurface object again (slot reuse): reset so Core Animation re-reads it.
        if (layer.contents as AnyObject?) === s { layer.contents = nil }
        layer.contents = s
        CATransaction.commit()
    }
}
