import Darwin
import Foundation  // Thread
import Synchronization
import VisCore

/// UDP receiver for rkbx_link's OSC output (optional clock source, rekordbox profile). See `RkbxOSC.swift` for
/// the message set.
///
/// - Binds **127.0.0.1** only (loopback): receiving UDP unicast needs no Local Network permission (Apple TN3179:
///   "Receiving an incoming UDP unicast: no", and loopback is not a local network), and nothing off the machine
///   can reach the socket.
/// - Its own thread blocks in `recv` (200 ms timeout so `stop` is noticed). Each packet is timestamped with
///   `mach_absolute_time` on arrival, decoded allocation-free into a preallocated buffer, run through the
///   `RkbxTimeline` filter and published through a `TripleBuffer` (one writer at a time, see `threadAlive`).
/// - Socket errors never crash: a failed bind reports `.bindFailed` and is retried every second; a failed `recv`
///   is skipped. Without rkbx_link the snapshot simply stays empty and the clock ignores it.
///
/// Threading: `start` / `stop` from any non-RT thread (main is fine: they only spawn / flag a thread).
/// `latestSnapshot()` from exactly one thread: the render thread (via `ClockArbiter`).
public final class RkbxReceiver: RkbxSource, @unchecked Sendable {
    /// rkbx_link's default `osc.destination` port.
    public static let defaultPort: UInt16 = 4460

    private let buffer = TripleBuffer(RkbxSnapshot())
    /// Bumped by every start / stop; a receiver thread runs while the generation it was started with is current.
    private let generation = Atomic<Int>(0)
    /// A receiver thread owns the TripleBuffer's writer side. A new thread waits for the old one to clear this.
    private let threadAlive = Atomic<Bool>(false)

    /// The app keeps one receiver for its lifetime (a running thread retains it until `stop`).
    public init() {}

    /// Render thread (single reader).
    public func latestSnapshot() -> RkbxSnapshot { buffer.latest() }

    /// Non-RT. (Re)starts listening on 127.0.0.1:`port`. Restarting resets the filter.
    public func start(port: UInt16 = RkbxReceiver.defaultPort) {
        let gen = generation.add(1, ordering: .acquiringAndReleasing).newValue
        let t = Thread { [self] in run(generation: gen, port: port) }
        t.name = "vis.rkbx-osc"
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Non-RT. The thread exits within ~200 ms and publishes `.off`.
    public func stop() { generation.add(1, ordering: .acquiringAndReleasing) }

    private func current(_ gen: Int) -> Bool { generation.load(ordering: .acquiring) == gen }

    // MARK: Receiver thread

    private func run(generation gen: Int, port: UInt16) {
        // Become the single writer (the previous thread exits within one recv timeout).
        while !threadAlive.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged {
            guard current(gen) else { return }
            usleep(10_000)
        }
        defer { threadAlive.store(false, ordering: .releasing) }

        var timeline = RkbxTimeline()
        let rx = UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 8)  // once per thread
        defer { rx.deallocate() }
        var fd: Int32 = -1
        defer { if fd >= 0 { close(fd) } }

        while current(gen) {
            if fd < 0 {
                fd = openSocket(port: port)
                if fd < 0 {
                    timeline.setStatus(.bindFailed, port: 0)
                    buffer.publish(timeline.snapshot)
                    for _ in 0..<5 where current(gen) { usleep(200_000) }  // retry in 1 s
                    continue
                }
                timeline.setStatus(.listening, port: port)
                buffer.publish(timeline.snapshot)
            }
            let n = recv(fd, rx.baseAddress, rx.count, 0)
            let h = HostTime.now()
            if n > 0 {
                let packet = UnsafeRawBufferPointer(rebasing: rx[0..<n])
                OSCReader.parse(packet) { address, arg in
                    timeline.handle(RkbxDecoder.decode(address: address, argument: arg), at: h)
                }
            } else if n < 0 {
                let e = errno
                if e != EAGAIN && e != EWOULDBLOCK && e != EINTR {
                    close(fd); fd = -1  // reopen on the next loop
                    usleep(200_000)
                }
            }
            timeline.idle(at: h)
            buffer.publish(timeline.snapshot)
        }
        var off = RkbxSnapshot()
        off.status = .off
        buffer.publish(off)
    }

    /// UDP socket bound to 127.0.0.1:port with a 200 ms receive timeout, or −1.
    private func openSocket(port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian  // 127.0.0.1
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(fd); return -1 }
        return fd
    }
}
