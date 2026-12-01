import Crypto
import Foundation
import Ivy
import Lattice
import LatticeNodeCore
import LatticeNodeSim
import VolumeBroker
import XCTest
import cashew
@testable import LatticeNode
import LatticeNodeAPI

/// Content a fact names and the store lacks is no fault: the node reads what
/// its own work needs from peers, checked against its CID.
final class AbsentContentTests: XCTestCase {
    static let alpha = ["Nexus", "Alpha"]
    static let alphaSpec = ChainSpec(
        maxNumberOfTransactionsPerBlock: 100, maxStateGrowth: 100_000, premine: 0,
        targetBlockTime: 1_000, initialReward: 10, halvingInterval: 10_000, halfLife: 10
    )

    private func host(
        keyByte: UInt8,
        peers: [PeerEndpoint] = [],
        storageDirectory reused: URL? = nil,
        hosted: Bool = false
    ) throws -> TestNode {
        try testNode(keyByte: keyByte, peers: peers, reusing: reused) {
            try NodeConfiguration(
                chainPath: ["Nexus"],
                storagePath: $0.storagePath,
                privateKeyHex: $0.privateKeyHex,
                listenPort: $0.listenPort,
                rpcPort: $0.rpcPort,
                webSocket: .off,
                hostedChildren: hosted ? [Self.alpha] : [],
                childSpecs: hosted ? [Self.alpha: Self.alphaSpec] : [:]
            )
        }
    }

    private func mine(
        _ runtime: NodeRuntime, _ request: MiningTemplateRequest = MiningTemplateRequest()
    ) async throws -> String {
        try BlockHeader(node: try await runtime.mineBlock(request)).rawCID
    }

    private func paying(_ address: String, child: String? = nil) -> MiningTemplateRequest {
        MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address)]
            + (child.map { [MiningRecipient(chainPath: Self.alpha, address: $0)] } ?? []))
    }

    private func address() -> String {
        CryptoUtils.createAddress(from: CryptoUtils.generateKeyPair().publicKey)
    }

    private func empty(_ host: TestNode) {
        for directory in ["volumes", "blocks"] {
            try? FileManager.default.removeItem(at: host.configuration.storagePath.appendingPathComponent(directory))
        }
    }

    /// A node whose Volume stores were emptied (its state, in `state.db`,
    /// stays) starts on its facts, builds on its tip, and goes on following
    /// the chain.
    func testANodeWithAnEmptiedVolumeStoreMinesAndFollowsTheChain() async throws {
        let first = address()
        let second = address()
        let producer = try host(keyByte: 0x61)
        let producerStorage = try await NodeStorage.openWhenFree(configuration: producer.configuration)
        let producerRuntime = try await NodeRuntime.start(
            storage: producerStorage, configuration: producer.configuration, overlay: producer.overlay
        )
        var tip = ""
        for _ in 0..<3 { tip = try await mine(producerRuntime, paying(first)) }

        let joiner = try host(keyByte: 0x62, peers: [producer.endpoint])
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
            )
            try await eventually("the joiner executes the producer's tip") {
                runtime.published.value?.actOnTip == tip
            }
            await runtime.stop()
        }
        empty(joiner)

        let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
        )
        XCTAssertEqual(runtime.published.value?.actOnTip, tip, "the facts alone give the tip")
        let held = await storage.volume(tip)
        XCTAssertNil(held, "nothing of the tip's body is held")
        let produced = await producerRuntime.reads.account(owner: first, blockCID: tip)
        try await eventually("a state read is answered") {
            await runtime.reads.account(owner: first, blockCID: tip)?.balance == produced?.balance
        }

        try await eventually("the joiner builds a template on its tip") {
            (try? await runtime.miningTemplate(self.paying(second))) != nil
        }

        // The producer goes: the block mined on that template needs nothing more from it.
        await producerRuntime.stop()
        let mined = try await mine(runtime, paying(second))
        XCTAssertEqual(runtime.published.value?.actOnTip, mined)
        // Storing it stores its content, never the state it read: that is
        // the state layer's, which a peer serves to whoever lacks it.
        let stored = await storage.volume(mined)
        XCTAssertNotNil(stored, "storing the mined block stores its body")
        let paid = await runtime.reads.account(owner: second, blockCID: mined)
        XCTAssertNotNil(paid)
        await runtime.stop()
    }

    /// The emptied node's mined block is one its peers execute, and it goes
    /// on executing theirs.
    func testAnEmptiedNodeAndItsPeerFollowEachOther() async throws {
        let first = address()
        let producer = try host(keyByte: 0x68)
        let producerStorage = try await NodeStorage.openWhenFree(configuration: producer.configuration)
        let producerRuntime = try await NodeRuntime.start(
            storage: producerStorage, configuration: producer.configuration, overlay: producer.overlay
        )
        var tip = ""
        for _ in 0..<3 { tip = try await mine(producerRuntime, paying(first)) }
        let joiner = try host(keyByte: 0x69, peers: [producer.endpoint])
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
            )
            try await eventually("the joiner executes the producer's tip") {
                runtime.published.value?.actOnTip == tip
            }
            await runtime.stop()
        }
        empty(joiner)
        let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
        )
        try await eventually("the joiner builds a template on its tip") {
            (try? await runtime.miningTemplate(self.paying(first))) != nil
        }
        let mined = try await mine(runtime, paying(first))
        try await eventually("the producer executes the block the joiner mined") {
            producerRuntime.published.value?.actOnTip == mined
        }

        let next = try await mine(producerRuntime, paying(first))
        try await eventually("the joiner executes the producer's next block") {
            runtime.published.value?.actOnTip == next
        }
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// The Nexus genesis block has no header record, so nothing but the
    /// block itself can stand under block 1: boot stores it again when the
    /// store lacks it.
    func testANodeEmptiedAtItsGenesisTipExecutesTheFirstBlock() async throws {
        let producer = try host(keyByte: 0x64)
        let producerStorage = try await NodeStorage.openWhenFree(configuration: producer.configuration)
        let producerRuntime = try await NodeRuntime.start(
            storage: producerStorage, configuration: producer.configuration, overlay: producer.overlay
        )
        let joiner = try host(keyByte: 0x65, peers: [producer.endpoint])
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
            )
            await runtime.stop()
        }
        empty(joiner)

        let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
        let genesis = await storage.volume(joiner.configuration.nexusGenesisCID)
        XCTAssertNotNil(genesis, "every node holds the genesis block")
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
        )
        let first = try await mine(producerRuntime)
        try await eventually("the joiner executes block 1 on its genesis") {
            runtime.published.value?.actOnTip == first
        }
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// A node that hosts a child chain starts on an emptied store too: the
    /// child's genesis spec is its operator's own, and the blocks a mined
    /// root carries read what they need the same way the root does.
    func testANodeHostingAChildChainStartsAndMinesOnAnEmptiedStore() async throws {
        let producer = try host(keyByte: 0x66, hosted: true)
        let producerStorage = try await NodeStorage.openWhenFree(configuration: producer.configuration)
        let producerRuntime = try await NodeRuntime.start(
            storage: producerStorage, configuration: producer.configuration, overlay: producer.overlay
        )
        // Paid on both chains, so the child has state of its own to be read.
        let paid = paying(address(), child: address())
        var tip = ""
        for _ in 0..<4 { tip = try await mine(producerRuntime, paid) }

        let joiner = try host(keyByte: 0x67, peers: [producer.endpoint], hosted: true)
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
            )
            try await eventually("the joiner executes the producer's tip") {
                runtime.published.value?.actOnTip == tip
            }
            try await eventually("the joiner executes the child chain's tip") {
                // The producer's child level may still be executing its own last block.
                guard let childTip = await producerRuntime.levelReads[Self.alpha]?.readSnapshot().tipCID else {
                    return false
                }
                return await runtime.levelReads[Self.alpha]?.readSnapshot().tipCID == childTip
            }
            await runtime.stop()
        }
        empty(joiner)

        let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
        )
        try await eventually("the joiner builds a template on its tips") {
            (try? await runtime.miningTemplate(paid)) != nil
        }
        let childBefore = await runtime.levelReads[Self.alpha]?.readSnapshot().height
        let mined = try await mine(runtime, paid)
        XCTAssertEqual(runtime.published.value?.actOnTip, mined)
        try await eventually("the joiner's child chain advances with the block it carried") {
            let height = await runtime.levelReads[Self.alpha]?.readSnapshot().height
            return (height ?? 0) > (childBefore ?? 0)
        }
        try await eventually("the producer executes the block the joiner mined") {
            producerRuntime.published.value?.actOnTip == mined
        }
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// A transaction anyone may submit is checked from this store first:
    /// one this store can refuse (here, signed by a key that is not its
    /// signer's) asks nothing of peers, even on a store that lacks the
    /// tip's state. Only a transaction that passes those checks reads
    /// state the store lacks through peers.
    func testATransactionThisStoreRefusesSpendsNoRequestsToPeers() async throws {
        let producer = try host(keyByte: 0x6A)
        let producerStorage = try await NodeStorage.openWhenFree(configuration: producer.configuration)
        let producerRuntime = try await NodeRuntime.start(
            storage: producerStorage, configuration: producer.configuration, overlay: producer.overlay
        )
        var tip = ""
        for _ in 0..<3 { tip = try await mine(producerRuntime, paying(address())) }
        let joiner = try host(keyByte: 0x6B, peers: [producer.endpoint])
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
            )
            try await eventually("the joiner executes the producer's tip") {
                runtime.published.value?.actOnTip == tip
            }
            await runtime.stop()
        }
        empty(joiner)
        let storage = try await NodeStorage.openWhenFree(configuration: joiner.configuration)
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: joiner.configuration, overlay: joiner.overlay
        )
        try await eventually("the joiner reaches its peer") { runtime.reads.peerCount() > 0 }

        let key = CryptoUtils.generateKeyPair()
        let impostor = CryptoUtils.generateKeyPair()
        let bodyHeader = try HeaderImpl(node: TransactionBody(
            accountActions: [], actions: [], depositActions: [],
            receiptActions: [], withdrawalActions: [],
            signers: [CryptoUtils.createAddress(from: key.publicKey)],
            nonce: 0, chainPath: ["Nexus"]
        ))
        let transaction = Transaction(
            signatures: [impostor.publicKey: try XCTUnwrap(TransactionSigning.sign(
                bodyHeader: bodyHeader, privateKeyHex: impostor.privateKey
            ))],
            body: bodyHeader
        )
        _ = try? await runtime.submitTransaction(SubmitTransactionRequest(transaction: transaction))
        try await alwaysDuring("no content is taken from a peer for the check", .milliseconds(300)) {
            await storage.readCache.isEmpty
        }
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// The node's own store lost, its block stores kept: a start seeds what
    /// the Nexus genesis names again, and the node mines on its facts.
    func testANodeWhoseOwnStoreWentSeedsTheGenesisAgain() async throws {
        let node = try host(keyByte: 0x64)
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
            let runtime = try await NodeRuntime.start(storage: storage, configuration: node.configuration, overlay: node.overlay)
            _ = try await mine(runtime, paying(address()))
            await runtime.stop()
        }
        try FileManager.default.removeItem(at: node.configuration.storagePath.appendingPathComponent("volumes"))
        let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
        let genesis = try await BlockHeader(rawCID: node.configuration.nexusGenesisCID).resolve(fetcher: storage)
        let spec = try await XCTUnwrap(genesis.node).spec.resolve(fetcher: storage)
        XCTAssertNotNil(spec.node, "the genesis's spec is held again")
        let runtime = try await NodeRuntime.start(storage: storage, configuration: node.configuration, overlay: node.overlay)
        _ = try await mine(runtime, paying(address()))
        await runtime.stop()
    }

    /// Retaining names content the store may have lost since it was
    /// fetched: what is held is retained, and the rest is no error.
    func testRetainingKeepsWhatIsHeldAndIgnoresWhatIsNot() async throws {
        let node = try host(keyByte: 0x63)
        let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
        // A constant the node's store holds.
        let genesis = LatticeState.emptyHeader.rawCID
        let absent = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 7, maxStateGrowth: 7, premine: 0,
            targetBlockTime: 7, initialReward: 7, halvingInterval: 7, halfLife: 7
        )).rawCID
        let unheld = await storage.volume(absent)
        XCTAssertNil(unheld)

        try await storage.retainHeld([genesis, absent], in: storage.broker)

        let retained = try await storage.broker.retainedRoots(scope: storage.retentionScope)
        XCTAssertTrue(retained.contains(genesis))
        XCTAssertFalse(retained.contains(absent))
    }

    /// The read cache keeps whole the Volumes a body's fetch derived, and
    /// on their own the entries a read asked for (never what else a peer
    /// sent), within the bound: the least recently read go first, what is
    /// put again replaces what is held, and one larger than the bound is
    /// not kept.
    func testTheReadCacheKeepsRecentContentWithinItsBound() async throws {
        let volume = { (name: String, byte: UInt8) in
            SerializedVolume(root: name, entries: [
                name: Data(repeating: byte, count: 100), name + "-leaf": Data(repeating: byte, count: 100),
            ])
        }
        let charge = { (name: String) in 2 * 100 + 2 * IvyRootContentSource.retainedEntryOverhead + 2 * name.utf8.count + 5 }
        let cache = ReadCache(maximumBytes: 2 * charge("a"))

        await cache.put([volume("a", 7)], block: "a")
        await cache.put([volume("b", 7)], block: "b")
        let both = await cache.fetch(["a", "a-leaf", "b-leaf"])
        XCTAssertEqual(Set(both.keys), ["a", "a-leaf", "b-leaf"])

        // "b" was read after "a" above; reading "a" again makes "b" the least recent.
        _ = await cache.fetch(["a"])
        await cache.put([volume("c", 7)], block: "c")
        let afterThird = await cache.fetch(["a", "b", "c"])
        XCTAssertEqual(Set(afterThird.keys), ["a", "c"])
        let kept = await cache.volume("a")
        XCTAssertEqual(kept?.entries, volume("a", 7).entries, "a Volume is kept whole")
        var held = await cache.heldBytes
        XCTAssertLessThanOrEqual(held, 2 * charge("a"))

        // Put again, a Volume replaces the one held under its root.
        await cache.put([volume("a", 9)], block: "a")
        let replaced = await cache.volume("a")
        XCTAssertEqual(replaced?.entries, volume("a", 9).entries)
        held = await cache.heldBytes
        XCTAssertLessThanOrEqual(held, 2 * charge("a"))

        // One larger than the bound is not kept, and evicts nothing.
        let large = SerializedVolume(root: "large", entries: ["large": Data(repeating: 9, count: 4 * charge("a"))])
        await cache.put([large], block: "large")
        let afterLarge = await cache.fetch(["a", "c", "large"])
        XCTAssertEqual(Set(afterLarge.keys), ["a", "c"])
        held = await cache.heldBytes
        XCTAssertLessThanOrEqual(held, 2 * charge("a"))

        // Bodies go furthest from their chain's next block to connect
        // first, whatever was read last; a block in no window before any.
        let ordered = ReadCache(maximumBytes: 2 * charge("a"))
        await ordered.order(bodies: ["a": 0, "b": 1, "c": 2], leaving: [])
        await ordered.put([volume("a", 7)], block: "a")
        await ordered.put([volume("b", 7)], block: "b")
        _ = await ordered.fetch(["a"])
        await ordered.put([volume("c", 7)], block: "c")
        let furthestNotKept = await ordered.fetch(["a", "b", "c"])
        XCTAssertEqual(Set(furthestNotKept.keys), ["a", "b"], "the furthest ahead is not kept over nearer ones")
        await ordered.order(bodies: ["b": 0, "c": 1], leaving: ["a"])
        await ordered.put([volume("c", 7)], block: "c")
        let connectedFirst = await ordered.fetch(["a", "b", "c"])
        XCTAssertEqual(Set(connectedFirst.keys), ["b", "c"], "a block in no window goes first")
        await ordered.order(bodies: ["d": 0, "b": 1, "c": 2], leaving: [])
        await ordered.put([volume("d", 7)], block: "d")
        let nextKept = await ordered.fetch(["b", "c", "d"])
        XCTAssertEqual(Set(nextKept.keys), ["b", "d"], "the next to connect evicts the furthest ahead")

        // Bodies whose blocks left their windows go least recently read
        // first, whatever order they left in.
        let byRead = ReadCache(maximumBytes: 2 * charge("a"))
        await byRead.order(bodies: ["a": 0, "b": 1], leaving: [])
        await byRead.put([volume("a", 7)], block: "a")
        await byRead.put([volume("b", 7)], block: "b")
        _ = await byRead.fetch(["b"])
        _ = await byRead.fetch(["a"])
        await byRead.order(bodies: [:], leaving: ["a"])
        await byRead.order(bodies: [:], leaving: ["b"])
        await byRead.put([volume("c", 7)], block: "c")
        let leastRecentFirst = await byRead.fetch(["a", "b", "c"])
        XCTAssertEqual(Set(leastRecentFirst.keys), ["a", "c"], "b, read before a, goes first though it left last")

        // A read keeps only the entries it asked for, and none of them is a
        // Volume: a peer chooses what it sends with one.
        struct Peer: ContentSource {
            let held: [String: Data]
            func fetch(_ cids: Set<String>) async -> [String: Data] { held }
        }
        let reads = ReadCache(maximumBytes: 2 * charge("a"))
        let padded = reads.remembering(Peer(held: ["r": Data(repeating: 1, count: 10), "x": Data(repeating: 2, count: 10)]))
        let answer = await padded.fetch(["r"])
        XCTAssertEqual(answer.count, 2)
        let remembered = await reads.fetch(["r", "x"])
        XCTAssertEqual(Set(remembered.keys), ["r"])
        let asVolume = await reads.volume("r")
        XCTAssertNil(asVolume)
    }
}
