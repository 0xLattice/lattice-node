import Crypto
import Foundation
import Ivy
import Lattice
import LatticeNodeCore
import VolumeBroker
import Tally
import XCTest
import cashew
@testable import LatticeNode
import LatticeNodeAPI

/// Content stays because a scope names it: a block's body under the
/// block's name, what executions read and create under the chain's.
final class RetentionRulesTests: XCTestCase {
    private func host(
        keyByte: UInt8, peers: [PeerEndpoint] = [], storageDirectory reused: URL? = nil, state: StateRetention = .all,
        stateWindow: UInt64? = nil
    ) throws -> TestNode {
        try testNode(keyByte: keyByte, peers: peers, reusing: reused) {
            try NodeConfiguration(
                chainPath: ["Nexus"],
                storagePath: $0.storagePath,
                privateKeyHex: $0.privateKeyHex,
                listenPort: $0.listenPort,
                rpcPort: $0.rpcPort,
                webSocket: .off,
                state: state,
                stateWindows: FinalityWindows(all: stateWindow)
            )
        }
    }

    private func transaction() throws -> Transaction {
        let key = CryptoUtils.generateKeyPair()
        let bodyHeader = try HeaderImpl(node: TransactionBody(
            accountActions: [], actions: [], depositActions: [],
            receiptActions: [], withdrawalActions: [],
            signers: [CryptoUtils.createAddress(from: key.publicKey)],
            nonce: 0, chainPath: ["Nexus"]
        ))
        return Transaction(
            signatures: [key.publicKey: try XCTUnwrap(TransactionSigning.sign(
                bodyHeader: bodyHeader, privateKeyHex: key.privateKey
            ))],
            body: bodyHeader
        )
    }

    private func mine(_ runtime: NodeRuntime) async throws -> String {
        try BlockHeader(node: try await runtime.mineBlock()).rawCID
    }

    /// A mined block's body is in its chain's block store once the block is
    /// recorded, with its transaction; the chain's scope names neither.
    /// Both survive a restart.
    func testABodyIsKeptWithItsBlockAndStaysAcrossARestart() async throws {
        let node = try host(keyByte: 0x81)
        var mined = ""
        var carried = ""
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: node.configuration, overlay: node.overlay
            )
            carried = try await runtime.submitTransaction(
                SubmitTransactionRequest(transaction: try transaction())
            ).transactionCID
            mined = try await mine(runtime)
            let held = await NodeRuntime.transactionIDs(ofBlock: mined, fetcher: storage)
            XCTAssertEqual(held, [carried])
            try await eventually("the body is kept with its block") { storage.body(mined) == [mined, carried] }
            let chain = try await Set(storage.broker.retainedRoots(scope: storage.scopes.chain))
            XCTAssertTrue(chain.isDisjoint(with: [mined, carried]), "a body is not the chain's to name")
            XCTAssertFalse(chain.isEmpty, "what its execution read and created is")
            await runtime.stop()
        }

        let reopened = try await NodeStorage.openWhenFree(configuration: node.configuration)
        XCTAssertEqual(reopened.body(mined), [mined, carried])
        let body = await reopened.volume(mined)
        XCTAssertNotNil(body)
        let transaction = await reopened.volume(carried)
        XCTAssertNotNil(transaction)
        let booted = try await NodeRuntime.boot(
            storage: reopened, configuration: node.configuration, coreConfig: .init()
        )
        XCTAssertEqual(booted.levels[booted.rootPath]?.snapshot.actOnTip, mined)
    }

    /// A block's body is every entry of its transaction index, as storing
    /// the block finds them: consensus puts no rule on the index's keys.
    func testABodyIsEveryEntryOfTheTransactionIndexWhateverItsKey() async throws {
        for key in ["0", "a", "1"] {
            let producer = try await NodeStorage.openWhenFree(configuration: try host(keyByte: 0x86).configuration)
            let joiner = try await NodeStorage.openWhenFree(configuration: try host(keyByte: 0x87).configuration)
            let genesisCID = NexusGenesis.expectedBlockHash
            let genesisData = await producer.content([genesisCID])[genesisCID]
            let genesis = try XCTUnwrap(Block(data: try XCTUnwrap(genesisData)))
            let carried = try transaction()
            var nonce: UInt64 = 0
            var block: Block
            repeat {
                let built = try await BlockBuilder.buildBlockWithTransition(
                    previous: genesis, transactions: [carried],
                    timestamp: TestBlockClock().next(), nonce: nonce, fetcher: producer
                ).block
                let index = try HeaderImpl(node: MerkleDictionaryImpl<VolumeImpl<Transaction>>()
                    .inserting(key: key, value: try VolumeImpl<Transaction>(node: carried)))
                block = Block(
                    version: built.version, parent: built.parent, transactions: index,
                    target: built.target, nextTarget: built.nextTarget, spec: built.spec,
                    parentState: built.parentState, prevState: built.prevState, postState: built.postState,
                    children: built.children, height: built.height, timestamp: built.timestamp,
                    rewardRecipient: built.rewardRecipient, nonce: nonce
                )
                nonce += 1
            } while block.proofOfWorkHash() > block.target
            let header = try BlockHeader(node: block)
            let producerBroker = await producer.broker
            let storer = NodeImportStorage(storage: producerBroker)
            try await header.storeBlock(fetcher: producer, storer: storer)
            try await storer.commit()
            try await producer.retainHeld(await storer.takeStoredVolumeRoots(), in: producerBroker)
            let valid = try await block.validateNexus(fetcher: producer.localFetcher(.anyChain)).0
            XCTAssertTrue(valid, "key \(key)")

            let source = NodeStorageIvyContentSource(storage: producer)
            let server = PeerID(publicKey: String(repeating: "ab", count: 32))
            let remote = IvyRootContentSource(fetch: { root in
                let entries = await source.volume(rootCID: root, maxDataBytes: .max)
                guard !entries.isEmpty else { return .empty }
                return AttributedVolumeResponse(
                    rootCID: root,
                    entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.cid, $0.data) }),
                    servedBy: server
                )
            }, fetchBundle: { _ in [] })
            _ = try await joiner.fetchChainBody(header.rawCID, remote: remote)
            XCTAssertNil(joiner.body(header.rawCID), "nothing is stored before the block is found valid")
            let joinerBroker = await joiner.broker
            let transactions = try await joiner.storeValidBlock(
                header.rawCID, at: ["Nexus"],
                from: CoalescingFetcher(CompositeContentSource([joinerBroker, joiner.readCache]))
            )
            XCTAssertEqual(transactions, [try Mempool.cid(of: carried)], "key \(key)")
            XCTAssertEqual(joiner.body(header.rawCID), [header.rawCID, try Mempool.cid(of: carried)], "key \(key)")
        }
    }

    /// On recent a block found valid is stored without the state it read:
    /// its body with the block, its spec and policy modules with the chain,
    /// and nothing else is written or pinned. Its body's fetch read no
    /// state.
    func testOnRecentAValidBlockIsStoredWithoutTheStateItRead() async throws {
        let producerHost = try host(keyByte: 0x8a)
        let producer = try await NodeStorage.openWhenFree(configuration: producerHost.configuration)
        let runtime = try await NodeRuntime.start(
            storage: producer, configuration: producerHost.configuration, overlay: producerHost.overlay
        )
        let carried = try await runtime.submitTransaction(
            SubmitTransactionRequest(transaction: try transaction())
        ).transactionCID
        let mined = try await mine(runtime)
        let source = NodeStorageIvyContentSource(storage: producer)
        let server = PeerID(publicKey: String(repeating: "ab", count: 32))
        let remote = IvyRootContentSource(fetch: { root in
            let entries = await source.volume(rootCID: root, maxDataBytes: .max)
            guard !entries.isEmpty else { return .empty }
            return AttributedVolumeResponse(
                rootCID: root,
                entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.cid, $0.data) }),
                servedBy: server
            )
        }, fetchBundle: { _ in [] })

        let joiner = try await NodeStorage.openWhenFree(configuration: try host(keyByte: 0x8b, state: .recent).configuration)
        _ = try await joiner.fetchChainBody(mined, remote: remote)
        let cached = await joiner.readCache.body(mined)
        let fetched = try XCTUnwrap(cached).map(\.root)
        var heldBefore = Set<String>()
        for root in fetched where await joiner.volume(root) != nil { heldBefore.insert(root) }
        let joinerBroker = await joiner.broker
        // As the connect job stores it: with the block its connect decoded.
        let decoded = try await BlockHeader(rawCID: mined).resolve(fetcher: producer.localFetcher(.anyChain)).node
        let transactions = try await joiner.storeValidBlock(
            mined, decoded: try XCTUnwrap(decoded), at: ["Nexus"],
            from: CoalescingFetcher(CompositeContentSource([joinerBroker, joiner.readCache]))
        )
        XCTAssertEqual(transactions, [carried], "an honest block names its transactions as the pool does")
        XCTAssertTrue(transactions.allSatisfy(CIDIdentity.isStandard), "the connect job uses them as read")

        let body = try XCTUnwrap(joiner.body(mined))
        XCTAssertEqual(body, [mined, carried])
        let rules = try await Set(joiner.broker.retainedRoots(scope: joiner.scopes.rules(at: ["Nexus"])))
        XCTAssertFalse(rules.isEmpty, "the chain keeps the spec the block names")
        let reads = try await joiner.broker.retainedRoots(scope: joiner.scopes.reads(mined, at: ["Nexus"]))
        XCTAssertEqual(reads, [])
        let read = fetched.filter { !body.contains($0) && !rules.contains($0) }
        XCTAssertEqual(read, [], "its body's fetch read no state")
        for root in fetched where !heldBefore.contains(root) {
            let held = await joiner.volume(root) != nil
            XCTAssertEqual(held, body.contains(root) || rules.contains(root), root)
        }
        await runtime.stop()
    }

    /// What executions created stays with the chain: after a restart, which
    /// drops what no scope names, the state of every block is read from
    /// this store and the node builds on its tip.
    func testExecutedStateStaysAcrossARestart() async throws {
        let node = try host(keyByte: 0x85)
        let miner = CryptoUtils.createAddress(from: CryptoUtils.generateKeyPair().publicKey)
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: miner)])
        var blocks: [String] = []
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: node.configuration, overlay: node.overlay
            )
            for _ in 0..<4 { blocks.append(try BlockHeader(node: try await runtime.mineBlock(paid)).rawCID) }
            await runtime.stop()
        }

        let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: node.configuration, overlay: node.overlay
        )
        var balances: [UInt64] = []
        for cid in blocks { balances.append(await runtime.reads.account(owner: miner, blockCID: cid)?.balance ?? 0) }
        XCTAssertEqual(balances, balances.sorted(), "each block's own state is read")
        XCTAssertGreaterThan(try XCTUnwrap(balances.first), 0)
        XCTAssertEqual(Set(balances).count, blocks.count)
        _ = try await runtime.mineBlock(paid)
        XCTAssertEqual(runtime.published.value?.actOnHeight, UInt64(blocks.count + 1))
        await runtime.stop()
    }

    /// Letting go of a body removes the block's own Volume and its
    /// transactions, and nothing the chain's scope names: the node goes on
    /// reading state and building on that block.
    func testLettingGoOfABodyKeepsWhatTheChainNames() async throws {
        let node = try host(keyByte: 0x82)
        let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: node.configuration, overlay: node.overlay
        )
        let carried = try await runtime.submitTransaction(
            SubmitTransactionRequest(transaction: try transaction())
        ).transactionCID
        let mined = try await mine(runtime)
        // Executed, so its execution's store is done: nothing stores it again.
        try await eventually("the block is executed and its body kept") {
            try await storage.store.hasExecutedBlock(mined, at: ["Nexus"]) && storage.body(mined)?.count == 2
        }
        let chainBefore = try await storage.broker.retainedRoots(scope: storage.scopes.chain)

        await storage.releaseBody(mined)

        let body = await storage.volume(mined)
        XCTAssertNil(body)
        let transaction = await storage.volume(carried)
        XCTAssertNil(transaction)
        let chainAfter = try await storage.broker.retainedRoots(scope: storage.scopes.chain)
        XCTAssertEqual(chainAfter, chainBefore)
        for root in chainAfter {
            let held = await storage.volume(root)
            XCTAssertNotNil(held, root)
        }
        let account = await runtime.reads.account(owner: "nobody", blockCID: mined)
        XCTAssertNotNil(account)
        let next = try await mine(runtime)
        XCTAssertEqual(runtime.published.value?.actOnTip, next)
        await runtime.stop()
    }

    /// A transaction two bodies carry is each block's own copy: letting go
    /// of one block keeps the other's, and the second takes the last.
    func testATransactionTwoBodiesCarryGoesWithTheSecond() async throws {
        let node = try host(keyByte: 0x83)
        let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
        let shared = try VolumeImpl<Transaction>(node: try transaction())
        let walked = NodeImportStorage(storage: nil, keepsVolumes: true)
        try await shared.store(storer: walked)
        let taken = await walked.takeVolumes()
        let volume = try XCTUnwrap(taken.first).volume
        let blocks = try storage.stores.store(at: ["Nexus"])
        try blocks.store(["first", "second"].map { block in
            BlockStore.Block(cid: block, volumes: [SerializedVolume(root: block, entries: [block: Data(block.utf8)]), volume])
        })

        await storage.releaseBody("first")
        let stillHeld = await storage.volume(shared.rawCID)
        XCTAssertNotNil(stillHeld)
        await storage.releaseBody("second")
        let gone = await storage.volume(shared.rawCID)
        XCTAssertNil(gone)
    }

    /// A node that keeps only recent states names the block of a transaction
    /// mined within them, however long its chain is, and names none for one
    /// mined before them.
    func testARecentStateNodeNamesTheBlockOfARecentTransaction() async throws {
        let node = try host(keyByte: 0x84, state: .recent, stateWindow: 4)
        let storage = try await NodeStorage.openWhenFree(configuration: node.configuration)
        let runtime = try await NodeRuntime.start(
            storage: storage, configuration: node.configuration, overlay: node.overlay
        )
        // Each block's transaction is a new signer's, so each has its own state.
        var mined: [(transaction: String, block: String)] = []
        for _ in 0..<16 {
            let cid = try await runtime.submitTransaction(
                SubmitTransactionRequest(transaction: try transaction())
            ).transactionCID
            mined.append((cid, try await mine(runtime)))
        }
        for index in [15, 14, 13] {
            let read = await runtime.reads.explorerTransaction(cid: mined[index].transaction)
            XCTAssertEqual(read?.blockHash, mined[index].block)
            XCTAssertEqual(read?.blockHeight, UInt64(index + 1))
        }
        let old = await runtime.reads.explorerTransaction(cid: mined[1].transaction)
        XCTAssertNotNil(old)
        XCTAssertNil(old?.blockHeight)

        // An ask peers cannot answer takes seconds: one read makes at most one.
        let counting = CountingFetcher(inner: storage)
        let resolved = try await runtime.reads.transaction(cid: mined[1].transaction)?.body.resolve(fetcher: storage).node
        let body = try XCTUnwrap(resolved)
        let inclusion = await runtime.reads.canonicalInclusion(cid: mined[1].transaction, body: body, fetcher: counting)
        XCTAssertNil(inclusion)
        let misses = await counting.misses
        XCTAssertEqual(misses, 1)
        await runtime.stop()
    }
}

/// Counts what `inner` could not answer.
private actor CountingFetcher: Fetcher {
    let inner: any Fetcher
    private(set) var misses = 0

    init(inner: any Fetcher) { self.inner = inner }

    func fetch(rawCid: String) async throws -> Data {
        do { return try await inner.fetch(rawCid: rawCid) } catch {
            misses += 1
            throw error
        }
    }
}
