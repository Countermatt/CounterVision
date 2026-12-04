// Show-file I/O: load with migration + corrupt-file backup, debounced atomic auto-save on a background
// serial queue, synchronous flush at quit. Never throws to the caller and never shows a dialog: problems
// come back as `LoadOutcome` / `lastError` for the status bar.
import Foundation

enum LoadOutcome: Equatable, Sendable {
    case fresh
    case loaded
    case migrated(from: Int)
    /// The file could not be read; it was moved aside to `backup` and defaults are used.
    case corrupt(backup: String?)
    /// Written by a newer app version: copied aside to `backup`, defaults used. If the copy failed (`backup`
    /// nil) auto-save is off for this run, so the newer file is never overwritten (review U5).
    case newerVersion(Int, backup: String?)
}

final class ShowStore: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "vis.app.show-store", qos: .utility)
    private let debounce: TimeInterval
    // queue-owned
    private var pending: ShowFile?
    private var generation = 0
    private var _lastError: String?
    private var _savingDisabled = false
    private let lock = NSLock()   // only guards `_lastError` / `_savingDisabled` (UI, never the render path)

    /// Copies the show file aside (`backupBadFile(move: false)`); replaceable in tests to make the copy fail.
    private let copyItem: @Sendable (URL, URL) throws -> Void

    init(url: URL, debounce: TimeInterval = 1.0,
         copyItem: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        self.url = url
        self.debounce = debounce
        self.copyItem = copyItem
    }

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Visualiser", isDirectory: true).appendingPathComponent("show.json")
    }

    var lastError: String? { lock.lock(); defer { lock.unlock() }; return _lastError }
    private func setError(_ e: String?) { lock.lock(); _lastError = e; lock.unlock() }

    /// True when a newer-version show file could not be copied aside: nothing is written this run.
    var savingDisabled: Bool { lock.lock(); defer { lock.unlock() }; return _savingDisabled }

    // MARK: Load

    func load() -> (ShowFile, LoadOutcome) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return (ShowFile(), .fresh) }
        guard let data = try? Data(contentsOf: url) else { return (ShowFile(), .corrupt(backup: backupBadFile(tag: "unreadable"))) }
        do {
            let object = try JSONSerialization.jsonObject(with: data)
            let (json, from) = try ShowFileMigration.migrate(object)
            let migrated = try JSONSerialization.data(withJSONObject: json)
            let file = try JSONDecoder().decode(ShowFile.self, from: migrated)
            return (file, from == ShowFile.currentVersion ? .loaded : .migrated(from: from))
        } catch ShowFileMigration.Failure.newerVersion(let v) {
            let backup = backupBadFile(tag: "v\(v)", move: false)
            if backup == nil { lock.lock(); _savingDisabled = true; lock.unlock() }
            return (ShowFile(), .newerVersion(v, backup: backup))
        } catch {
            return (ShowFile(), .corrupt(backup: backupBadFile(tag: "corrupt")))
        }
    }

    /// Moves (or copies) the current file aside: `show.<tag>-<yyyyMMdd-HHmmss>.json`. Returns its path.
    private func backupBadFile(tag: String, move: Bool = true) -> String? {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        let name = "show.\(tag)-\(f.string(from: Date())).json"
        let dest = url.deletingLastPathComponent().appendingPathComponent(name)
        let fm = FileManager.default
        try? fm.removeItem(at: dest)
        do {
            if move { try fm.moveItem(at: url, to: dest) } else { try copyItem(url, dest) }
            return dest.path
        } catch {
            setError("Could not back up the show file: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Save

    static func encode(_ file: ShowFile) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(file)
    }

    /// Debounced save (any thread). The newest file wins.
    func scheduleSave(_ file: ShowFile) {
        queue.async { [self] in
            pending = file
            generation += 1
            let g = generation
            queue.asyncAfter(deadline: .now() + debounce) { [self] in
                guard g == generation else { return }
                writePending()
            }
        }
    }

    /// Writes any pending save now (blocks the caller briefly; used at quit and in tests).
    func flush() { queue.sync { writePending() } }

    /// Immediate synchronous save (quit path).
    func saveNow(_ file: ShowFile) {
        queue.sync {
            pending = file
            generation += 1
            writePending()
        }
    }

    private func writePending() {
        guard let file = pending else { return }
        pending = nil
        guard !savingDisabled else { return }   // never overwrite a newer file we could not copy (U5)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encode(file).write(to: url, options: .atomic)
            setError(nil)
        } catch {
            setError("Auto-save failed: \(error.localizedDescription)")
        }
    }
}
