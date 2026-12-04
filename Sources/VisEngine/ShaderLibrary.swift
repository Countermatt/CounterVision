import Foundation
import Metal
import Synchronization

public enum VisEngineError: Error, CustomStringConvertible, Sendable {
    case noDevice
    case resourcesNotFound(String)
    case shaderSourceMissing(String)
    case shaderCompile(name: String, message: String)
    case functionMissing(String)
    case pipeline(name: String, message: String)
    case allocation(String)
    case scenePrepare(name: String, message: String)

    public var description: String {
        switch self {
        case .noDevice: "No Metal device"
        case .resourcesNotFound(let s): "Shader resources not found (\(s))"
        case .shaderSourceMissing(let s): "Shader source missing: \(s)"
        case .shaderCompile(let n, let m): "Shader compile failed (\(n)): \(m)"
        case .functionMissing(let s): "Shader function missing: \(s)"
        case .pipeline(let n, let m): "Pipeline creation failed (\(n)): \(m)"
        case .allocation(let s): "GPU allocation failed: \(s)"
        case .scenePrepare(let n, let m): "Scene prepare failed (\(n)): \(m)"
        }
    }
}

/// Loads `.metal` sources shipped in the VisEngine resource bundle and compiles them **at load /
/// scene-prepare time only** (`device.makeLibrary(source:)`; there is no offline `metal` compiler
/// without Xcode). `VisCommon.metal` is prepended to every source.
///
/// Thread-safety: may be called from any non-render thread (prepare queue, tests). Compiled libraries
/// are cached by name behind a `Mutex`; the render thread never calls into this type.
public final class ShaderLibrary: Sendable {
    public let device: MTLDevice
    public let directory: URL
    private let commonHeader: String
    private let cache = Mutex<[String: MTLLibrary]>([:])

    /// - Parameter directory: folder holding the `.metal` sources. `nil` = locate the bundled `Shaders`
    ///   folder (never uses `Bundle.module`, whose accessor calls `fatalError` when the bundle is missing).
    public init(device: MTLDevice, directory: URL? = nil) throws {
        self.device = device
        guard let dir = directory ?? ShaderLibrary.locateBundledShaders() else {
            throw VisEngineError.resourcesNotFound("Visualiser_VisEngine.bundle/Shaders; copy the bundle into the app's Contents/Resources")
        }
        self.directory = dir
        let headerURL = dir.appendingPathComponent("VisCommon.metal")
        guard let header = try? String(contentsOf: headerURL, encoding: .utf8) else {
            throw VisEngineError.shaderSourceMissing(headerURL.path)
        }
        commonHeader = header
    }

    /// Candidate locations of the SwiftPM resource bundle (app bundle, framework, CLI tool, `swift test`).
    static func locateBundledShaders() -> URL? {
        let bundleName = "Visualiser_VisEngine.bundle"
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["VIS_ENGINE_SHADER_DIR"] {
            candidates.append(URL(fileURLWithPath: env))
        }
        let roots: [URL?] = [
            Bundle.main.resourceURL,
            Bundle(for: BundleToken.self).resourceURL,
            Bundle.main.bundleURL,
            Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent(),  // sibling of a .xctest
            Bundle.main.bundleURL.deletingLastPathComponent(),
            Bundle.main.executableURL?.deletingLastPathComponent(),
        ]
        for root in roots.compactMap({ $0 }) {
            let url = root.appendingPathComponent(bundleName)
            if let b = Bundle(url: url), let res = b.resourceURL {
                candidates.append(res.appendingPathComponent("Shaders"))
            }
        }
        let fm = FileManager.default
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("VisCommon.metal").path) }
    }

    public static var compileOptions: MTLCompileOptions { compileOptions(mathMode: .fast) }

    /// `.fast` for content; the engine's own library (flash limiter, final pass) uses `.safe` so that
    /// `isnan`/`isinf` are honoured and NaN can never slip past the limiter.
    public static func compileOptions(mathMode: MTLMathMode) -> MTLCompileOptions {
        let o = MTLCompileOptions()
        o.languageVersion = .version3_1
        o.mathMode = mathMode
        return o
    }

    /// Compiles `<directory>/<name>` (e.g. "Kaleido.metal") with the common header. Cached per math mode.
    public func library(resource name: String, mathMode: MTLMathMode = .fast) throws -> MTLLibrary {
        let key = "\(name)#\(mathMode.rawValue)"
        if let lib = cache.withLock({ $0[key] }) { return lib }
        let url = directory.appendingPathComponent(name)
        guard let src = try? String(contentsOf: url, encoding: .utf8) else {
            throw VisEngineError.shaderSourceMissing(url.path)
        }
        let lib = try library(source: src, name: name, mathMode: mathMode)
        cache.withLock { $0[key] = lib }
        return lib
    }

    /// Resolves `#include "File.metal"` lines (quoted form only; files from `directory`), recursively and
    /// at most once per file, keeping `#line` markers so compile errors point at the right file/line.
    /// `VisCommon.metal` is always prepended and is skipped if included. Angle-bracket includes
    /// (`<metal_stdlib>`) are left to the compiler.
    public func resolveIncludes(_ source: String, name: String = "inline") throws -> String {
        var seen: Set<String> = ["VisCommon.metal"]
        return try resolve(source, name: name, seen: &seen, depth: 0)
    }

    private func resolve(_ source: String, name: String, seen: inout Set<String>, depth: Int) throws -> String {
        guard depth < 16 else { throw VisEngineError.shaderCompile(name: name, message: "#include nesting too deep") }
        guard source.contains("#include \"") else { return source }
        var out: [String] = []
        var lineNo = 0
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            lineNo += 1
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("#include \""), let open = t.firstIndex(of: "\"") else { out.append(String(line)); continue }
            let rest = t[t.index(after: open)...]
            guard let close = rest.firstIndex(of: "\"") else { out.append(String(line)); continue }
            let file = String(rest[..<close])
            if seen.contains(file) { out.append("// (already included) \(file)"); continue }
            seen.insert(file)
            let url = directory.appendingPathComponent(file)
            guard let inc = try? String(contentsOf: url, encoding: .utf8) else { throw VisEngineError.shaderSourceMissing(url.path) }
            out.append("#line 1 \"\(file)\"")
            out.append(try resolve(inc, name: file, seen: &seen, depth: depth + 1))
            out.append("#line \(lineNo + 1) \"\(name)\"")
        }
        return out.joined(separator: "\n")
    }

    /// Compiles an in-memory source with the common header (not cached). `#include "X.metal"` is resolved.
    public func library(source: String, name: String = "inline", mathMode: MTLMathMode = .fast) throws -> MTLLibrary {
        let resolved = try resolveIncludes(source, name: name)
        do {
            return try device.makeLibrary(source: commonHeader + "\n#line 1 \"\(name)\"\n" + resolved,
                                          options: Self.compileOptions(mathMode: mathMode))
        } catch {
            throw VisEngineError.shaderCompile(name: name, message: "\(error)")
        }
    }

    /// Fullscreen-triangle render pipeline (`vis_fullscreen_vertex` + `fragment`).
    public func fullscreenPipeline(library: MTLLibrary, fragment: String, pixelFormat: MTLPixelFormat,
                                   label: String? = nil,
                                   configure: ((MTLRenderPipelineColorAttachmentDescriptor) -> Void)? = nil) throws
        -> MTLRenderPipelineState {
        guard let vf = library.makeFunction(name: "vis_fullscreen_vertex") else {
            throw VisEngineError.functionMissing("vis_fullscreen_vertex")
        }
        guard let ff = library.makeFunction(name: fragment) else { throw VisEngineError.functionMissing(fragment) }
        let d = MTLRenderPipelineDescriptor()
        d.label = label ?? fragment
        d.vertexFunction = vf
        d.fragmentFunction = ff
        d.colorAttachments[0].pixelFormat = pixelFormat
        configure?(d.colorAttachments[0])
        do { return try device.makeRenderPipelineState(descriptor: d) } catch {
            throw VisEngineError.pipeline(name: fragment, message: "\(error)")
        }
    }

    public func computePipeline(library: MTLLibrary, function: String) throws -> MTLComputePipelineState {
        guard let f = library.makeFunction(name: function) else { throw VisEngineError.functionMissing(function) }
        do { return try device.makeComputePipelineState(function: f) } catch {
            throw VisEngineError.pipeline(name: function, message: "\(error)")
        }
    }
}

private final class BundleToken {}
