import Foundation
import Lattice
import UInt256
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

    private func work(_ grind: String) throws -> ChainFact {
        let amount = String(decoding: try JSONEncoder().encode(UInt256(5)), as: UTF8.self)
        let contribution = try JSONDecoder().decode(
            VerifiedWorkContribution.self, from: Data(#"{"id":"\#(grind)","work":\#(amount)}"#.utf8)
        )
        return .work(ChainWorkFact(blockHash: "block", contribution: contribution))
    }

    /// A fact stated again, alone or with others, is kept once: restore
    /// reads each fact once, in the order the level first took it.
    func testEachFactIsKeptOnceHoweverOftenItIsStated() async throws {
        let store = try store()
        let validation = ChainFact.validation(ChainValidationFact(blockHash: "block"))
        let exclusion = ChainFact.exclusion(ChainExclusionFact(blockHash: "block"))
        try await stage([fact(parentState: "anchor"), try work("a")], in: store)
        try await stage([fact(parentState: "anchor"), try work("a"), try work("b"), validation], in: store)
        try await stage([try work("b"), validation, exclusion], in: store)
        try await stage([exclusion, try work("a")], in: store)
        let stored = try await store.storedFacts(at: alpha)
        XCTAssertEqual(stored.facts, [
            fact(parentState: "anchor"), try work("a"), try work("b"), validation, exclusion,
        ])
        XCTAssertEqual(stored.batches, 3, "a batch that adds nothing takes no place in the log")
    }

    /// Every fact but a block fact is about a block the level weighed.
    func testAFactOfABlockTheLevelNeverWeighedIsRefused() async throws {
        let store = try store()
        for fact in [
            ChainFact.validation(ChainValidationFact(blockHash: "block")),
            .exclusion(ChainExclusionFact(blockHash: "block")),
            try work("a"),
        ] {
            do {
                try await stage([fact], in: store)
                XCTFail("\(fact) was kept with no block")
            } catch NodeStoreError.corrupt {}
        }
        let stored = try await store.storedFacts(at: alpha)
        XCTAssertTrue(stored.facts.isEmpty)
    }
}
