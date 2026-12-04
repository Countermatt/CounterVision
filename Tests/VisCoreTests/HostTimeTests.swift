import Foundation
import Testing
@testable import VisCore

// Review nit: `HostTime.host(seconds:)` saturates instead of trapping.
@Suite struct HostTimeTests {
    @Test func saturatesInsteadOfTrapping() {
        #expect(HostTime.host(seconds: .infinity) == .max)
        #expect(HostTime.host(seconds: 1e300) == .max)
        #expect(HostTime.host(seconds: -5) == 0)
        #expect(HostTime.host(seconds: .nan) == 0)
        #expect(HostTime.host(seconds: -.infinity) == 0)
    }

    @Test func roundTripsOrdinaryValues() {
        for s in [0.0, 0.001, 1.5, 3600.0, 86_400.0 * 30] {
            #expect(abs(HostTime.seconds(HostTime.host(seconds: s)) - s) < 1e-6 * max(1, s))
        }
    }
}
