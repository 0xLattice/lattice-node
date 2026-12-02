import Foundation
import Hummingbird
import HummingbirdTesting
import Lattice
import XCTest
@testable import LatticeNode
@testable import LatticeNodeDaemon
import LatticeNodeAPI

final class SupplyTests: XCTestCase {
    private let nexus = NexusGenesis.spec
    private let premine: UInt64 = 175_320 * 1_048_576

    func testNexusGenesisIssuesOnlyItsPremine() {
        let supply = ExplorerSupply(spec: nexus, height: 0, tipCID: "tip", chain: ["Nexus"])
        XCTAssertEqual(supply.premine, 183_836_344_320)
        XCTAssertEqual(supply.issued, supply.premine)
        XCTAssertEqual(supply.nextBlockReward, 1_048_576)
    }

    func testEachBlockAddsItsScheduledReward() {
        let supply = ExplorerSupply(spec: nexus, height: 10, tipCID: "tip", chain: ["Nexus"])
        XCTAssertEqual(supply.issued, premine + 10 * 1_048_576)
    }

    func testTheFirstPublicHalvingHalvesTheReward() {
        // Public height h sits at schedule position premine + h; the first
        // halving is position 876,600, height 701,280.
        let halving: UInt64 = 876_600 - 175_320
        let before = ExplorerSupply(spec: nexus, height: halving - 1, tipCID: "tip", chain: ["Nexus"])
        XCTAssertEqual(before.issued, premine + (halving - 1) * 1_048_576)
        XCTAssertEqual(before.nextBlockReward, 524_288)
        let at = ExplorerSupply(spec: nexus, height: halving, tipCID: "tip", chain: ["Nexus"])
        XCTAssertEqual(at.issued, before.issued + 524_288)
    }

    func testMaxSupplyIsTheWholeScheduleLessTheUnpaidGenesisSlot() {
        // halvingInterval * (2^21 - 1) is every schedule position from 0;
        // the genesis takes position `premine` and mints no reward there.
        let supply = ExplorerSupply(spec: nexus, height: 0, tipCID: "tip", chain: ["Nexus"])
        XCTAssertEqual(supply.maxSupply, 876_600 * ((1 << 21) - 1) - 1_048_576)
        XCTAssertEqual(supply.maxSupply, 1_838_361_518_024)
        let end = ExplorerSupply(spec: nexus, height: .max, tipCID: "tip", chain: ["Nexus"])
        XCTAssertEqual(end.issued, supply.maxSupply)
        XCTAssertEqual(end.nextBlockReward, 0)
    }

    func testAnExtremeSpecSaturatesInsteadOfTrapping() {
        let spec = ChainSpec(
            maxNumberOfTransactionsPerBlock: 1,
            maxStateGrowth: 1,
            premine: .max,
            targetBlockTime: 1,
            initialReward: .max,
            halvingInterval: .max,
            halfLife: 1
        )
        let supply = ExplorerSupply(spec: spec, height: 1_000, tipCID: "tip", chain: ["Nexus", "X"])
        XCTAssertEqual(supply.issued, .max)
        XCTAssertEqual(supply.maxSupply, .max)
    }

    func testSupplyRoutesServeJSONAndBareNumbers() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "lattice-http-supply-test-\(UUID().uuidString)"
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: storageDirectory) }
        let configuration = try NodeConfiguration(
            chainPath: ["Nexus"],
            storagePath: storageDirectory,
            privateKeyHex: String(repeating: "01", count: 32)
        )
        let storage = try await NodeStorage.openWhenFree(configuration: configuration)
        let service = try await startRuntime(storage, configuration)

        let publicApp = makePublicReadApplication(service: service, host: "127.0.0.1", port: 8081)
        try await publicApp.test(.router) { client in
            var supply: ExplorerSupply?
            try await client.execute(uri: "/api/supply", method: .get) { response in
                XCTAssertEqual(response.status, .ok)
                supply = try JSONDecoder().decode(
                    ExplorerSupply.self, from: Data(response.body.readableBytesView)
                )
            }
            let read = try XCTUnwrap(supply)
            XCTAssertEqual(read.chain, ["Nexus"])
            XCTAssertEqual(read.height, 0)
            XCTAssertEqual(read.issued, read.premine, "a genesis tip has minted only its premine")
            for (uri, expected) in [("/api/supply/issued", read.issued), ("/api/supply/max", read.maxSupply)] {
                try await client.execute(uri: uri, method: .get) { response in
                    XCTAssertEqual(response.status, .ok, uri)
                    XCTAssertEqual(response.headers[.contentType], "text/plain; charset=utf-8", uri)
                    XCTAssertEqual(String(buffer: response.body), String(expected), uri)
                }
            }
            try await client.execute(uri: "/api/supply?chainPath=Nexus/Unhosted", method: .get) { response in
                XCTAssertEqual(response.status, .notFound)
            }
        }
    }
}
