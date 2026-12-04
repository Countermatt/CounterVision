// RT-SAFE
// Channel selection + downmix used inside the CoreAudio IO proc. No allocation, no locks, no ARC,
// no ObjC, no logging. Pure function over the HAL's AudioBufferList so it is unit-testable offline.
import CoreAudio

/// Which two channels of an IO buffer list form the signal we analyse.
///
/// For a **process tap** read through a private aggregate device, the aggregate first exposes the main
/// sub-device's own *input* channels and only then the tap channels. So the tap channels are the **last**
/// `tapChannelCount` channels of the buffer list. On the DDJ-FLX4 the tap has 4 channels:
/// tap 1/2 (index 0/1) = rekordbox MASTER, tap 3/4 (index 2/3) = HEADPHONE CUE, which must never be used.
public struct ChannelSelection: Sendable, Equatable {
    /// > 0: channels are counted from `total - tapChannelCount` (process tap). 0: counted from channel 0 (device input).
    public var tapChannelCount: Int
    /// Left/right channel, relative to the group start (0-based). `right == left` means mono.
    public var left: Int
    public var right: Int

    public init(tapChannelCount: Int, left: Int, right: Int) {
        self.tapChannelCount = max(0, tapChannelCount)
        self.left = max(0, left)
        self.right = max(0, right)
    }

    /// rekordbox master on a per-device tap: tap channels 1/2 only (never 3/4 = headphone cue).
    public static func tapMaster(tapChannelCount: Int) -> ChannelSelection {
        ChannelSelection(tapChannelCount: tapChannelCount, left: 0, right: 1)
    }

    /// Plain input device: channels 1/2 (falls back to channel 1 alone on a mono device).
    public static func deviceInput(left: Int = 0, right: Int = 1) -> ChannelSelection {
        ChannelSelection(tapChannelCount: 0, left: left, right: right)
    }
}

public enum ChannelRouter {
    /// Total number of channels in a buffer list. RT-SAFE.
    @inline(__always)
    public static func channelCount(_ abl: UnsafePointer<AudioBufferList>) -> Int {
        let n = Int(truncatingIfNeeded: abl.pointee.mNumberBuffers)
        return withBuffers(abl) { buffers in
            var total = 0, b = 0
            while b < n { total = total &+ Int(truncatingIfNeeded: buffers[b].mNumberChannels); b = b &+ 1 }
            return total
        }
    }

    /// Downmixes the selected L/R channels to mono: `out[i] = (L[i] + R[i]) / 2` (or `L[i]` when mono),
    /// sanitised (non-finite → 0, clamp ±4).
    /// Writes `min(frames, capacity)` samples and returns that count. Assumes 32-bit float samples
    /// (the HAL IO format of aggregates/taps and of modern devices; checked at session setup).
    ///
    /// When the selected channels don't exist in this callback (e.g. the aggregate lost the tap), writes
    /// zeros for the block's frame count so the sample timeline keeps advancing. RT-SAFE.
    public static func downmix(_ abl: UnsafePointer<AudioBufferList>, selection: ChannelSelection,
                               into out: UnsafeMutablePointer<Float>, capacity: Int) -> Int {
        // Wrapping arithmetic and while-loops throughout: this function contains no trap sites.
        let nBuf = Int(truncatingIfNeeded: abl.pointee.mNumberBuffers)
        return withBuffers(abl) { buffers -> Int in
            // Pass 1: total channels and frame count.
            var total = 0
            var frames = 0
            var b = 0
            while b < nBuf {
                let nc = Int(truncatingIfNeeded: buffers[b].mNumberChannels)
                if frames == 0, nc > 0, buffers[b].mData != nil {
                    frames = Int(truncatingIfNeeded: buffers[b].mDataByteSize) / (4 &* nc)
                }
                total = total &+ nc
                b = b &+ 1
            }
            if frames > capacity { frames = capacity }
            if frames <= 0 { return 0 }

            let base = selection.tapChannelCount > 0 ? total &- selection.tapChannelCount : 0
            let l = base &+ selection.left
            var r = base &+ selection.right
            if base < 0 || l >= total || l < 0 {
                out.update(repeating: 0, count: frames)
                return frames
            }
            if r >= total || r < 0 { r = l }

            // Pass 2: find the buffer + offset holding channels l and r.
            var lPtr: UnsafeMutablePointer<Float>? = nil, lStride = 1
            var rPtr: UnsafeMutablePointer<Float>? = nil, rStride = 1
            var ch = 0
            b = 0
            while b < nBuf {
                let nc = Int(truncatingIfNeeded: buffers[b].mNumberChannels)
                if let data = buffers[b].mData?.assumingMemoryBound(to: Float.self), nc > 0 {
                    let bufFrames = Int(truncatingIfNeeded: buffers[b].mDataByteSize) / (4 &* nc)
                    if bufFrames >= frames {
                        if l >= ch && l < ch &+ nc { lPtr = data + (l &- ch); lStride = nc }
                        if r >= ch && r < ch &+ nc { rPtr = data + (r &- ch); rStride = nc }
                    }
                }
                ch = ch &+ nc
                b = b &+ 1
            }
            guard let lp = lPtr else {
                out.update(repeating: 0, count: frames)
                return frames
            }
            var i = 0
            if let rp = rPtr, r != l {
                while i < frames {
                    out[i] = sanitize(0.5 * (lp[i &* lStride] + rp[i &* rStride]))
                    i = i &+ 1
                }
            } else {
                while i < frames {
                    out[i] = sanitize(lp[i &* lStride])
                    i = i &+ 1
                }
            }
            return frames
        }
    }

    /// NaN/Inf → 0, everything else clamped to ±4 (a single bad sample from a driver or plug-in must not
    /// poison the analysis for the rest of the set). RT-SAFE.
    @inline(__always)
    public static func sanitize(_ v: Float) -> Float { v.isFinite ? max(-4, min(4, v)) : 0 }

    /// Gives indexed access to `mBuffers` (a variable-length C array). No allocation. RT-SAFE.
    @inline(__always)
    private static func withBuffers<R>(_ abl: UnsafePointer<AudioBufferList>,
                                       _ body: (UnsafePointer<AudioBuffer>) -> R) -> R {
        let raw = UnsafeRawPointer(abl) + buffersOffset
        return body(raw.assumingMemoryBound(to: AudioBuffer.self))
    }

    /// Byte offset of `AudioBufferList.mBuffers`, from layout constants only (review A2): `mBuffers` is the
    /// last member (a one-element C array), so it starts one `AudioBuffer` before the end of the struct.
    /// `offset(of: \AudioBufferList.mBuffers)` would build a KeyPath (runtime call, retain / release, a
    /// one-time lock) on the HAL IO thread unless the optimiser folds it. Equality is checked in a test.
    @inline(__always)
    static var buffersOffset: Int { MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size }
}
