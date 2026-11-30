import Foundation
import Lattice
import LatticeNodeCore
import XCTest
@testable import LatticeBlockTree
@testable import LatticeNode

/// Execution re-states a weighed block fact, and only that: the executed
/// copy is the weighed one. Every header field, the child block's
/// `parentState` included, must be carried over unchanged.
final class RestatedBlockFactTests: XCTestCase {
    private let alpha: ChainPath = ["Nexus", "Alpha"]

    private func fact(parentState: String?) -> ChainFact {
        .block(ChainBlockFact(
            blockHash: "block", parentBlockHash: "parent", blockHeight: 1,
            postStateCID: "post", prevStateCID: "prev", parentStateCID: parentState,
            specCID: "spec", target: "target", nextTarget: "next-target",
            timestamp: 0
        ))
    }

    private func stage(_ facts: [ChainFact], in store: NodeStore) async throws {
        try await store.stageNodeFacts([
            NodeFactBatch(path: alpha, facts: [BlockImportBatch(facts: facts)], cursors: [:]),
        ], logID: "log")
    }

    private func store() throws -> NodeStore {
        try NodeStore(
            databasePath: temporaryDirectory(create: true).appendingPathComponent("state.db"), nexusGenesisCID: "genesis"
        )
    }

    func testChildBlockExecutionRestatesItsWeighedFact() async throws {
        let store = try store()
        try await stage([fact(parentState: "anchor")], in: store)
        try await stage(
            [fact(parentState: "anchor"), .validation(ChainValidationFact(blockHash: "block"))], in: store
        )
        let stored = try await store.storedFacts(at: alpha).facts
        XCTAssertEqual(stored.first, fact(parentState: "anchor"))
        XCTAssertEqual(stored.count, 2)
    }

    func testRestatementCannotChangeParentState() async throws {
        let store = try store()
        try await stage([fact(parentState: "anchor")], in: store)
        do {
            try await stage([fact(parentState: "elsewhere")], in: store)
            XCTFail("a re-statement changed the block's parent state")
        } catch NodeStoreError.conflictingImportFact {}
    }
}
