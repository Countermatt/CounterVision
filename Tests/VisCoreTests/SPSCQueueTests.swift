import Foundation
import Testing
@testable import VisCore

@Test func spscQueueFifoBoundedAndWraps() {
    let q = SPSCQueue<Int>(minimumCapacity: 4, filler: 0)
    #expect(q.capacity == 4)
    for round in 0..<10 {  // forces index wrap-around
        for i in 0..<4 { #expect(q.push(round * 10 + i)) }
        #expect(!q.push(99))  // full
        #expect(q.count == 4)
        for i in 0..<4 { #expect(q.pop() == round * 10 + i) }
        #expect(q.pop() == nil)
    }
}

@Test func spscQueueConcurrent() async {
    let q = SPSCQueue<UInt64>(minimumCapacity: 64, filler: 0)
    let total: UInt64 = 200_000
    let producer = Task.detached {
        var i: UInt64 = 0
        while i < total { if q.push(i) { i += 1 } }
    }
    let consumer = Task.detached { () -> (ok: Bool, n: UInt64) in
        var expected: UInt64 = 0
        var ok = true
        while expected < total {
            if let v = q.pop() { if v != expected { ok = false }; expected += 1 }
        }
        return (ok, expected)
    }
    await producer.value
    let r = await consumer.value
    #expect(r.ok)
    #expect(r.n == total)
    #expect(q.pop() == nil)
}
