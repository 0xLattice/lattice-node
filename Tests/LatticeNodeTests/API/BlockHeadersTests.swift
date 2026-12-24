import Foundation
import Hummingbird
import HummingbirdTesting
import Lattice
import LatticeNodeCore
import XCTest
import cashew
@testable import LatticeNode
import LatticeNodeAPI
@testable import LatticeNodeDaemon
@testable import LatticeNodeReads

/// `GET /api/headers`: a reader with nothing but the answer checks that the
/// work a child chain's blocks state was done.
final class BlockHeadersTests: XCTestCase {
    private static let alpha = ["Nexus", "Alpha"]
    private static let spec = ChainSpec(
        maxNumberOfTransactionsPerBlock: 100, maxStateGrowth: 100_000, premine: 0,
        targetBlockTime: 1_000, initialReward: 10, halvingInterval: 10_000, halfLife: 10
    )

    func testAReaderChecksAChildChainsWorkFromTheHeadersAlone() async throws {
        let node = try testNode(keyByte: 0xe1) {
            try NodeConfiguration(
                chainPath: ["Nexus"], storagePath: $0.storagePath, privateKeyHex: $0.privateKeyHex,
                listenPort: $0.listenPort, rpcPort: $0.rpcPort,
                hostedChildren: [Self.alpha], childSpecs: [Self.alpha: Self.spec]
            )
        }
        let (runtime, _) = try await start(node)
        addTeardownBlock { await runtime.stop() }
        try await eventually("Alpha has a few blocks") {
            _ = try await runtime.mineBlock()
            return (await runtime.levelReads[Self.alpha]?.readSnapshot().height ?? 0) >= 4
        }
        let reads = try XCTUnwrap(runtime.levelReads[Self.alpha])
        let snapshot = await reads.readSnapshot()
        let tip = try XCTUnwrap(snapshot.tipCID)
        let nexus = await runtime.reads.readSnapshot()
        let nexusTip = try XCTUnwrap(nexus.tipCID)

        let app = makePublicReadApplication(service: runtime, host: "127.0.0.1", port: 8081)
        try await app.test(.router) { client in
            func page(_ query: String) async throws -> (HTTPResponse.Status, BlockHeadersPage?) {
                try await client.execute(uri: "/api/headers?\(query)", method: .get) { response in
                    (response.status, try? JSONDecoder().decode(BlockHeadersPage.self, from: Data(response.body.readableBytesView)))
                }
            }

            // Two at a time from the tip to the genesis: every block once, each the parent of the last.
            var from: String? = tip
            var heights: [UInt64] = []
            while let cid = from {
                let (status, answer) = try await page("chainPath=Nexus/Alpha&limit=2&from=\(cid)")
                XCTAssertEqual(status, .ok)
                let headers = try XCTUnwrap(answer).headers
                XCTAssertTrue((1...2).contains(headers.count))
                var expected = cid
                for header in headers {
                    XCTAssertEqual(header.hash, expected)
                    let block = try XCTUnwrap(Block(data: header.block))
                    XCTAssertEqual(try VolumeImpl<Block>(node: block).rawCID, header.hash)
                    XCTAssertFalse(header.proofs.isEmpty, "block \(block.height) has its proof")
                    for bytes in header.proofs {
                        let proof = try XCTUnwrap(ChildBlockProof.deserialize(bytes))
                        XCTAssertNoThrow(try proof.verifySecuringWork(child: block, chainPath: Self.alpha).get())
                    }
                    heights.append(block.height)
                    expected = block.parent?.rawCID ?? ""
                }
                from = answer?.next
                if let from { XCTAssertEqual(from, expected) }
            }
            XCTAssertEqual(heights, Array((0...heights[0]).reversed()))
            XCTAssertGreaterThanOrEqual(heights[0], 4)

            // Nexus's own carry their work themselves.
            let (_, own) = try await page("from=\(nexusTip)&limit=1")
            XCTAssertEqual(own?.headers.map(\.hash), [nexusTip])
            XCTAssertEqual(own?.headers.first?.proofs, [])

            // Another chain's block, one nobody has, and what is no request at all.
            for (query, status) in [
                ("chainPath=Nexus/Alpha&from=\(nexusTip)", HTTPResponse.Status.notFound),
                ("from=\(tip)", .notFound),
                ("chainPath=Nexus/Beta&from=\(tip)", .notFound),
                ("chainPath=Nexus/Alpha", .badRequest),
                ("chainPath=Nexus/Alpha&from=x", .badRequest),
                ("chainPath=Nexus/Alpha&from=\(tip)&limit=0", .badRequest),
            ] {
                let (answered, _) = try await page(query)
                XCTAssertEqual(answered, status, query)
            }
        }
    }
}
