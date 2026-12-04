import Foundation
import Testing
@testable import VisCore

@Test func ringRoundTripAndWrap() {
    let ring = SPSCFloatRing(minimumCapacity: 8)
    #expect(ring.capacity == 8)
    var out = [Float](repeating: 0, count: 8)
    for round in 0..<10 {  // forces index wrap-around
        let src = (0..<5).map { Float(round * 10 + $0) }
        #expect(src.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: 5) } == 5)
        #expect(out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 8) } == 5)
        #expect(Array(out.prefix(5)) == src)
    }
}

@Test func ringDropsWhenFull() {
    let ring = SPSCFloatRing(minimumCapacity: 4)
    let src: [Float] = [1, 2, 3, 4, 5, 6]
    #expect(src.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: 6) } == 4)
    #expect(ring.availableToWrite == 0)
}

@Test func ringConcurrentSPSC() async {
    let ring = SPSCFloatRing(minimumCapacity: 1024)
    let total = 200_000
    let producer = Thread {
        var next: Float = 0
        var chunk = [Float](repeating: 0, count: 64)
        var sent = 0
        while sent < total {
            let n = min(64, total - sent)
            for i in 0..<n { chunk[i] = next + Float(i) }
            let w = chunk.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: n) }
            next += Float(w); sent += w
        }
    }
    producer.start()
    var expected: Float = 0
    var buf = [Float](repeating: 0, count: 100)
    var received = 0
    var ok = true
    while received < total {
        let r = buf.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 100) }
        for i in 0..<r { if buf[i] != expected { ok = false }; expected += 1 }
        received += r
    }
    #expect(ok)
}

@Test func tripleBufferLatestWins() {
    let tb = TripleBuffer(AudioFeatures())
    var f = AudioFeatures()
    f.kickCount = 1; tb.publish(f)
    f.kickCount = 2; tb.publish(f)
    #expect(tb.latest().kickCount == 2)
    #expect(tb.latest().kickCount == 2)  // no new value: same result
    f.kickCount = 3; tb.publish(f)
    #expect(tb.latest().kickCount == 3)
}

@Test func clockPhaseWraps() {
    var c = ClockState()
    c.beat = 9.5; c.quantum = 4
    #expect(abs(c.phase - 1.5) < 1e-9)
    c.beat = -0.5
    #expect(abs(c.phase - 3.5) < 1e-9)
}

@Test func hostTimeRoundTrip() {
    let h = HostTime.host(seconds: 1.25)
    #expect(abs(HostTime.seconds(h) - 1.25) < 1e-6)
    #expect(abs(HostTime.delta(h, HostTime.host(seconds: 1.0)) - 0.25) < 1e-6)
}
