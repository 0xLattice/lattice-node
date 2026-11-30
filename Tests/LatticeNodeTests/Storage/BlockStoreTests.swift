import Foundation
import XCTest
@testable import LatticeNode
import LatticeNodeStore
import cashew

/// A chain's block store, as a reader and a peer see it: each block's
/// Volumes read back whole and by entry, its bundle names what it named, and
/// letting go of one block leaves every other's.
final class BlockStoreTests: XCTestCase {
    private func store() throws -> BlockStore {
        try BlockStore(path: temporaryDirectory(create: true).appendingPathComponent("blocks.db").path)
    }

    private static func volume(_ root: String, _ entries: [String] = []) -> SerializedVolume {
        SerializedVolume(root: root, entries: Dictionary(uniqueKeysWithValues: ([root] + entries).map { ($0, Data($0.utf8)) }))
    }

    func testAStoredBlockReadsBackWholeByVolumeAndByEntry() async throws {
        let store = try store()
        try store.store([BlockStore.Block(
            cid: "b", volumes: [Self.volume("t", ["t1", "t2"]), Self.volume("b", ["b1"])], rules: ["spec"]
        )])
        let block = await store.fetchVolumeLocal(root: "b")
        XCTAssertEqual(block?.entries, Self.volume("b", ["b1"]).entries)
        let transaction = await store.fetchVolumeLocal(root: "t")
        XCTAssertEqual(transaction?.entries, Self.volume("t", ["t1", "t2"]).entries)
        let entry = await store.fetchDataLocal(cid: "t2")
        XCTAssertEqual(entry, Data("t2".utf8))
        let notARoot = await store.hasVolume(root: "t1")
        XCTAssertFalse(notARoot, "an entry is no Volume")
        XCTAssertEqual(store.bundle("b"), ["b", "spec", "t"], "its own first, then what it named")
        XCTAssertNil(store.bundle("t"), "a transaction is no block")
        XCTAssertEqual(try store.blocks(), ["b"])
    }

    func testStoringABlockAgainIsNothing() async throws {
        let store = try store()
        try store.store([BlockStore.Block(cid: "b", volumes: [Self.volume("b")])])
        try store.store([BlockStore.Block(cid: "b", volumes: [Self.volume("b"), Self.volume("t")])])
        XCTAssertEqual(store.volumes(of: "b"), ["b"])
    }

    func testABlockIsLetGoOfAloneWhatItSharesStaysWithTheOther() async throws {
        let store = try store()
        try store.store(["first", "second"].map { BlockStore.Block(cid: $0, volumes: [Self.volume($0), Self.volume("shared", ["s1"])]) })
        XCTAssertTrue(try store.remove("first"))
        XCTAssertFalse(try store.remove("first"), "it is gone")
        let kept = await store.fetchVolumeLocal(root: "shared")
        XCTAssertEqual(kept?.entries.count, 2)
        let gone = await store.hasVolume(root: "first")
        XCTAssertFalse(gone)
        try store.remove("second")
        let none = await store.fetchDataLocal(cid: "s1")
        XCTAssertNil(none)
        XCTAssertEqual(try store.blocks(), [])
    }

    /// Writes from several jobs at once each land whole.
    func testConcurrentStoresAllLand() async throws {
        let store = try store()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for job in 0..<8 {
                group.addTask {
                    try store.store((0..<25).map { BlockStore.Block(cid: "b\(job)-\($0)", volumes: [Self.volume("b\(job)-\($0)", ["e\(job)-\($0)"])]) })
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(try store.blocks().count, 200)
        for job in 0..<8 {
            for block in 0..<25 {
                let held = await store.fetchVolumeLocal(root: "b\(job)-\(block)")
                XCTAssertEqual(held?.entries.count, 2)
            }
        }
    }

    /// A batch read returns every entry held, whichever block holds it,
    /// and nothing for an entry no block holds.
    func testABatchReadReturnsWhatIsHeldAndOnlyThat() async throws {
        let store = try store()
        try store.store([
            BlockStore.Block(cid: "a", volumes: [Self.volume("a", ["a1"])]),
            BlockStore.Block(cid: "b", volumes: [Self.volume("b", ["b1", "b2"])]),
        ])
        let found = await store.fetchDataLocal(cids: ["a1", "b", "b2", "missing"])
        XCTAssertEqual(found, ["a1": Data("a1".utf8), "b": Data("b".utf8), "b2": Data("b2".utf8)])
    }
}
