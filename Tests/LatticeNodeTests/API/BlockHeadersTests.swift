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
import LatticeNodeNet
@testable import LatticeNodeStore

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
                        // Not only well formed: its hash meets the block's target.
                        let evidence = try proof.verifySecuringWork(child: block, chainPath: Self.alpha).get()
                        XCTAssertNotNil(evidence.contribution)
                    }
                    heights.append(block.height)
                    expected = block.parent?.rawCID ?? ""
                }
                from = answer?.next
                if let from { XCTAssertEqual(from, expected) }
            }
            XCTAssertEqual(heights, Array((0...heights[0]).reversed()))
            XCTAssertGreaterThanOrEqual(heights[0], 4)

            // However many are asked for, a page is no longer than its cap.
            let (_, most) = try await page("chainPath=Nexus/Alpha&limit=1000&from=\(tip)")
            XCTAssertEqual(most?.headers.count, min(ChainReads.maximumHeadersPage, heights.count))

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

    /// A block credited for many grinds costs a reader, and the node, a few proofs.
    func testABlockWithManyProofsIsAnsweredWithAFew() async throws {
        let node = try testNode(keyByte: 0xe2) {
            try NodeConfiguration(
                chainPath: ["Nexus"], storagePath: $0.storagePath, privateKeyHex: $0.privateKeyHex,
                listenPort: $0.listenPort, rpcPort: $0.rpcPort,
                hostedChildren: [Self.alpha], childSpecs: [Self.alpha: Self.spec]
            )
        }
        let (runtime, storage) = try await start(node)
        addTeardownBlock { await runtime.stop() }
        let reads = try XCTUnwrap(runtime.levelReads[Self.alpha])
        try await eventually("Alpha has a block") {
            _ = try await runtime.mineBlock()
            return (await reads.readSnapshot().height ?? 0) >= 1
        }
        let snapshot = await reads.readSnapshot()
        let tip = try XCTUnwrap(snapshot.tipCID)
        // The same evidence under other roots: a row is read back by what it names, not checked again.
        let database = try NodeSQLite(path: runtime.configuration.storagePath.appendingPathComponent("state.db").path)
        for n in 0..<50 {
            _ = try database.execute(
                "INSERT INTO child_proofs (chain, child_id, root, entries) SELECT chain, child_id, ?1, entries FROM child_proofs WHERE child_id = (SELECT id FROM blocks WHERE cid = ?2) LIMIT 1",
                params: [.text(_standardCID(of: Data("grind \(n)".utf8))), .text(tip)]
            )
        }
        XCTAssertGreaterThan(try storage.store.savedProofs(at: Self.alpha, for: [tip])[tip]?.count ?? 0, 50)
        let answer = try await reads.blockHeaders(from: tip, limit: 2)
        XCTAssertEqual(answer?.headers.first?.proofs.count, ChainReads.maximumProofsPerHeader)
        XCTAssertEqual(answer?.headers.count, 2, "its parent is still answered")

        // A store that cannot be read is a fault, never "no such block".
        _ = try database.execute("DROP TABLE child_proofs")
        do {
            _ = try await reads.blockHeaders(from: tip, limit: 1)
            XCTFail("a store fault is thrown")
        } catch {}
    }
}
