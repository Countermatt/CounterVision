import Foundation
import QuartzCore

/// Tiny helpers shared by the M0 spikes. Not engine code.
public enum Args {
    public static func value(_ name: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }
    public static func double(_ name: String, _ def: Double) -> Double { value(name).flatMap(Double.init) ?? def }
    public static func int(_ name: String, _ def: Int) -> Int { value(name).flatMap(Int.init) ?? def }
    public static func flag(_ name: String) -> Bool { CommandLine.arguments.contains(name) }
}

/// Collects samples (e.g. frame intervals in ms) and reports percentiles.
public final class Stats {
    public private(set) var samples: [Double] = []
    public init(capacity: Int = 100_000) { samples.reserveCapacity(capacity) }
    public func add(_ v: Double) { samples.append(v) }
    public var count: Int { samples.count }
    public func percentile(_ p: Double) -> Double {
        guard !samples.isEmpty else { return .nan }
        let s = samples.sorted()
        return s[min(s.count - 1, Int((p / 100) * Double(s.count - 1)))]
    }
    public var max: Double { samples.max() ?? .nan }
    public var mean: Double { samples.isEmpty ? .nan : samples.reduce(0, +) / Double(samples.count) }
    public func summary(unit: String = "ms") -> String {
        String(format: "n=%d  p50=%.2f%@  p99=%.2f%@  max=%.2f%@", count,
               percentile(50), unit, percentile(99), unit, max, unit)
    }
}

public func now() -> Double { CACurrentMediaTime() }

public func verdict(_ pass: Bool, _ label: String) {
    print(pass ? "✅ PASS  \(label)" : "❌ FAIL  \(label)")
}

/// Prints to stdout immediately (spikes are often piped).
public func say(_ s: String) {
    print(s)
    fflush(stdout)
}
