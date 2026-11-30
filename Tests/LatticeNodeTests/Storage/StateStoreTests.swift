import Foundation
import Lattice
import XCTest
import cashew
import LatticeNodeCore
@testable import LatticeNode
@testable import LatticeNodeStore

/// The state tables as a store sees them, below the runtime.
final class StateStoreTests: XCTestCase {
    private let nexus: ChainPath = ["Nexus"]

    private func store() throws -> NodeStore {
        try NodeStore(
            databasePath: temporaryDirectory(create: true).appendingPathComponent("state.db"), nexusGenesisCID: "genesis"
        )
    }

    /// What a fill read from peers for a tip the rows cannot reach yet
    /// stays, however far the tip moves and however short the window,
    /// until a move reaches the tip: a fill that outlasts the window is
    /// not undone by the steps it waits on.
    func testWhatAFillReadIsKeptWhileTheRowsAreShortOfTheirTip() async throws {
        let store = try store()
        // A state the store does not hold: one node, read from a peer.
        var trie = VolumeMerkleDictionaryImpl<String>(children: [:], count: 0)
        trie = try XCTUnwrap(try VolumeImpl(node: trie).transform(transforms: [["k"]: .insert("v")])?.node)
        let general = try VolumeImpl(node: trie)
        let empty = try XCTUnwrap(LatticeState.emptyHeader.node)
        let state = try LatticeStateHeader(node: empty.set(properties: ["generalState": general]))
        let root = try XCTUnwrap(state.node?.toData())
        try await store.keepStateNodes([(state.rawCID, root)], at: nexus, height: 10)
        // The rows move towards it, a window of one, from far above: the
        // trie below the root is still missing.
        for height in UInt64(11)...20 {
            let behind = try await store.stageNodeFacts([NodeFactBatch(
                path: nexus, facts: [],
                state: StateStep(tip: StateTip(block: "b\(height)", height: height, root: state.rawCID), window: 1),
                cursors: [:]
            )], logID: "log")
            XCTAssertEqual(behind, [nexus], "height \(height): the rows are short of the tip")
        }
        XCTAssertEqual(store.stateNode(state.rawCID, chains: [nexus]), root, "what the fill read is kept")
        // The rest arrives; the next move reaches the tip.
        var nodes: [(cid: String, bytes: Data)] = []
        for node in try StatePaths.loadedNodes(of: general) { nodes.append(node) }
        try await store.keepStateNodes(nodes, at: nexus, height: 20)
        let behind = try await store.stageNodeFacts([NodeFactBatch(
            path: nexus, facts: [],
            state: StateStep(tip: StateTip(block: "b21", height: 21, root: state.rawCID), window: 1), cursors: [:]
        )], logID: "log")
        XCTAssertEqual(behind, [])
        let marker = try store.stateTips()[nexus]?.block
        XCTAssertEqual(marker, "b21")
        for node in try StatePaths.loadedNodes(of: state) {
            XCTAssertNotNil(store.stateNode(node.cid, chains: [nexus]), "the tip's state is held")
        }
    }
}
