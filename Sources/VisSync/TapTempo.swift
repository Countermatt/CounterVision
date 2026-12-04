import VisCore

/// Tap tempo (L5). Value type, no allocation. Lives inside `ClockArbiter` (render thread); taps arrive as
/// `ClockCommand.tap(hostTime:)` with the timestamp of the actual tap.
///
/// - Tempo = average interval over the current run of taps (end points, robust to one late tap in the middle).
/// - A gap longer than `resetAfterSeconds` starts a new run; a tap that is > 40 % off the running interval
///   restarts the run from the previous tap (so a changed tempo is picked up immediately).
/// - Every tap re-anchors the beat phase, so a single tap after a run = "this is the beat" with the old tempo.
public struct TapTempo: Sendable, Equatable, BitwiseCopyable {
    public var resetAfterSeconds: Double = 2.0
    public var outlierRatio: Double = 0.4
    public private(set) var runCount = 0
    private var first: UInt64 = 0
    private var last: UInt64 = 0
    /// nil until two taps in one run.
    public private(set) var bpm: Double? = nil
    /// Host time of the most recent tap (a beat), 0 = never tapped.
    public var anchorHostTime: UInt64 { last }

    public init() {}

    public mutating func reset() { self = TapTempo() }

    public mutating func tap(at host: UInt64) {
        guard runCount > 0, host > last, HostTime.delta(host, last) <= resetAfterSeconds else {
            first = host; last = host; runCount = 1
            return
        }
        let interval = HostTime.delta(host, last)
        if runCount >= 2 {
            let avg = HostTime.delta(last, first) / Double(runCount - 1)
            if avg > 0, abs(interval / avg - 1) > outlierRatio {
                first = last; runCount = 1
            }
        }
        last = host
        runCount += 1
        let span = HostTime.delta(last, first)
        if span > 0 {
            bpm = min(300, max(40, 60 * Double(runCount - 1) / span))
        }
    }
}
