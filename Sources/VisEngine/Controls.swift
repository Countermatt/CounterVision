// RT-SAFE (render-thread side): every type here is read by the render thread without locks or allocation.
import Synchronization

/// Fixed-size array of floats with per-element atomic access. Any thread may store (last write wins),
/// any thread may load. Out-of-range indices are ignored / read as 0 (no traps in runtime paths).
public final class AtomicFloatArray: @unchecked Sendable {
    public let count: Int
    private let storage: UnsafeMutablePointer<Atomic<UInt32>>

    public init(count: Int, initial: Float = 0) {
        self.count = max(0, count)
        storage = .allocate(capacity: max(1, self.count))
        for i in 0..<max(1, self.count) { (storage + i).initialize(to: Atomic<UInt32>(initial.bitPattern)) }
    }
    deinit {
        storage.deinitialize(count: max(1, count))
        storage.deallocate()
    }

    @inline(__always) public func load(_ i: Int) -> Float {
        guard i >= 0, i < count else { return 0 }
        return Float(bitPattern: storage[i].load(ordering: .relaxed))
    }
    @inline(__always) public func store(_ i: Int, _ v: Float) {
        guard i >= 0, i < count else { return }
        storage[i].store(v.bitPattern, ordering: .relaxed)
    }
}

/// Fixed-size array of UInt32 with per-element atomic access (same rules as `AtomicFloatArray`).
public final class AtomicU32Array: @unchecked Sendable {
    public let count: Int
    private let storage: UnsafeMutablePointer<Atomic<UInt32>>

    public init(count: Int, initial: UInt32 = 0) {
        self.count = max(0, count)
        storage = .allocate(capacity: max(1, self.count))
        for i in 0..<max(1, self.count) { (storage + i).initialize(to: Atomic<UInt32>(initial)) }
    }
    deinit {
        storage.deinitialize(count: max(1, count))
        storage.deallocate()
    }
    @inline(__always) public func load(_ i: Int) -> UInt32 {
        guard i >= 0, i < count else { return 0 }
        return storage[i].load(ordering: .relaxed)
    }
    @inline(__always) public func store(_ i: Int, _ v: UInt32) {
        guard i >= 0, i < count else { return }
        storage[i].store(v, ordering: .relaxed)
    }
}

/// Global master controls (C7/C8), written from UI / MIDI / auto-pilot on any thread, read once per
/// frame by the render thread. Values are not persisted here: `strobeAllowed` therefore resets to
/// `false` on every launch, as required (persistence in the app must NOT save it either).
public final class MasterControls: @unchecked Sendable {
    public static let maxLayers = 4

    private let brightnessBits = Atomic<UInt32>(Float(1).bitPattern)
    private let flags = Atomic<UInt32>(Flag.postFX.rawValue | Flag.autoQuality.rawValue)
    private let forcedQualityLevel = Atomic<Int>(-1)
    private let flashThresholdBits = Atomic<UInt32>(Float(0.1).bitPattern)
    let layerOpacity = AtomicFloatArray(count: MasterControls.maxLayers, initial: 1)
    let layerBlend = AtomicU32Array(count: MasterControls.maxLayers, initial: BlendMode.alpha.rawValue)
    let layerEnabled = AtomicFloatArray(count: MasterControls.maxLayers, initial: 1)
    let layerInput = AtomicU32Array(count: MasterControls.maxLayers, initial: UInt32.max)

    struct Flag: OptionSet {
        let rawValue: UInt32
        static let blackout = Flag(rawValue: 1)
        static let freeze = Flag(rawValue: 2)
        static let strobeAllowed = Flag(rawValue: 4)
        static let postFX = Flag(rawValue: 8)
        static let autoQuality = Flag(rawValue: 16)
        static let limiterDisabledForTests = Flag(rawValue: 32)
    }

    public init() {}

    private func set(_ f: Flag, _ on: Bool) {
        if on { flags.bitwiseOr(f.rawValue, ordering: .relaxed) } else { flags.bitwiseAnd(~f.rawValue, ordering: .relaxed) }
    }
    private func get(_ f: Flag) -> Bool { flags.load(ordering: .relaxed) & f.rawValue != 0 }

    /// Master brightness 0–1 (applied before the flash limiter measures the frame).
    public var brightness: Float {
        get { Float(bitPattern: brightnessBits.load(ordering: .relaxed)) }
        set { brightnessBits.store(min(max(newValue, 0), 1).bitPattern, ordering: .relaxed) }
    }
    public var blackout: Bool { get { get(.blackout) } set { set(.blackout, newValue) } }
    /// Freeze: scenes and post-FX stop rendering; the last frame keeps being presented.
    public var freeze: Bool { get { get(.freeze) } set { set(.freeze, newValue) } }
    /// Raises the full-field flash cap from 3/s to `EngineConfiguration.strobeFlashCap`. Off at launch.
    public var strobeAllowed: Bool { get { get(.strobeAllowed) } set { set(.strobeAllowed, newValue) } }
    /// Global post-FX chain on/off (the degradation ladder can also skip it).
    public var postFXEnabled: Bool { get { get(.postFX) } set { set(.postFX, newValue) } }
    /// Automatic quality scaling (R6). When off, quality stays at `forcedQuality` or level 0.
    public var autoQuality: Bool { get { get(.autoQuality) } set { set(.autoQuality, newValue) } }
    /// Force a ladder level (0 = full quality). `nil` = governed automatically.
    public var forcedQuality: Int? {
        get { let v = forcedQualityLevel.load(ordering: .relaxed); return v < 0 ? nil : v }
        set { forcedQualityLevel.store(newValue.map { max(0, $0) } ?? -1, ordering: .relaxed) }
    }
    /// Relative-luminance change (linear, 0–1) of a flash transition (WCAG: 0.1, see `FlashDefinition`; the red
    /// threshold scales with it). Can only be made STRICTER: clamped to 0.02…0.1 (rt-review 4), NaN ignored.
    public var flashThreshold: Float {
        get { Float(bitPattern: flashThresholdBits.load(ordering: .relaxed)) }
        set {
            guard !newValue.isNaN else { return }
            flashThresholdBits.store(min(max(newValue, 0.02), FlashDefinition.luminanceDelta).bitPattern, ordering: .relaxed)
        }
    }

    public func setLayer(_ i: Int, opacity: Float) { layerOpacity.store(i, min(max(opacity, 0), 1)) }
    public func setLayer(_ i: Int, blend: BlendMode) { layerBlend.store(i, blend.rawValue) }
    public func setLayer(_ i: Int, enabled: Bool) { layerEnabled.store(i, enabled ? 1 : 0) }
    /// Route layer `source`'s output of the current frame into layer `i`'s scene as
    /// `FrameContext.inputLayer` (`source` must be < `i`; nil clears).
    public func setLayer(_ i: Int, input source: Int?) {
        layerInput.store(i, source.map { $0 >= 0 && $0 < i ? UInt32($0) : UInt32.max } ?? UInt32.max)
    }
    public func layerInputSource(_ i: Int) -> Int? {
        let v = layerInput.load(i)
        return v == UInt32.max || Int(v) >= i ? nil : Int(v)
    }
    public func layerOpacity(_ i: Int) -> Float { layerOpacity.load(i) }
    public func layerBlendMode(_ i: Int) -> BlendMode { BlendMode(rawValue: layerBlend.load(i)) ?? .alpha }
    public func layerIsEnabled(_ i: Int) -> Bool { layerEnabled.load(i) > 0.5 }

    /// Tests only: bypass the flash limiter (e.g. exact blend-math checks).
    var limiterBypass: Bool { get { get(.limiterDisabledForTests) } set { set(.limiterDisabledForTests, newValue) } }

    /// One consistent-enough read per frame (each field atomic; cross-field tearing is harmless).
    func snapshot(layerCount: Int) -> Snapshot {
        let f = Flag(rawValue: flags.load(ordering: .relaxed))
        return Snapshot(brightness: brightness, flags: f, forcedQuality: forcedQualityLevel.load(ordering: .relaxed),
                        flashThreshold: flashThreshold)
    }

    struct Snapshot {
        var brightness: Float
        var flags: Flag
        var forcedQuality: Int
        var flashThreshold: Float
    }
}

/// Single-slot, lock-free mailbox handing an object from one thread to another.
/// `post` replaces any unread object and returns it, so it is released on the *posting* thread.
final class Mailbox<T: AnyObject>: @unchecked Sendable {
    private let slot = Atomic<UInt>(0)
    init() {}
    deinit { _ = take() }

    @discardableResult
    func post(_ obj: T) -> T? {
        let bits = UInt(bitPattern: Unmanaged.passRetained(obj).toOpaque())
        return Self.unwrap(slot.exchange(bits, ordering: .acquiringAndReleasing))
    }
    /// Posts only if empty. Returns false (and does not retain) when occupied.
    func tryPost(_ obj: T) -> Bool {
        let um = Unmanaged.passRetained(obj)
        let bits = UInt(bitPattern: um.toOpaque())
        if slot.compareExchange(expected: 0, desired: bits, ordering: .acquiringAndReleasing).exchanged { return true }
        um.release()
        return false
    }
    func take() -> T? { Self.unwrap(slot.exchange(0, ordering: .acquiringAndReleasing)) }
    var isEmpty: Bool { slot.load(ordering: .acquiring) == 0 }

    private static func unwrap(_ bits: UInt) -> T? {
        guard bits != 0, let p = UnsafeRawPointer(bitPattern: bits) else { return nil }
        return Unmanaged<T>.fromOpaque(p).takeRetainedValue()
    }
}

/// Fixed set of mailboxes used as a "graveyard": the render thread drops retired objects here so their
/// deallocation (Metal objects, buffers) happens on a non-render thread that calls `drain()`.
final class RetireQueue<T: AnyObject>: @unchecked Sendable {
    private let slots: [Mailbox<T>]
    private let overflowCount = Atomic<Int>(0)
    init(capacity: Int) { slots = (0..<max(1, capacity)).map { _ in Mailbox<T>() } }

    /// Render thread. Returns the object back if every slot is full (caller then keeps or drops it).
    func retire(_ obj: T) -> T? {
        for s in slots where s.tryPost(obj) { return nil }
        overflowCount.add(1, ordering: .relaxed)
        return obj
    }
    /// Any non-render thread. Releases everything retired so far.
    func drain() { for s in slots { _ = s.take() } }
    var overflows: Int { overflowCount.load(ordering: .relaxed) }
}
