import Foundation
import IOSurface
import Metal
import Synchronization

/// One preview image for the operator UI.
public struct PreviewFrame: @unchecked Sendable {
    /// IOSurface-backed BGRA8 image: show it with `CALayer.contents = surface` (no Metal needed in the UI)
    /// or sample `texture` in the UI's own Metal view.
    public let surface: IOSurface
    public let texture: MTLTexture
    /// Engine frame index it was rendered on.
    public let frameIndex: UInt64
}

/// Downscaled copy of the final output for the operator UI (O2). The engine renders into it from the
/// render thread every `EngineConfiguration.previewInterval` frames with the same final pass as the
/// projector (master brightness, blackout and flash limiter included), so the operator sees exactly what
/// the audience sees. The UI never calls `encodeFrame` (M9).
///
/// Three slots: the render thread never writes the slot most recently published, the slot the UI has
/// acquired, nor a slot still being rendered by an earlier frame in flight (in-flight mask, set when the
/// slot is reserved, cleared in that frame's completion handler). If no slot is free the preview frame is
/// skipped. Usage (UI, any single thread, e.g. a 30 Hz timer on main or `updateNSView`):
/// ```swift
/// if let f = engine.preview?.acquireLatest() { previewLayer.contents = f.surface }
/// ```
/// The acquired slot stays protected until the next `acquireLatest()` call.
public final class PreviewOutput: @unchecked Sendable {
    public let size: SIMD2<Int>
    let textures: [MTLTexture]
    let surfaces: [IOSurface]
    /// Low 2 bits: slot (3 = none); upper bits: frame index.
    private let published = Atomic<UInt64>(3)
    private let reading = Atomic<Int>(-1)
    /// Bit i = slot i reserved by a frame whose command buffer has not completed yet.
    private let inFlight = Atomic<UInt8>(0)

    init(device: MTLDevice, size: SIMD2<Int>) throws {
        self.size = SIMD2(max(size.x, 16), max(size.y, 16))
        var surfs: [IOSurface] = []
        var texs: [MTLTexture] = []
        for i in 0..<3 {
            guard let s = IOSurface(properties: [
                .width: self.size.x, .height: self.size.y, .bytesPerElement: 4,
                .pixelFormat: UInt32(0x4247_5241),   // 'BGRA'
            ]) else { throw VisEngineError.allocation("preview IOSurface") }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: self.size.x,
                                                             height: self.size.y, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            guard let t = device.makeTexture(descriptor: d, iosurface: s, plane: 0) else {
                throw VisEngineError.allocation("preview texture")
            }
            t.label = "preview\(i)"
            surfs.append(s)
            texs.append(t)
        }
        surfaces = surfs
        textures = texs
    }

    /// UI: the newest completed preview (nil before the first one). Protects it from being overwritten
    /// until the next call.
    public func acquireLatest() -> PreviewFrame? {
        // Announce the slot, then re-check it is still the published one: a slot that is published when
        // `reading` is visible can't be picked by the render thread any more (it excludes the published
        // slot, and a newer published slot came from a reservation that excluded `reading`).
        for _ in 0..<8 {
            let p = published.load(ordering: .acquiring)
            let slot = Int(p & 3)
            guard slot < 3 else { return nil }
            reading.store(slot, ordering: .sequentiallyConsistent)
            let again = published.load(ordering: .sequentiallyConsistent)
            if again & 3 == p & 3 {
                return PreviewFrame(surface: surfaces[slot], texture: textures[slot], frameIndex: again >> 2)
            }
        }
        return nil   // the render thread kept publishing (can't happen at preview rates); try next time
    }

    /// Render thread: reserves a slot to render into — never the published one, the acquired one or one
    /// still in flight. nil = none free: skip this preview frame. Pair with `finish(slot:)`.
    func reserveSlot() -> Int? {
        let pub = Int(published.load(ordering: .sequentiallyConsistent) & 3)
        let rd = reading.load(ordering: .sequentiallyConsistent)
        let busy = inFlight.load(ordering: .acquiring)
        for i in 0..<3 where i != pub && i != rd && busy & (1 << i) == 0 {
            inFlight.bitwiseOr(UInt8(1 << i), ordering: .acquiringAndReleasing)
            return i
        }
        return nil
    }

    /// Tests: the slot `reserveSlot` would pick now (does not reserve).
    func nextFreeSlot() -> Int? {
        let pub = Int(published.load(ordering: .acquiring) & 3)
        let rd = reading.load(ordering: .acquiring)
        let busy = inFlight.load(ordering: .acquiring)
        for i in 0..<3 where i != pub && i != rd && busy & (1 << i) == 0 { return i }
        return nil
    }

    /// Completion handler of the frame that reserved `slot`: publish it if the GPU finished it, then
    /// release the reservation (publish first, so the slot is never free and unpublished in between).
    func finish(slot: Int, frame: UInt64, completed: Bool) {
        guard slot >= 0, slot < 3 else { return }
        if completed { published.store((frame << 2) | UInt64(slot), ordering: .sequentiallyConsistent) }
        inFlight.bitwiseAnd(~UInt8(1 << slot), ordering: .acquiringAndReleasing)
    }
}
