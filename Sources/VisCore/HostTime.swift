import Darwin

/// Host time helpers. All scheduling in the app uses `mach_absolute_time` ticks ("host time").
/// Ableton Link on macOS uses the same clock, expressed in microseconds.
public enum HostTime {
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    @inline(__always) public static func now() -> UInt64 { mach_absolute_time() }

    @inline(__always) public static func seconds(_ host: UInt64) -> Double {
        Double(host) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    /// Saturates: negative / NaN → 0, +inf or beyond the UInt64 range → `UInt64.max` (never traps).
    @inline(__always) public static func host(seconds: Double) -> UInt64 {
        let t = max(0, seconds) * 1e9 * Double(timebase.denom) / Double(timebase.numer)
        guard t == t else { return 0 }
        return t < 18_446_744_073_709_551_616.0 ? UInt64(t) : .max
    }

    /// Signed difference `a - b` in seconds.
    @inline(__always) public static func delta(_ a: UInt64, _ b: UInt64) -> Double {
        a >= b ? seconds(a - b) : -seconds(b - a)
    }

    /// Host time → Link clock microseconds (same underlying clock on macOS).
    @inline(__always) public static func micros(_ host: UInt64) -> Int64 { Int64(seconds(host) * 1e6) }
    @inline(__always) public static func host(micros: Int64) -> UInt64 { host(seconds: Double(micros) / 1e6) }
}
