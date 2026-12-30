import Synchronization
import XCTest
@testable import LatticeNode

/// What public readers cost the network when they ask who holds a Volume.
final class VolumeProviderLookupsTests: XCTestCase {
    private final class Network: Sendable {
        let searches = Mutex(0)
        let holders = Mutex<[String]>([])
        let instant = Mutex(ContinuousClock.now)
        func lookups() -> VolumeProviderLookups {
            VolumeProviderLookups(now: { self.instant.withLock { $0 } }) { _ in
                self.searches.withLock { $0 += 1 }
                return self.holders.withLock { $0 }
            }
        }
        func pass(_ time: Duration) { instant.withLock { $0 += time } }
        var count: Int { searches.withLock { $0 } }
    }

    func testABusyPageCostsOneSearchAWhileAndThenHearsOfNewHolders() async {
        let network = Network(), lookups = network.lookups()
        network.holders.withLock { $0 = ["wss://one"] }
        for _ in 0..<50 {
            let found = await lookups.addresses("cid")
            XCTAssertEqual(found, ["wss://one"])
        }
        XCTAssertEqual(network.count, 1)
        network.holders.withLock { $0 = ["wss://one", "wss://two"] }
        network.pass(VolumeProviderLookups.lifetime)
        let later = await lookups.addresses("cid")
        XCTAssertEqual(later, ["wss://one", "wss://two"])
        XCTAssertEqual(network.count, 2)
    }

    func testAVolumeNobodyHeldIsFoundAsSoonAsSomeoneDoes() async {
        let network = Network(), lookups = network.lookups()
        let none = await lookups.addresses("cid")
        XCTAssertEqual(none, [])
        network.holders.withLock { $0 = ["wss://one"] }
        let found = await lookups.addresses("cid")
        XCTAssertEqual(found, ["wss://one"])
    }
}
