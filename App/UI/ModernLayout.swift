// Operator window layout (2026-12-04): a navigation sidebar holding the live status (clock / audio / render),
// a main stage (preview + scenes, then palette / FX / slides) and an inspector column (Master pinned on top,
// then presets, auto-pilot, parameters, kick effects). The panels themselves are in OperatorView.swift.
import SwiftUI

struct ModernOperatorView: View {
    @ObservedObject var model: AppModel
    let currentTab: OperatorTab

    var body: some View {
        HStack(spacing: 0) {
            ModernSidebar(model: model, meters: model.meters, currentTab: currentTab)
                .frame(width: 272)
            Rectangle().fill(Stage.borderSubtle).frame(width: 1)
            VStack(spacing: 12) {
                ModernAlertsBanner(model: model)
                switch currentTab {
                case .perform: ModernPerformView(model: model)
                case .checklist: ChecklistView(model: model)
                case .setup: SetupView(model: model)
                }
                MessageLine(model: model)
            }
            .padding(14)
        }
    }
}

// MARK: - Sidebar

struct ModernSidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: Meters
    let currentTab: OperatorTab

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Brand
            VStack(alignment: .leading, spacing: 2) {
                Text("COUNTERVISION").font(.system(size: 17, weight: .heavy, design: .monospaced)).tracking(3)
                    .foregroundStyle(Stage.highlight).shadow(color: Stage.accent.opacity(0.4), radius: 3)
                Text(model.rig == .listening ? "LISTENING RIG" : "LIVE VISUALS · REKORDBOX")
                    .font(.system(size: 10, weight: .bold, design: .monospaced)).tracking(1.5).foregroundStyle(Stage.muted)
            }
            .padding(.top, 4)

            // Navigation
            VStack(spacing: 4) {
                ForEach(OperatorTab.allCases, id: \.self) { t in
                    ModernNavItem(tab: t, selected: currentTab == t, enabled: !model.showMode || t == .perform) { model.tab = t }
                }
            }

            // Live status: clock, audio, output
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ModernStatusCard(title: "Clock", icon: "metronome") { ClockStatusView(model: model, meters: meters) }
                    ModernStatusCard(title: "Audio", icon: "waveform") { AudioStatusView(model: model, meters: meters) }
                    ModernStatusCard(title: "Output", icon: "display") { RenderStatusView(model: model) }
                }
            }

            ShowModeButton(model: model).frame(maxWidth: .infinity)
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Stage.bg2)
    }
}

struct ModernNavItem: View {
    let tab: OperatorTab
    let selected: Bool
    let enabled: Bool
    let action: () -> Void

    private var icon: String {
        switch tab {
        case .perform: "play.circle"
        case .checklist: "checklist"
        case .setup: "slider.horizontal.3"
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold)).frame(width: 20)
                Text(tab.rawValue).font(.system(size: 13, weight: .bold)).tracking(1)
                Spacer()
                if selected { Capsule().fill(Stage.accent).frame(width: 3, height: 16) }
            }
            .padding(.horizontal, 12).frame(height: 38)
            .foregroundStyle(selected ? Stage.highlight : Stage.dim)
            .background(selected ? Stage.accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Stage.borderActive.opacity(0.7) : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

struct ModernStatusCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title.uppercased(), systemImage: icon)
                .font(.system(size: 10, weight: .bold, design: .monospaced)).tracking(1.5).foregroundStyle(Stage.muted)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stage.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Stage.borderSubtle, lineWidth: 1))
    }
}

/// OUTPUT STALLED / BLACKOUT, across the top of the main area so they are never scrolled away.
struct ModernAlertsBanner: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if model.status.stall || model.live.master.blackout {
            HStack(spacing: 10) {
                StatusAlertsView(model: model)
                Spacer()
            }
        }
    }
}

// MARK: - Perform

struct ModernPerformView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Stage: preview next to the scenes, then palette / FX / slides at full width.
            ScrollView {
                VStack(spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        PreviewPanel(model: model, meters: model.meters).frame(width: 370)
                        ScenePanel(model: model)
                    }
                    PalettePanel(model: model)
                    EffectsPanel(model: model)
                    SlidesPanel(model: model)
                }
            }
            // Inspector: Master pinned (blackout / freeze / panic / tap never scroll away), the rest scrolls.
            VStack(spacing: 12) {
                MasterPanel(model: model)
                ScrollView {
                    VStack(spacing: 12) {
                        PresetsPanel(model: model)
                        AutoPilotPanel(model: model)
                        ParamsPanel(model: model)
                        FaceOnKickPanel(model: model)
                        BouncingFacePanel(model: model)
                    }
                }
            }
            .frame(width: 380)
        }
    }
}
