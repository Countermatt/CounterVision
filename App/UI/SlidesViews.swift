// Slides (beat-cut video/image decks): perform panel + deck management (setup).
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SlidesPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let sl = model.live.slides
        Panel(title: "Slides") {
            HStack {
                AutoBadge(manual: !model.isAuto(.slides))
                BigButton(title: sl.enabled ? "SLIDES ON" : "SLIDES OFF", active: sl.enabled, activeColor: Stage.accent,
                          enabled: !model.showMode && !model.decks.isEmpty, minHeight: 36) { model.setSlidesEnabled(!sl.enabled) }
                    .frame(width: 160)
                if model.slideMisses > 0 { Text("cut misses \(model.slideMisses)").font(.caption).foregroundStyle(Stage.warn) }
                Spacer()
            }
            if model.decks.isEmpty {
                Text("No slide decks yet — add a folder of 1–5 s clips / images in SETUP.").font(.system(size: 12)).foregroundStyle(Stage.dim)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                    ForEach(model.decks, id: \.path) { d in
                        let st = model.deckStatus[d.path]
                        BigButton(title: d.name, subtitle: st.map { $0.loading ? "loading…" : $0.error != nil ? "error" : "\($0.items) slides" },
                                  active: sl.deck == d.path, activeColor: Stage.accent2,
                                  enabled: !model.showMode && st?.items ?? 0 > 0, minHeight: 44) { model.selectDeck(d.path) }
                    }
                }
                HStack(spacing: 6) {
                    ForEach(SlideCut.allCases, id: \.self) { c in
                        BigButton(title: c.title, active: sl.cut == c, activeColor: Stage.accent, enabled: !model.showMode, minHeight: 32) {
                            model.setSlideCut(c)
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text("Mix").font(.system(size: 12, weight: .bold)).foregroundStyle(Stage.dim)
                    ForEach(SlideMix.allCases, id: \.self) { m in
                        BigButton(title: m.title, active: sl.mix == m, activeColor: Stage.accent, enabled: !model.showMode, minHeight: 30) {
                            model.setSlideMix(m)
                        }
                    }
                }
            }
        }
    }
}

struct DecksSetupPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Panel(title: "Slide decks (folders of video clips / images)") {
            Text("Drop folders here or use Add. Tip: short (1–5 s) H.264/HEVC/ProRes 1080p clips cut fastest.")
                .font(.system(size: 12)).foregroundStyle(Stage.dim)
            Button("Add folder…") {
                let p = NSOpenPanel()
                p.canChooseDirectories = true
                p.canChooseFiles = false
                p.allowsMultipleSelection = true
                p.prompt = "Add deck"
                if p.runModal() == .OK { for u in p.urls { model.addDeck(folder: u) } }
            }
            .disabled(model.showMode)
            ForEach(model.decks, id: \.path) { d in
                let st = model.deckStatus[d.path]
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(d.name).font(.system(size: 14, weight: .bold))
                        if let st {
                            if st.loading { Text("loading…").foregroundStyle(Stage.dim) }
                            else if let e = st.error { Text(e).foregroundStyle(Stage.fail).lineLimit(2) }
                            else { Text("\(st.items) slides (\(st.videos) videos)").foregroundStyle(Stage.ok) }
                        }
                        Spacer()
                        Button("Remove") { model.removeDeck(d) }.disabled(model.showMode)
                    }
                    ForEach(st?.skipped ?? [], id: \.self) { s in
                        Text("skipped: \(s)").font(.system(size: 11)).foregroundStyle(Stage.warn)
                    }
                }
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.hasDirectoryPath else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { model.addDeck(folder: url) } }
                }
            }
            return true
        }
    }
}

/// Face on Kick: the folder of face cut-outs (PNG with transparency works best) the effect pops on kicks.
struct FacePhotosSetupPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Panel(title: "Face on Kick photos") {
            Text("A folder of face photos (transparent PNG cut-outs look best). Turn on the \"Face on Kick\" effect to use them.")
                .font(.system(size: 12)).foregroundStyle(Stage.dim)
            HStack {
                Button("Choose folder…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true
                    p.canChooseFiles = false
                    p.allowsMultipleSelection = false
                    p.prompt = "Use folder"
                    if p.runModal() == .OK, let u = p.url { model.setFacePhotoFolder(u) }
                }
                .disabled(model.showMode)
                if model.facePhotoFolder != nil {
                    Button("Reload") { model.setFacePhotoFolder(model.facePhotoFolder.map { URL(fileURLWithPath: $0) }) }
                        .disabled(model.showMode)
                    Button("Clear") { model.setFacePhotoFolder(nil) }.disabled(model.showMode)
                }
            }
            if let path = model.facePhotoFolder {
                HStack {
                    Text((path as NSString).lastPathComponent).font(.system(size: 14, weight: .bold))
                    if let st = model.facePhotoStatus {
                        if st.loading { Text("loading…").foregroundStyle(Stage.dim) }
                        else if st.count == 0 { Text("no photos loaded").foregroundStyle(Stage.warn) }
                        else { Text("\(st.count) photos").foregroundStyle(Stage.ok) }
                    }
                }
                ForEach(model.facePhotoStatus?.skipped ?? [], id: \.self) { s in
                    Text("skipped: \(s)").font(.system(size: 11)).foregroundStyle(Stage.warn)
                }
            } else {
                Text("No folder chosen: Face on Kick shows nothing.").foregroundStyle(Stage.dim)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            for p in providers.prefix(1) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.hasDirectoryPath else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { model.setFacePhotoFolder(url) } }
                }
            }
            return true
        }
    }
}
