import VisCore

// rkbx_link (https://github.com/grufkork/rkbx_link, unofficial; reads rekordbox's process memory) as an OPTIONAL
// clock source in the rekordbox profile (user decision 2026-11-26). Never a dependency: without it (not installed,
// not running, wrong rekordbox version) the clock behaves exactly as before (audio → tap → internal).
//
// What rkbx_link sends (OSC over UDP, one message per datagram, from 127.0.0.1:4450 to 127.0.0.1:4460 by default;
// read from its src/outputmodules/osc.rs and src/beatkeeper.rs, 2026-11-26):
//   /master/beat/subdiv/<P>  float  (beat mod P) / P, P from `osc.msg.master/beat/subdiv` (default "4"). The beat
//                                   is rekordbox's grid position, (gridBeatNumber + 3) % 4 + fraction, so with P = 4
//                                   the value is the BAR phase (0 = downbeat of rekordbox's grid). Sent only when the
//                                   beat changed (nothing while paused, nothing for a track without a beatgrid), at
//                                   keeper.update_rate / osc.send_every_nth (120 / 2 = 60 Hz by default).
//   /master/bpm/current      float  master deck's current (pitched) BPM. Sent ONLY ON CHANGE.
//   /master/bpm/original     float  grid BPM. Only on change.
//   /master/track/title      string sent when the master deck or its track changes (and once at start).
//   /<i>/beat/subdiv/<P>, /<i>/bpm/current  per deck (i = 0-based deck index in its current source), only if enabled
//                                   with `osc.msg.n/beat/subdiv`. Optional: used only to tell which deck is master.
// No play-state or master-index message exists; "playing" = beat packets keep arriving.

/// Receiver state for the UI.
public enum RkbxReceiverStatus: UInt8, Sendable, Equatable, BitwiseCopyable {
    /// Not started (other profile, or never enabled).
    case off
    /// Socket bound, no rkbx_link packet seen for > 1 s (not running, rekordbox not playing, paused).
    case listening
    /// Packets arriving.
    case receiving
    /// The port could not be bound (another app uses it). Retried every second.
    case bindFailed
}

/// What the receiver thread publishes (TripleBuffer, single reader: the render thread). Plain value type, recorded
/// by `ClockRecorder`. All host times are `mach_absolute_time` at packet arrival.
public struct RkbxSnapshot: Sendable, Equatable, BitwiseCopyable {
    public var status: RkbxReceiverStatus = .off
    /// Bound UDP port (0 = none).
    public var port: UInt16 = 0
    /// Filtered rkbx timeline: continuous beat `anchorBeat` at `anchorHostTime`, advancing at `bpm`.
    /// `anchorBeat` mod `period` is rekordbox's grid position (the bar position when `period` == 4).
    /// `anchorHostTime` == 0: no timeline (no beat packet since the last reset).
    public var anchorHostTime: UInt64 = 0
    public var anchorBeat: Double = 0
    /// Subdivision period the timeline uses: 1, 2 or 4 beats (0 = none yet). 4 = bar-aligned.
    public var period: Double = 0
    /// Tempo the beat positions actually advance at (least-squares slope over ~1 s); before that is known, the
    /// reported BPM. 0 = unknown.
    public var bpm: Double = 0
    /// `/master/bpm/current` as received (0 = not received since the receiver started: it is only sent on change).
    public var reportedBPM: Double = 0
    /// `/master/bpm/original` (0 = not received).
    public var originalBPM: Double = 0
    /// Reported BPM and measured slope disagree (> 3 % for > 1.5 s of fitted data): garbage (version mismatch) or a
    /// sample-rate mismatch inside rkbx_link. The clock treats rkbx as unhealthy while set. LATCHED (review S1): a
    /// pause, hot cue / beat jump or reported-BPM step does not clear it; only a master deck / track change, a
    /// receiver restart, or fits that agree with the reported BPM for `RkbxTimeline.mismatchClearSeconds` do.
    public var bpmMismatch: Bool = false
    /// Arrival of the latest valid rkbx packet of any kind (0 = none).
    public var lastPacketHostTime: UInt64 = 0
    public var beatPackets: UInt32 = 0
    /// Valid packets per second (1 s windows).
    public var packetRateHz: Double = 0
    /// Master deck index as in rkbx_link's per-deck addresses (0-based), −1 = unknown (per-deck messages off).
    public var masterDeck: Int8 = -1
    /// Increments when the master deck or the master track changes (title message, or inferred deck change).
    public var masterChanges: UInt32 = 0
    /// Increments on a beat-position jump (> 0.15 beat off the timeline: seek, beat jump, unsynced master switch,
    /// garbage). The timeline re-anchors there.
    public var discontinuities: UInt32 = 0
    /// Packets on rkbx addresses that were malformed, non-finite or out of range (ignored).
    public var rejectedPackets: UInt32 = 0
    public init() {}

    /// rkbx beat at host time `t` (extrapolated from the anchor). NaN if there is no timeline.
    @inline(__always) public func beat(at t: UInt64) -> Double {
        guard anchorHostTime != 0, bpm > 0 else { return .nan }
        return anchorBeat + HostTime.delta(t, anchorHostTime) * bpm / 60
    }
}

/// Anything that returns the newest rkbx snapshot. `RkbxReceiver` in the app, a fake in tests. Called on the
/// render thread (single reader): must not block or allocate.
public protocol RkbxSource: AnyObject {
    func latestSnapshot() -> RkbxSnapshot
}

// MARK: - OSC parsing (allocation-free)

/// First argument of an OSC message.
public enum OSCArgument: Sendable, Equatable {
    case none
    case float(Float)
    case int(Int32)
    case double(Double)
    /// A string argument (contents not decoded; only its presence matters here).
    case string
    case other
}

// RT-SAFE (no allocation, no locks; bounds-checked)
/// Minimal OSC 1.0 reader: messages and bundles (nested up to 4 deep). Reads only the address and the first
/// argument. Malformed input is skipped, never trapped on.
public enum OSCReader {
    /// Calls `body(address, firstArgument)` for each well-formed message in `packet`.
    /// Returns false if the packet (or a bundle element) was malformed.
    @discardableResult
    public static func parse(_ packet: UnsafeRawBufferPointer,
                             _ body: (UnsafeRawBufferPointer, OSCArgument) -> Void) -> Bool {
        parse(packet, depth: 0, body)
    }

    private static func parse(_ p: UnsafeRawBufferPointer, depth: Int,
                              _ body: (UnsafeRawBufferPointer, OSCArgument) -> Void) -> Bool {
        guard p.count >= 4, p.count % 4 == 0 else { return false }
        if p[0] == UInt8(ascii: "#") {
            guard depth < 4, p.count >= 16, isBundleTag(p) else { return false }
            var off = 16  // "#bundle\0" + 8-byte time tag
            var ok = true
            while off + 4 <= p.count {
                let n = Int(readU32(p, off)); off += 4
                guard n > 0, n % 4 == 0, n <= p.count - off else { return false }
                let sub = UnsafeRawBufferPointer(rebasing: p[off..<(off + n)])
                ok = parse(sub, depth: depth + 1, body) && ok
                off += n
            }
            return ok && off == p.count
        }
        guard p[0] == UInt8(ascii: "/"), let addrEnd = stringEnd(p, from: 0) else { return false }
        let address = UnsafeRawBufferPointer(rebasing: p[0..<cstrLen(p, from: 0)])
        var arg = OSCArgument.none
        let tagStart = addrEnd
        if tagStart < p.count {
            guard p[tagStart] == UInt8(ascii: ","), let tagEnd = stringEnd(p, from: tagStart) else { return false }
            let argOff = tagEnd
            if tagStart + 1 < p.count, p[tagStart + 1] != 0 {
                switch p[tagStart + 1] {
                case UInt8(ascii: "f"):
                    guard argOff + 4 <= p.count else { return false }
                    arg = .float(Float(bitPattern: readU32(p, argOff)))
                case UInt8(ascii: "i"):
                    guard argOff + 4 <= p.count else { return false }
                    arg = .int(Int32(bitPattern: readU32(p, argOff)))
                case UInt8(ascii: "d"):
                    guard argOff + 8 <= p.count else { return false }
                    let hi = UInt64(readU32(p, argOff)), lo = UInt64(readU32(p, argOff + 4))
                    arg = .double(Double(bitPattern: hi << 32 | lo))
                case UInt8(ascii: "s"):
                    guard argOff < p.count, stringEnd(p, from: argOff) != nil else { return false }
                    arg = .string
                default:
                    arg = .other
                }
            }
        }
        body(address, arg)
        return true
    }

    @inline(__always) private static func isBundleTag(_ p: UnsafeRawBufferPointer) -> Bool {
        let tag: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (35, 98, 117, 110, 100, 108, 101, 0)  // "#bundle\0"
        return p[0] == tag.0 && p[1] == tag.1 && p[2] == tag.2 && p[3] == tag.3
            && p[4] == tag.4 && p[5] == tag.5 && p[6] == tag.6 && p[7] == tag.7
    }

    @inline(__always) private static func readU32(_ p: UnsafeRawBufferPointer, _ off: Int) -> UInt32 {
        UInt32(p[off]) << 24 | UInt32(p[off + 1]) << 16 | UInt32(p[off + 2]) << 8 | UInt32(p[off + 3])
    }

    /// Length of the NUL-terminated string at `from` (without the NUL), or up to the end.
    @inline(__always) private static func cstrLen(_ p: UnsafeRawBufferPointer, from: Int) -> Int {
        var i = from
        while i < p.count, p[i] != 0 { i += 1 }
        return i - from
    }

    /// Offset after the 4-byte-padded OSC string at `from`, or nil if it is not NUL-terminated in bounds.
    @inline(__always) private static func stringEnd(_ p: UnsafeRawBufferPointer, from: Int) -> Int? {
        var i = from
        while i < p.count, p[i] != 0 { i += 1 }
        guard i < p.count else { return nil }
        let end = (i + 4) & ~3
        return end <= p.count ? end : nil
    }
}

// MARK: - rkbx message decoding + timeline filter (receiver thread)

/// One decoded rkbx message.
public enum RkbxMessage: Sendable, Equatable {
    /// `/master/beat/subdiv/<period>` value 0–1 (deck −1) or `/<deck>/beat/subdiv/<period>`.
    case beat(deck: Int8, period: Double, value: Float)
    /// `/master/bpm/current` (deck −1) or `/<deck>/bpm/current`.
    case bpm(deck: Int8, value: Float)
    case originalBPM(value: Float)
    /// `/master/track/title`.
    case masterTitle
    /// An rkbx address with an unusable argument (wrong type, NaN, out of range).
    case rejected
    /// Not an address this decoder handles.
    case ignored
}

public enum RkbxDecoder {
    // RT-SAFE (no allocation)
    public static func decode(address a: UnsafeRawBufferPointer, argument: OSCArgument) -> RkbxMessage {
        var off = 0
        let deck: Int8
        if match(a, &off, "/master/") {
            deck = -1
        } else if a.count >= 3, a[0] == UInt8(ascii: "/"), a[1] >= UInt8(ascii: "0"), a[1] <= UInt8(ascii: "9"),
                  a[2] == UInt8(ascii: "/") {
            deck = Int8(a[1] - UInt8(ascii: "0")); off = 3
        } else {
            return .ignored
        }
        var o = off
        if match(a, &o, "beat/subdiv/") {
            guard let period = parseNumber(a, from: o) else { return .rejected }
            guard period == 1 || period == 2 || period == 4 else { return .ignored }  // other periods: not used
            guard case .float(let v) = argument, v.isFinite, v >= -0.001, v <= 1.001 else { return .rejected }
            return .beat(deck: deck, period: period, value: min(max(v, 0), 1))
        }
        o = off
        if match(a, &o, "bpm/current"), o == a.count {
            guard case .float(let v) = argument, v.isFinite, v > 0, v < 1000 else { return .rejected }
            return .bpm(deck: deck, value: v)
        }
        o = off
        if deck == -1, match(a, &o, "bpm/original"), o == a.count {
            guard case .float(let v) = argument, v.isFinite, v > 0, v < 1000 else { return .rejected }
            return .originalBPM(value: v)
        }
        o = off
        if deck == -1, match(a, &o, "track/title"), o == a.count {
            return argument == .string ? .masterTitle : .rejected
        }
        return .ignored
    }

    @inline(__always) static func match(_ a: UnsafeRawBufferPointer, _ off: inout Int, _ lit: StaticString) -> Bool {
        let n = lit.utf8CodeUnitCount
        guard a.count - off >= n else { return false }
        let p = lit.utf8Start
        for i in 0..<n where a[off + i] != p[i] { return false }
        off += n
        return true
    }

    /// Parses `digits[.digits]` filling the rest of the address (Rust prints 4.0_f32 as "4", 0.25 as "0.25").
    static func parseNumber(_ a: UnsafeRawBufferPointer, from: Int) -> Double? {
        guard from < a.count, a.count - from <= 12 else { return nil }
        var v = 0.0, scale = 0.0, digits = 0
        for i in from..<a.count {
            let c = a[i]
            if c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9") {
                let d = Double(c - UInt8(ascii: "0"))
                if scale == 0 { v = v * 10 + d } else { v += d * scale; scale /= 10 }
                digits += 1
            } else if c == UInt8(ascii: "."), scale == 0 {
                scale = 0.1
            } else {
                return nil
            }
        }
        return digits > 0 ? v : nil
    }
}

/// Receiver-side state: turns rkbx messages into a smoothed timeline. Owned by the receiver thread (value type,
/// also used directly by tests). No allocation per packet: the sample ring is allocated once.
///
/// - Beat positions arrive as `(beat mod P) / P`; they are unwrapped into a continuous beat next to the timeline's
///   prediction, so the continuous beat ≡ rekordbox's grid position (mod P).
/// - Tempo = least-squares slope over the last ~1 s of samples (rekordbox's sample position moves in audio-buffer
///   steps, so single packets jitter by several ms; the fit averages that out). The reported BPM is only sent on
///   change, so it may never arrive: it is a cross-check, and the tempo until the slope is known.
/// - A sample more than 0.15 beat off the prediction is a discontinuity: re-anchor there (counted).
/// - No beat for 0.5 s (pause) restarts the fit without counting a discontinuity.
public struct RkbxTimeline: Sendable {
    public static let ringCapacity = 128
    public var fitWindowSeconds = 1.0
    public var discontinuityBeats = 0.15
    public var gapSeconds = 0.5
    public var mismatchRatio = 0.03
    public var mismatchHoldSeconds = 1.5
    /// Agreeing fitted time (each fit over ≥ 0.4 s / 12 samples) that clears a latched mismatch (review S1). Short:
    /// a constant-rate fault (wrong offsets / sample rate) never agrees at all, while a fast real fader throw that
    /// latched because the 1 s fit lagged must not keep rkbx out for long once the tempo is steady.
    public var mismatchClearSeconds = 0.5

    public private(set) var snapshot = RkbxSnapshot()

    // Fit ring: (seconds relative to `fitOrigin`, continuous beat)
    private var ts = RingStorage()
    private var fitOrigin: UInt64 = 0
    private var lastSampleT: UInt64 = 0
    private var lastBeat = 0.0           // continuous, latest raw sample
    private var slopeBPM = 0.0
    // Mismatch latch (review S1). Both timers accumulate FITTED time (sum of capped steps between consecutive fit
    // checks), so a long pause between two fits doesn't count as evidence either way.
    /// Disagreeing fitted time before latching. Survives pauses and hot cues (same track, same rate: cues more often
    /// than the hold must not keep a broken rkbx_link from ever latching); reset by an agreeing fit, a master
    /// change, or a reported-BPM step > 2 % (the reference itself changed).
    private var mismatchSeconds = 0.0
    /// Agreeing fitted time while latched; `mismatchClearSeconds` of it clears the latch (e.g. after a fast real
    /// fader ramp the 1 s fit lagged behind). Reset by any disagreeing fit and by every fit restart.
    private var agreeSeconds = 0.0
    private var lastCheckT: UInt64 = 0
    /// Max fitted time one check may add (packets are ~60 Hz; caps a pause or a gap in the stream).
    private static let maxCheckStep = 0.1
    // Rate window
    private var rateWindowStart: UInt64 = 0
    private var rateCount = 0
    // Master-deck inference: the message just before a master beat message.
    private var prevDeckBeat: (deck: Int8, period: Double, bits: UInt32) = (-1, 0, 0)
    private var masterCandidate: Int8 = -1
    private var masterCandidateCount = 0
    public var masterConfirmPackets = 10

    public init() {}

    /// Fixed-capacity sample ring, allocated once in `init` (the receiver thread owns the only copy, so writes are
    /// in place: no allocation per packet). Indices are always taken mod `ringCapacity`.
    struct RingStorage: Sendable {
        var t = [Double](repeating: 0, count: RkbxTimeline.ringCapacity)
        var b = [Double](repeating: 0, count: RkbxTimeline.ringCapacity)
        var count = 0
        var head = 0
    }

    public mutating func setStatus(_ s: RkbxReceiverStatus, port: UInt16) { snapshot.status = s; snapshot.port = port }

    /// Feeds one decoded message received at host time `h`.
    public mutating func handle(_ m: RkbxMessage, at h: UInt64) {
        switch m {
        case .ignored: return
        case .rejected: snapshot.rejectedPackets &+= 1; return
        default: break
        }
        countPacket(at: h)
        snapshot.lastPacketHostTime = h
        snapshot.status = .receiving
        switch m {
        case .beat(let deck, let period, let value):
            if deck >= 0 {
                prevDeckBeat = (deck, period, value.bitPattern)
                return
            }
            // Master inference needs the same deck on `masterConfirmPackets` consecutive master packets: two decks
            // can send bit-identical values by chance (synced decks), which must not count as a master change.
            if prevDeckBeat.deck >= 0, prevDeckBeat.period == period, prevDeckBeat.bits == value.bitPattern {
                if prevDeckBeat.deck == masterCandidate { masterCandidateCount += 1 } else { masterCandidate = prevDeckBeat.deck; masterCandidateCount = 1 }
                if masterCandidateCount >= masterConfirmPackets, snapshot.masterDeck != masterCandidate {
                    if snapshot.masterDeck >= 0 { masterChanged() }
                    snapshot.masterDeck = masterCandidate
                }
            }
            prevDeckBeat = (-1, 0, 0)
            beatSample(position: Double(value) * period, period: period, at: h)
        case .bpm(let deck, let v):
            guard deck < 0 else { return }
            let old = snapshot.reportedBPM
            snapshot.reportedBPM = Double(v)
            // A big reported step (master switch / hard tempo change): the old samples describe the old tempo.
            if old > 0, abs(Double(v) / old - 1) > 0.02 {
                mismatchSeconds = 0  // pending (not latched) disagreement was measured against the old reference
                if ts.count > 2 { restartFit(keepingLast: true) }
            }
            if slopeBPM <= 0 { snapshot.bpm = Double(v) }
        case .originalBPM(let v):
            snapshot.originalBPM = Double(v)
        case .masterTitle:
            masterChanged()
        case .rejected, .ignored:
            break
        }
    }

    private mutating func countPacket(at h: UInt64) {
        if rateWindowStart == 0 { rateWindowStart = h }
        rateCount += 1
        let span = HostTime.delta(h, rateWindowStart)
        if span >= 1 {
            snapshot.packetRateHz = Double(rateCount) / span
            rateWindowStart = h; rateCount = 0
        }
    }

    /// Call periodically without packets (receiver idle): marks the receiver as listening after 1 s of silence.
    public mutating func idle(at h: UInt64) {
        if snapshot.status == .receiving, snapshot.lastPacketHostTime != 0,
           HostTime.delta(h, snapshot.lastPacketHostTime) > 1 {
            snapshot.status = .listening
            snapshot.packetRateHz = 0
            rateWindowStart = 0; rateCount = 0
        }
    }

    private mutating func beatSample(position p: Double, period P: Double, at h: UInt64) {
        snapshot.beatPackets &+= 1
        // The largest period seen wins (4 = bar phase); smaller ones are ignored once it is known.
        if P < snapshot.period { return }
        let periodChanged = P != snapshot.period
        snapshot.period = P
        let gap = lastSampleT == 0 || HostTime.delta(h, lastSampleT) > gapSeconds || periodChanged
        let rate = snapshot.bpm > 0 ? snapshot.bpm : 0
        let extrapolated = snapshot.beat(at: h)  // NaN without a tempo yet
        let predicted = gap || !extrapolated.isFinite ? lastBeat : extrapolated
        let k = ((predicted - p) / P).rounded()
        let measured = p + k * P
        if gap {
            restartFit(keepingLast: false)
        } else if rate > 0, abs(measured - predicted) > discontinuityBeats {
            snapshot.discontinuities &+= 1
            restartFit(keepingLast: false)
        }
        lastSampleT = h
        lastBeat = measured
        push(h, measured)
        fit(at: h, measured: measured)
    }

    /// New master deck or track: a new grid gets a fresh chance (clears the mismatch latch and its timers).
    private mutating func masterChanged() {
        snapshot.masterChanges &+= 1
        snapshot.bpmMismatch = false
        mismatchSeconds = 0; agreeSeconds = 0; lastCheckT = 0
    }

    private mutating func restartFit(keepingLast: Bool) {
        ts.count = 0; ts.head = 0
        slopeBPM = 0
        // The mismatch latch and the pending disagreement survive the restart (review S1); agreement must be
        // re-proven by the new fit.
        agreeSeconds = 0; lastCheckT = 0
        if keepingLast, lastSampleT != 0 { push(lastSampleT, lastBeat) }
        if snapshot.bpmMismatch, snapshot.reportedBPM > 0 {
            // Latched: the old slope is known to be wrong; don't carry it over (rkbx stays unhealthy anyway).
            snapshot.bpm = snapshot.reportedBPM
        } else if !(snapshot.bpm > 0) {
            // Keep the last tempo across a hot cue / beat jump / pause (rt-review m3): the music's tempo didn't
            // change, so rkbx stays healthy instead of flapping to audio until the new fit is ready.
            snapshot.bpm = snapshot.reportedBPM
        }
    }

    private mutating func push(_ h: UInt64, _ beat: Double) {
        if ts.count == 0 { fitOrigin = h }
        let i = (ts.head + ts.count) % Self.ringCapacity
        ts.t[i] = HostTime.delta(h, fitOrigin); ts.b[i] = beat
        if ts.count < Self.ringCapacity { ts.count += 1 } else { ts.head = (ts.head + 1) % Self.ringCapacity }
        // Drop samples older than the fit window.
        let now = HostTime.delta(h, fitOrigin)
        while ts.count > 2, now - ts.t[ts.head] > fitWindowSeconds {
            ts.head = (ts.head + 1) % Self.ringCapacity; ts.count -= 1
        }
    }

    private mutating func fit(at h: UInt64, measured: Double) {
        let n = ts.count
        let tNow = HostTime.delta(h, fitOrigin)
        let span = n > 1 ? tNow - ts.t[ts.head] : 0
        if n >= 12, span >= 0.4 {
            var st = 0.0, sb = 0.0
            for j in 0..<n { let k = (ts.head + j) % Self.ringCapacity; st += ts.t[k]; sb += ts.b[k] }
            let mt = st / Double(n), mb = sb / Double(n)
            var stt = 0.0, stb = 0.0
            for j in 0..<n {
                let k = (ts.head + j) % Self.ringCapacity
                let dt = ts.t[k] - mt
                stt += dt * dt; stb += dt * (ts.b[k] - mb)
            }
            if stt > 0 {
                let slope = stb / stt  // beats per second
                let bpm = slope * 60
                if bpm.isFinite, bpm > 0 {
                    slopeBPM = bpm
                    snapshot.bpm = bpm
                    snapshot.anchorBeat = mb + slope * (tNow - mt)  // fitted line at the newest sample
                    snapshot.anchorHostTime = h
                    checkMismatch(at: h)
                    return
                }
            }
        }
        // Not enough samples for a fit yet: anchor on the raw sample.
        snapshot.anchorBeat = measured
        snapshot.anchorHostTime = h
    }

    /// Called after each valid fit (n ≥ 12, span ≥ 0.4 s). Latches `bpmMismatch` after `mismatchHoldSeconds` of
    /// disagreeing fitted time; while latched, clears it only after `mismatchClearSeconds` of agreeing fitted time.
    private mutating func checkMismatch(at h: UInt64) {
        let dt = lastCheckT == 0 ? 0 : min(max(HostTime.delta(h, lastCheckT), 0), Self.maxCheckStep)
        lastCheckT = h
        let r = snapshot.reportedBPM
        guard r > 0, slopeBPM > 0 else {
            // No reported BPM to compare with (never latched without one: the latch needs r > 0).
            if !snapshot.bpmMismatch { mismatchSeconds = 0 }
            agreeSeconds = 0
            return
        }
        if abs(r / slopeBPM - 1) > mismatchRatio {
            agreeSeconds = 0
            mismatchSeconds += dt
            if mismatchSeconds >= mismatchHoldSeconds { snapshot.bpmMismatch = true }
        } else {
            mismatchSeconds = 0
            if snapshot.bpmMismatch {
                agreeSeconds += dt
                if agreeSeconds >= mismatchClearSeconds { snapshot.bpmMismatch = false; agreeSeconds = 0 }
            }
        }
    }
}
