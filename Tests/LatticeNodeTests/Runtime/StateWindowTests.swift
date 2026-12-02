import Crypto
import Foundation
import Ivy
import Lattice
import LatticeNodeCore
import VolumeBroker
import XCTest
import cashew
@testable import LatticeNode
import LatticeNodeAPI

/// `state: recent` and `none`: on `recent` a node keeps the whole current
/// state of its chains and what their recent blocks replaced; on `none`
/// what the last executions read and created. Either reads the rest from
/// peers.
final class StateWindowTests: XCTestCase {
    static let alpha = ["Nexus", "Alpha"]
    static let alphaSpec = ChainSpec(
        maxNumberOfTransactionsPerBlock: 100, maxStateGrowth: 100_000, premine: 0,
        targetBlockTime: 1_000, initialReward: 10, halvingInterval: 10_000, halfLife: 10
    )

    private func host(
        keyByte: UInt8, peers: [PeerEndpoint] = [], storageDirectory reused: URL? = nil, state: StateRetention = .all,
        stateWindow: UInt64? = nil, hosted: Bool = false, peerSearchInterval: TimeInterval = 600,
        alphaSpec: ChainSpec = alphaSpec, policyModules: [Data] = []
    ) throws -> TestNode {
        try testNode(keyByte: keyByte, peers: peers, reusing: reused) {
            try NodeConfiguration(
                chainPath: ["Nexus"],
                storagePath: $0.storagePath,
                privateKeyHex: $0.privateKeyHex,
                listenPort: $0.listenPort,
                rpcPort: $0.rpcPort,
                webSocket: .off,
                peerSearchInterval: peerSearchInterval,
                state: state,
                hostedChildren: hosted ? [Self.alpha] : [],
                childSpecs: hosted ? [Self.alpha: alphaSpec] : [:],
                policyModules: policyModules,
                stateWindows: FinalityWindows(all: stateWindow)
            )
        }
    }

    private typealias Key = (privateKey: String, publicKey: String)

    private func address(_ key: Key) -> String { CryptoUtils.createAddress(from: key.publicKey) }

    private func transaction(
        _ signer: Key, nonce: UInt64, moves: [(String, Int64)] = [], actions: [Action] = [],
        chainPath: [String] = ["Nexus"]
    ) throws -> Transaction {
        let header = try HeaderImpl(node: TransactionBody(
            accountActions: moves.map { AccountAction(owner: $0.0, delta: $0.1) },
            actions: actions, depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [address(signer)], nonce: nonce, chainPath: chainPath
        ))
        return Transaction(
            signatures: [signer.publicKey: try XCTUnwrap(TransactionSigning.sign(
                bodyHeader: header, privateKeyHex: signer.privateKey
            ))],
            body: header
        )
    }

    /// Every node of the state of `block`, with how many nodes of that
    /// state name it (its root once), read from this store alone: nil when
    /// a node of it is not held.
    private func stateNodes(of block: String, in storage: NodeStorage) async throws -> [String: Int]? {
        let fact = try await storage.store.blockFact(block, at: ["Nexus"])
        let root = try XCTUnwrap(fact?.postStateCID)
        guard let state = try? await LatticeStateHeader(rawCID: root).resolveRecursive(fetcher: storage.localFetcher(.anyChain)) else {
            return nil
        }
        var counts: [String: Int] = [:]
        func count(_ header: any Header) {
            counts[header.rawCID, default: 0] += 1
            guard counts[header.rawCID] == 1, let node = header.node else { return }
            for property in node.properties() {
                if let child = node.get(property: property) { count(child) }
            }
        }
        count(state)
        return counts
    }

    /// A node on `none` syncs a chain whose blocks pay and spend, restarts
    /// and keeps validating. Between blocks it holds only what the last
    /// execution touched: no older block's state, and nothing a block read
    /// once that block has executed.
    func testANodeOnNoneSyncsAndKeepsValidatingHoldingNoState() async throws {
        let (payer, payee): (Key, Key) = (CryptoUtils.generateKeyPair(), CryptoUtils.generateKeyPair())
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(payer))])
        let producer = try host(keyByte: 0xbc)
        let (producerRuntime, _) = try await start(producer)
        var nonce: UInt64 = 0
        func produce(_ count: Int, paying: Bool = true) async throws -> [String] {
            var blocks: [String] = []
            for _ in 0..<count {
                if paying {
                    _ = try await producerRuntime.submitTransaction(SubmitTransactionRequest(
                        transaction: try transaction(payer, nonce: nonce, moves: [(address(payer), -2), (address(payee), 1)])
                    ))
                    nonce += 1
                }
                blocks.append(try BlockHeader(node: try await producerRuntime.mineBlock(paid)).rawCID)
            }
            return blocks
        }
        var blocks = try await produce(2, paying: false)
        blocks += try await produce(6)

        let node = try host(keyByte: 0xbd, peers: [producer.endpoint], state: .none)
        func holdsNoState(_ runtime: NodeRuntime, _ storage: NodeStorage, through tip: String) async throws {
            try await eventually("the node executes \(tip.suffix(6))") { runtime.published.value?.actOnTip == tip }
            // The tip is published within the step that executed it; what it
            // read is let go of at the end of that step.
            try await eventually("nothing a block read is held once it has executed") {
                (try? await storage.broker.retainedScopes(prefix: storage.scopes.chain + ":reads:"))?.isEmpty == true
            }
            // An older block's state is let go of behind the loop, so it
            // can still be held when the tip is published.
            let older = Array(blocks.dropLast())
            try await eventually("an older block's state is not held") {
                for block in older where try await stateNodes(of: block, in: storage) != nil { return false }
                return true
            }
        }
        do {
            let (runtime, storage) = try await start(node)
            try await holdsNoState(runtime, storage, through: try XCTUnwrap(blocks.last))
            await runtime.stop()
        }
        blocks += try await produce(3)
        let (runtime, storage) = try await start(node)
        try await holdsNoState(runtime, storage, through: try XCTUnwrap(blocks.last))
        let balance = await producerRuntime.reads.account(owner: address(payee), blockCID: try XCTUnwrap(blocks.last))?.balance
        XCTAssertEqual(balance, 9, "the chain the node validated pays and spends")
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// A node on `none` follows a chain whose blocks delete keys and empty
    /// accounts: a deletion merges a node's neighbour into its parent, and
    /// the neighbour, which no block's read set names, is read from a peer.
    func testANodeOnNoneFollowsBlocksThatDeleteState() async throws {
        let miner: Key = CryptoUtils.generateKeyPair()
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(miner))])
        let producer = try host(keyByte: 0xc4)
        let (producerRuntime, _) = try await start(producer)
        var nonce: UInt64 = 0
        var payees: [Key] = []
        var tip = try BlockHeader(node: try await producerRuntime.mineBlock(paid)).rawCID
        tip = try BlockHeader(node: try await producerRuntime.mineBlock(paid)).rawCID
        for round in 0..<40 {
            let payee: Key = CryptoUtils.generateKeyPair()
            payees.append(payee)
            var actions = [Action(key: "k\(round)", oldValue: nil, newValue: "v\(round)")]
            if round >= 3 { actions.append(Action(key: "k\(round - 3)", oldValue: "v\(round - 3)", newValue: nil)) }
            _ = try await producerRuntime.submitTransaction(SubmitTransactionRequest(transaction: try transaction(
                miner, nonce: nonce, moves: [(address(miner), -4), (address(payee), 3)], actions: actions
            )))
            nonce += 1
            if round >= 4, round % 4 == 0 {
                // An earlier payee spends all it has.
                let drained = payees[round - 4]
                _ = try await producerRuntime.submitTransaction(SubmitTransactionRequest(
                    transaction: try transaction(drained, nonce: 0, moves: [(address(drained), -3), (address(miner), 2)])
                ))
            }
            tip = try BlockHeader(node: try await producerRuntime.mineBlock(paid)).rawCID
        }
        XCTAssertEqual(producerRuntime.published.value?.mempoolCount, 0)

        let node = try host(keyByte: 0xc5, peers: [producer.endpoint], state: .none)
        let (runtime, _) = try await start(node)
        try await eventually("the node on none executes every block") { runtime.published.value?.actOnTip == tip }
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// A fresh node syncs from a peer on `recent` that let go of its older
    /// blocks' states. It fetches each block's content only and derives
    /// each pre-state by executing the parent, as Bitcoin's initial block
    /// download does: no body waits on a state no peer holds any more.
    func testAFreshNodeSyncsFromAPeerThatLetGoOfOldStatesWithoutWaiting() async throws {
        let (payer, payee): (Key, Key) = (CryptoUtils.generateKeyPair(), CryptoUtils.generateKeyPair())
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(payer))])
        let producer = try host(keyByte: 0xe4, state: .recent, stateWindow: 2)
        let (producerRuntime, producerStorage) = try await start(producer)
        _ = try await producerRuntime.mineBlock(paid)
        var blocks: [String] = []
        for nonce in 0..<UInt64(24) {
            // Each block reads and writes the payer's account.
            _ = try await producerRuntime.submitTransaction(SubmitTransactionRequest(
                transaction: try transaction(payer, nonce: nonce, moves: [(address(payer), -2), (address(payee), 1)])
            ))
            blocks.append(try BlockHeader(node: try await producerRuntime.mineBlock(paid)).rawCID)
        }
        let tip = try XCTUnwrap(blocks.last)
        let early = try await stateNodes(of: blocks[2], in: producerStorage)
        XCTAssertNil(early, "the producer let go of an early block's state")

        let node = try host(keyByte: 0xe5, peers: [producer.endpoint], state: .recent)
        let (runtime, _) = try await start(node)
        var waits: Set<String> = []
        try await eventually("the fresh node executes every block", within: .seconds(20)) {
            if let waiting = await runtime.status().waiting { waits.insert(waiting) }
            return runtime.published.value?.actOnTip == tip
        }
        XCTAssertEqual(waits, [], "no body waited")
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// State is a cache: a node of the tip's state this store lost (the
    /// account tree's root, which every account read goes through) is read
    /// from a peer when a submitted transaction's preflight needs it, and
    /// the transaction is pooled.
    func testAPreflightReadsWhatTheStoreLostFromAPeer() async throws {
        let payer: Key = CryptoUtils.generateKeyPair()
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(payer))])
        let producer = try host(keyByte: 0xc8)
        let (producerRuntime, _) = try await start(producer)
        var tip = ""
        for _ in 0..<3 { tip = try BlockHeader(node: try await producerRuntime.mineBlock(paid)).rawCID }

        var node = try host(keyByte: 0xc9, peers: [producer.endpoint], state: .recent)
        do {
            let (runtime, storage) = try await start(node)
            try await eventually("the node executes the producer's blocks") { runtime.published.value?.actOnTip == tip }
            await runtime.stop()
            let fact = try await storage.store.blockFact(tip, at: ["Nexus"])
            let state = try await LatticeStateHeader(rawCID: try XCTUnwrap(fact?.postStateCID))
                .resolve(fetcher: storage.localFetcher(.anyChain))
            let accounts = try XCTUnwrap(state.node).accountState.rawCID
            try lose(storage, accounts)
            XCTAssertFalse(held(storage, accounts), "the store lost the account tree's root")
        }
        node = try host(keyByte: 0xc9, peers: [producer.endpoint], storageDirectory: node.configuration.storagePath, state: .recent)
        let (runtime, _) = try await start(node)
        try await eventually("the node is at the tip with a peer") {
            runtime.published.value?.actOnTip == tip && runtime.peerCount > 0
        }
        let response = try await runtime.submitTransaction(SubmitTransactionRequest(
            transaction: try transaction(payer, nonce: 0, moves: [(address(payer), -1)])
        ))
        XCTAssertEqual(response.mempoolCount, 1, "the transaction is pooled")
    }


    /// Whether the chain's state is `tip`'s, read whole from this node
    /// alone, with nothing kept for older states more than `window` blocks
    /// below it.
    private func settled(
        _ storage: NodeStorage, at tip: String, path: [String] = ["Nexus"], window: UInt64 = .max
    ) async throws -> Bool {
        try await storage.statesHeld(at: path, window: window)?.tip == tip
    }

    /// Whether this node holds the state node `cid` of the chain at `path`.
    private func held(_ storage: NodeStorage, _ cid: String, at path: [String] = ["Nexus"]) -> Bool {
        storage.store.stateNode(cid, chains: [path]) != nil
    }

    /// The state node `cid` is lost from this store, as a damaged disk
    /// loses it.
    private func lose(_ storage: NodeStorage, _ cid: String) throws {
        let key: NodeSQLiteValue = standardCIDDigest(cid).map { .blob(Data($0)) } ?? .text(cid)
        for table in ["state_nodes", "state_recent"] {
            try storage.store.reads.execute("DELETE FROM \(table) WHERE cid = ?1", params: [key])
        }
    }

    /// A miner on `recent` with a window of 3 whose blocks pay it keeps the
    /// states of its last 3 blocks, its tip's counted, so a reorganisation
    /// within them is undone from this store alone, and lets go of older
    /// ones as its tip moves. The facts stay.
    func testRecentKeepsTheStatesOfTheLastWindowOfBlocks() async throws {
        let miner: Key = CryptoUtils.generateKeyPair()
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(miner))])
        let node = try host(keyByte: 0xd0, state: .recent, stateWindow: 3)
        let (runtime, storage) = try await start(node)
        var blocks: [String] = []
        for _ in 0..<8 { blocks.append(try BlockHeader(node: try await runtime.mineBlock(paid)).rawCID) }
        XCTAssertEqual(runtime.published.value?.actOnHeight, 8)
        try await eventually("the state is the tip's", passes: runtime) { try await self.settled(storage, at: blocks[7], window: 3) }
        await runtime.stop()
        for (offset, block) in blocks.enumerated() {
            let state = try await stateNodes(of: block, in: storage)
            // blocks[offset] is at height offset + 1.
            if offset + 1 >= 6 {
                XCTAssertNotNil(state, "the state of height \(offset + 1) is held")
            } else {
                XCTAssertNil(state, "the state of height \(offset + 1) went")
            }
        }
        let facts = try await storage.store.storedFacts(at: ["Nexus"]).facts
        XCTAssertEqual(facts.filter { if case .block = $0 { true } else { false } }.count, 9)
    }

    /// A producer keeping all state whose first block pays `payer` and
    /// whose next 8 pay no one: the payer's account is written at height 1
    /// and no later block touches it. Returns the producer, its runtime,
    /// and its tip.
    private func produceAnAccountPaidOnce(
        keyByte: UInt8, payer: Key
    ) async throws -> (host: TestNode, runtime: NodeRuntime, tip: String) {
        let producer = try host(keyByte: keyByte)
        let (runtime, _) = try await start(producer)
        _ = try await runtime.mineBlock(MiningTemplateRequest(
            recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(payer))]
        ))
        var tip = ""
        for _ in 0..<8 { tip = try BlockHeader(node: try await runtime.mineBlock()).rawCID }
        return (producer, runtime, tip)
    }

    /// A node on `recent` with a window of 2 keeps the whole current state:
    /// an account paid at height 1 and untouched by the 8 blocks after is
    /// still held, its block far below the window, after the store is
    /// swept. With no peer at all, the node answers a read of that account
    /// and pools a transaction that spends from it.
    func testRecentKeepsStateNoRecentBlockTouchedAndServesItWithNoPeers() async throws {
        let payer: Key = CryptoUtils.generateKeyPair()
        let (producer, producerRuntime, tip) = try await produceAnAccountPaidOnce(keyByte: 0xd1, payer: payer)
        let produced = await producerRuntime.reads.account(owner: address(payer), blockCID: tip)?.balance
        let paid = try XCTUnwrap(produced)
        XCTAssertGreaterThan(paid, 0)

        let node = try host(keyByte: 0xd2, peers: [producer.endpoint], state: .recent, stateWindow: 2)
        do {
            let (runtime, storage) = try await start(node)
            try await eventually("the node executes the producer's blocks") { runtime.published.value?.actOnTip == tip }
            try await eventually("the state is the tip's", passes: runtime) { try await self.settled(storage, at: tip, window: 2) }
            await runtime.stop()
            _ = try await storage.broker.sweep()
            let whole = try await stateNodes(of: tip, in: storage)
            XCTAssertNotNil(whole, "the tip's whole state is held")
        }
        await producerRuntime.stop()
        let alone = try host(keyByte: 0xd2, storageDirectory: node.configuration.storagePath, state: .recent, stateWindow: 2)
        let (runtime, _) = try await start(alone)
        try await eventually("the node is at the tip") { runtime.published.value?.actOnTip == tip }
        XCTAssertEqual(runtime.peerCount, 0)
        let read = await runtime.reads.account(owner: address(payer), blockCID: tip)?.balance
        XCTAssertEqual(read, paid, "the account is read from this store")
        let response = try await runtime.submitTransaction(SubmitTransactionRequest(
            transaction: try transaction(payer, nonce: 0, moves: [(address(payer), -1)])
        ))
        XCTAssertEqual(response.mempoolCount, 1, "the transaction is checked against this store's state, and pooled")
        await runtime.stop()
    }

    /// What a block replaced goes once its state leaves the window: on a
    /// miner on `recent` with a window of 3 whose blocks pay it, the
    /// account tree block 2 produced, which block 3 replaced and the tip's
    /// state does not hold, is held while the tip is 4 (the window is 2 to
    /// 4) and gone at 5, while the tip's whole state stays.
    func testRecentLetsGoOfWhatABlockReplacedAWindowLater() async throws {
        let miner: Key = CryptoUtils.generateKeyPair()
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(miner))])
        let node = try host(keyByte: 0xdc, state: .recent, stateWindow: 3)
        let (runtime, storage) = try await start(node)
        var blocks: [String] = []
        for _ in 0..<4 { blocks.append(try BlockHeader(node: try await runtime.mineBlock(paid)).rawCID) }
        let fact = try await storage.store.blockFact(blocks[1], at: ["Nexus"])
        let state = try await LatticeStateHeader(rawCID: try XCTUnwrap(fact?.postStateCID)).resolve(fetcher: storage.localFetcher(.anyChain))
        let replaced = try XCTUnwrap(state.node).accountState.rawCID
        let tipState = try await stateNodes(of: blocks[3], in: storage)
        XCTAssertNil(tipState?[replaced], "the tip's state does not hold block 2's account tree")
        try await eventually("the state is 4's", passes: runtime) { try await self.settled(storage, at: blocks[3]) }
        XCTAssertTrue(held(storage, replaced), "the tip is 4: block 2's state is in the window, and held")
        let tip = try BlockHeader(node: try await runtime.mineBlock(paid)).rawCID
        try await eventually("the state is 5's", passes: runtime) { try await self.settled(storage, at: tip) }
        XCTAssertFalse(held(storage, replaced), "the tip is 5: block 2's state left the window, and went")
        await runtime.stop()
    }

    /// A node that sits in two places of the state stays until both are
    /// replaced. Keys `ax`, `bx` hold `v`, and `ay`, `by` hold `w`: the
    /// leaf `x` holding `v` sits under `a` and under `b`. Updating `ax`
    /// leaves it in one place, and it is held a window later; updating `bx`
    /// leaves it in none, and it goes a window after that.
    func testRecentKeepsANodeInTwoPlacesUntilBothAreReplaced() async throws {
        let miner: Key = CryptoUtils.generateKeyPair()
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(miner))])
        let node = try host(keyByte: 0xdd, state: .recent, stateWindow: 2)
        let (runtime, storage) = try await start(node)
        var nonce: UInt64 = 0
        @discardableResult
        func mine(_ actions: [Action] = []) async throws -> String {
            if !actions.isEmpty {
                _ = try await runtime.submitTransaction(SubmitTransactionRequest(
                    transaction: try transaction(miner, nonce: nonce, moves: [(address(miner), -1)], actions: actions)
                ))
                nonce += 1
            }
            let tip = try BlockHeader(node: try await runtime.mineBlock(paid)).rawCID
            try await eventually("the state is the tip's", passes: runtime) { try await self.settled(storage, at: tip) }
            return tip
        }
        try await mine()
        let written = try await mine([
            Action(key: "ax", oldValue: nil, newValue: "v"), Action(key: "ay", oldValue: nil, newValue: "w"),
            Action(key: "bx", oldValue: nil, newValue: "v"), Action(key: "by", oldValue: nil, newValue: "w"),
        ])
        let leaf = try VolumeRadixHeaderImpl<String>(node: VolumeRadixNodeImpl<String>(prefix: "x", value: "v", children: [:])).rawCID
        let places = try await stateNodes(of: written, in: storage)?[leaf]
        XCTAssertEqual(places, 2, "the leaf sits in two places of block 2's state")
        try await mine([Action(key: "ax", oldValue: "v", newValue: "v2")])
        try await mine()
        try await mine()
        XCTAssertTrue(held(storage, leaf), "in one place still, the leaf is held a window later")
        try await mine([Action(key: "bx", oldValue: "v", newValue: "v2")])
        try await mine()
        try await mine()
        XCTAssertFalse(held(storage, leaf), "in no place, the leaf went a window later")
        await runtime.stop()
    }

    /// A store that lost its chain's state, as a damaged disk loses it,
    /// fills it from a peer at its next start: its facts say where its tip
    /// is, the move there lacks every node, and what it reads is checked
    /// and kept, so the state is the tip's and the node answers a read of
    /// an account no recent block touched with no peer left.
    func testAStoreThatLostItsStateFillsItFromAPeer() async throws {
        let payer: Key = CryptoUtils.generateKeyPair()
        let (producer, producerRuntime, tip) = try await produceAnAccountPaidOnce(keyByte: 0xda, payer: payer)
        let produced = await producerRuntime.reads.account(owner: address(payer), blockCID: tip)?.balance
        let paid = try XCTUnwrap(produced)
        let node = try host(keyByte: 0xdb, peers: [producer.endpoint], state: .recent, stateWindow: 2)
        do {
            let (runtime, storage) = try await start(node)
            try await eventually("the state is the tip's", passes: runtime) { try await self.settled(storage, at: tip) }
            await runtime.stop()
            for table in ["state_nodes", "state_recent", "state_tips"] {
                try storage.store.reads.execute("DELETE FROM \(table)")
            }
            let whole = try await stateNodes(of: tip, in: storage)
            XCTAssertNil(whole, "the store lost the state")
        }
        do {
            let (runtime, storage) = try await start(node)
            try await eventually("the state is filled from the peer and is the tip's", passes: runtime) {
                try await self.settled(storage, at: tip, window: 2)
            }
            await runtime.stop()
        }
        await producerRuntime.stop()
        let alone = try host(keyByte: 0xdb, storageDirectory: node.configuration.storagePath, state: .recent, stateWindow: 2)
        let (runtime, _) = try await start(alone)
        try await eventually("the node is at the tip") { runtime.published.value?.actOnTip == tip }
        let read = await runtime.reads.account(owner: address(payer), blockCID: tip)?.balance
        XCTAssertEqual(read, paid, "the account is read from this store")
        await runtime.stop()
    }

    /// Two producers' chains from genesis, a shorter and a longer: each
    /// block pays `payee`.
    private func produce(_ keyByte: UInt8, paying payee: Key, _ count: Int) async throws -> (TestNode, NodeRuntime, [String]) {
        let producer = try host(keyByte: keyByte)
        let (runtime, _) = try await start(producer)
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(payee))])
        var blocks: [String] = []
        for _ in 0..<count { blocks.append(try BlockHeader(node: try await runtime.mineBlock(paid)).rawCID) }
        return (producer, runtime, blocks)
    }

    /// A reorg deeper than the window: a node on `recent` with a window of
    /// 2 that followed one producer's 4 blocks moves to another's 7 from
    /// genesis. The fork is below what it kept, so what it lacks of the new
    /// tip's state is read from the peer: it ends holding that chain's whole
    /// current state, and, a window past the move, none of the shorter
    /// chain's.
    func testAReorgDeeperThanTheWindowResyncs() async throws {
        let (first, second): (Key, Key) = (CryptoUtils.generateKeyPair(), CryptoUtils.generateKeyPair())
        let (shorter, shorterRuntime, abandoned) = try await produce(0xde, paying: first, 4)
        let (longer, longerRuntime, adopted) = try await produce(0xdf, paying: second, 7)

        var node = try host(keyByte: 0xe0, peers: [shorter.endpoint], state: .recent, stateWindow: 2)
        let counted: String
        do {
            let (runtime, storage) = try await start(node)
            try await eventually("the node follows the shorter chain") { runtime.published.value?.actOnTip == abandoned[3] }
            try await eventually("the state is its tip's", passes: runtime) { try await self.settled(storage, at: abandoned[3]) }
            await runtime.stop()
            let fact = try await storage.store.blockFact(abandoned[3], at: ["Nexus"])
            let state = try await LatticeStateHeader(rawCID: try XCTUnwrap(fact?.postStateCID)).resolve(fetcher: storage.localFetcher(.anyChain))
            counted = try XCTUnwrap(state.node).accountState.rawCID
        }
        await shorterRuntime.stop()
        node = try host(
            keyByte: 0xe0, peers: [longer.endpoint], storageDirectory: node.configuration.storagePath,
            state: .recent, stateWindow: 2
        )
        let (runtime, storage) = try await start(node)
        try await eventually("the node moves to the longer chain") { runtime.published.value?.actOnTip == adopted[6] }
        // What the move replaced is kept a window past the height it moved
        // at, which is anywhere up to 7 as the blocks come: a window on.
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(second))])
        var tip = adopted[6]
        for _ in 0..<2 { tip = try BlockHeader(node: try await longerRuntime.mineBlock(paid)).rawCID }
        try await eventually("the node follows the longer chain") { runtime.published.value?.actOnTip == tip }
        try await eventually("the state is its tip's", passes: runtime) {
            try await self.settled(storage, at: tip, window: 2)
        }
        await runtime.stop()
        await longerRuntime.stop()
        XCTAssertFalse(held(storage, counted), "the shorter chain's state went")
    }

    /// A reorg within the window is undone from this store alone: a node
    /// on `recent` follows a producer to 3, mines 4' and 5' alone, then
    /// meets the producer's longer chain to 9. Its state is 9's, and the
    /// abandoned branch's states, within the window, are still read whole
    /// from this node, as is the fork point's.
    func testAReorgWithinTheWindowIsUndone() async throws {
        let forked = try await forkedStore(keyBytes: (0xe1, 0xe2), window: 50)
        let at = try await forked.storage.statesHeld(at: ["Nexus"], window: 50)?.tip
        XCTAssertEqual(at, forked.main.last)
        for block in [forked.main[3], forked.fork[0], forked.fork[1]] + forked.main[4...] {
            let state = try await stateNodes(of: block, in: forked.storage)
            XCTAssertNotNil(state, "a state within the window is held")
        }
    }

    /// One store holding two forks' executed blocks, every node of them
    /// kept by a window wider than both: a producer's chain `main` (genesis,
    /// then 9 blocks) and `fork` (4' and 5', from main's 3), which the node
    /// mined alone before meeting the producer's longer chain again. Both
    /// write keys and pay. The runtimes are stopped.
    private func forkedStore(
        keyBytes: (UInt8, UInt8), window: UInt64
    ) async throws -> (storage: NodeStorage, main: [String], fork: [String]) {
        let miner: Key = CryptoUtils.generateKeyPair()
        let producer = try host(keyByte: keyBytes.0)
        let (producerRuntime, _) = try await start(producer)
        let genesis = try XCTUnwrap(producerRuntime.published.value?.actOnTip)
        func mine(_ runtime: NodeRuntime, nonce: UInt64?, _ actions: [Action], paying payee: Key) async throws -> String {
            if let nonce {
                _ = try await runtime.submitTransaction(SubmitTransactionRequest(transaction: try transaction(
                    miner, nonce: nonce, moves: [(address(miner), -2), (address(CryptoUtils.generateKeyPair()), 1)], actions: actions
                )))
            }
            return try BlockHeader(node: try await runtime.mineBlock(MiningTemplateRequest(
                recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(payee))]
            ))).rawCID
        }
        var main = [genesis]
        main.append(try await mine(producerRuntime, nonce: nil, [], paying: miner))
        main.append(try await mine(producerRuntime, nonce: 0, [
            Action(key: "abc", oldValue: nil, newValue: "1"), Action(key: "abd", oldValue: nil, newValue: "1"),
            Action(key: "xbc", oldValue: nil, newValue: "1"), Action(key: "a", oldValue: nil, newValue: "1"),
        ], paying: miner))
        main.append(try await mine(producerRuntime, nonce: 1, [
            Action(key: "abe", oldValue: nil, newValue: "1"), Action(key: "ab", oldValue: nil, newValue: "1"),
        ], paying: miner))

        let node = try host(keyByte: keyBytes.1, peers: [producer.endpoint], state: .recent, stateWindow: 50)
        do {
            let (runtime, storage) = try await start(node)
            try await eventually("the node executes the producer's 3 blocks") { runtime.published.value?.actOnTip == main[3] }
            try await eventually("the state is 3's", passes: runtime) { try await self.settled(storage, at: main[3]) }
            await runtime.stop()
        }
        var fork: [String] = []
        do {
            let alone = try host(
                keyByte: keyBytes.1, storageDirectory: node.configuration.storagePath, state: .recent, stateWindow: window
            )
            let (runtime, storage) = try await start(alone)
            fork.append(try await mine(runtime, nonce: 2, [
                Action(key: "abd", oldValue: "1", newValue: nil), Action(key: "f1", oldValue: nil, newValue: "1"),
            ], paying: CryptoUtils.generateKeyPair()))
            fork.append(try await mine(runtime, nonce: 3, [
                Action(key: "abc", oldValue: "1", newValue: "2"), Action(key: "f2", oldValue: nil, newValue: "1"),
            ], paying: CryptoUtils.generateKeyPair()))
            try await eventually("the state is 5''s", passes: runtime) { try await self.settled(storage, at: fork[1]) }
            await runtime.stop()
        }
        main.append(try await mine(producerRuntime, nonce: 2, [
            Action(key: "abe", oldValue: "1", newValue: nil), Action(key: "abc", oldValue: "1", newValue: nil),
        ], paying: miner))
        main.append(try await mine(producerRuntime, nonce: 3, [
            Action(key: "abc", oldValue: nil, newValue: "1"), Action(key: "xbc", oldValue: "1", newValue: "2"),
        ], paying: miner))
        main.append(try await mine(producerRuntime, nonce: 4, [
            Action(key: "ab", oldValue: "1", newValue: nil), Action(key: "a", oldValue: "1", newValue: nil),
        ], paying: miner))
        main.append(try await mine(producerRuntime, nonce: nil, [], paying: miner))
        main.append(try await mine(producerRuntime, nonce: 5, [Action(key: "abd", oldValue: "1", newValue: "3")], paying: miner))
        main.append(try await mine(producerRuntime, nonce: nil, [], paying: miner))
        let rejoined = try host(
            keyByte: keyBytes.1, peers: [producer.endpoint], storageDirectory: node.configuration.storagePath,
            state: .recent, stateWindow: window
        )
        let (runtime, storage) = try await start(rejoined)
        try await eventually("the node moves to the producer's chain") { runtime.published.value?.actOnTip == main[9] }
        try await eventually("the state is 9's", passes: runtime) { try await self.settled(storage, at: main[9]) }
        await runtime.stop()
        await producerRuntime.stop()
        return (storage, main, fork)
    }

    /// A node that kept all state moves to `recent`: its state is its
    /// tip's with no new block and no peer.
    func testANodeMovingToRecentSyncsAtItsTip() async throws {
        let (producer, producerRuntime, blocks) = try await produce(0xa1, paying: CryptoUtils.generateKeyPair(), 5)
        var node = try host(keyByte: 0xa2, peers: [producer.endpoint])
        do {
            let (runtime, _) = try await start(node)
            try await eventually("the node follows the producer") { runtime.published.value?.actOnTip == blocks[4] }
            await runtime.stop()
        }
        await producerRuntime.stop()
        node = try host(keyByte: 0xa2, storageDirectory: node.configuration.storagePath, state: .recent, stateWindow: 4)
        let (runtime, storage) = try await start(node)
        try await eventually("the state is the tip's") { try await self.settled(storage, at: blocks[4]) }
        await runtime.stop()
    }

    /// A child chain behaves as Nexus does: a node hosting Nexus/Alpha on
    /// `recent` with a window of 2 keeps Alpha's last 2 heights and its
    /// whole current state. After its store is swept, with no peer, it
    /// answers a read of an account Alpha paid long ago and pools an Alpha
    /// transaction spending from it. A chain no longer hosted keeps no
    /// state.
    func testAChildChainOnRecentKeepsItsWindowAndItsWholeCurrentState() async throws {
        let payer: Key = CryptoUtils.generateKeyPair()
        let producer = try host(keyByte: 0xd5, hosted: true)
        let (producerRuntime, _) = try await start(producer)
        // The first block carries Alpha's genesis, which pays no one: the
        // payer is paid by Alpha's second block, and no later one.
        // Each Alpha block executes before the next template is built, so
        // each Nexus block carries one.
        for round in 0..<9 {
            let before = await producerRuntime.levelReads[Self.alpha]?.readSnapshot().height
            _ = try await producerRuntime.mineBlock(MiningTemplateRequest(recipients: [
                MiningRecipient(chainPath: ["Nexus"], address: address(CryptoUtils.generateKeyPair())),
                MiningRecipient(chainPath: Self.alpha, address: round == 1 ? address(payer) : address(CryptoUtils.generateKeyPair())),
            ]))
            try await eventually("the producer's Alpha executes the block it carried") {
                let height = await producerRuntime.levelReads[Self.alpha]?.readSnapshot().height
                return height.map { h in before.map { h > $0 } ?? true } ?? false
            }
        }
        let produced = await producerRuntime.levelReads[Self.alpha]?.readSnapshot()
        let (alphaTip, alphaHeight) = (try XCTUnwrap(produced?.tipCID), try XCTUnwrap(produced?.height))
        XCTAssertGreaterThan(alphaHeight, 3, "Alpha grew past the window")
        let paidRead = await producerRuntime.levelReads[Self.alpha]?.account(owner: address(payer), blockCID: alphaTip)
        let paid = try XCTUnwrap(paidRead?.balance)
        XCTAssertGreaterThan(paid, 0)

        let node = try host(keyByte: 0xd6, peers: [producer.endpoint], state: .recent, stateWindow: 2, hosted: true)
        do {
            let (runtime, storage) = try await start(node)
            try await eventually("the node executes Alpha's tip") {
                await runtime.levelReads[Self.alpha]?.readSnapshot().tipCID == alphaTip
            }
            try await eventually("Alpha's state is its tip's, with only its window kept", passes: runtime) {
                try await self.settled(storage, at: alphaTip, path: Self.alpha, window: 2)
            }
            await runtime.stop()
            _ = try await storage.broker.sweep()
        }
        await producerRuntime.stop()
        let alone = try host(keyByte: 0xd6, storageDirectory: node.configuration.storagePath, state: .recent, stateWindow: 2, hosted: true)
        let (runtime, storage) = try await start(alone)
        try await eventually("the node is at Alpha's tip") {
            await runtime.levelReads[Self.alpha]?.readSnapshot().tipCID == alphaTip
        }
        XCTAssertEqual(runtime.peerCount, 0)
        let read = await runtime.levelReads[Self.alpha]?.account(owner: address(payer), blockCID: alphaTip)?.balance
        XCTAssertEqual(read, paid, "Alpha's account is read from this store")
        let response = try await runtime.submitTransaction(SubmitTransactionRequest(
            transaction: try transaction(payer, nonce: 0, moves: [(address(payer), -1)], chainPath: Self.alpha)
        ))
        XCTAssertEqual(response.mempoolCount, 1, "the Alpha transaction is checked against this store's state, and pooled")
        let file = node.configuration.storagePath.appendingPathComponent("volumes")
            .appendingPathComponent(VolumeStores.fileName(Self.alpha))
        try await runtime.host([])
        // A chain no longer hosted keeps no store and no state, once none
        // of its jobs runs.
        try await eventually("Alpha's store and state go") {
            storage.stores.opened(at: Self.alpha) == nil && !FileManager.default.fileExists(atPath: file.path)
                && (try? storage.store.stateTips()[Self.alpha]) == nil
        }
        await runtime.stop()
    }

    /// A node on `recent` keeps the spec and the policy module of a child
    /// chain it read them for while it hosts the chain, not only while one
    /// block executes: with no peer they are still held. A chain no longer
    /// hosted lets them go.
    func testRecentKeepsAChildsSpecAndPolicyModulesWhileItIsHosted() async throws {
        let module = policyModule(verdict: 1)
        let moduleCID = try WasmPolicyModuleHeader(node: WasmPolicyModule(bytes: module)).rawCID
        let spec = ChainSpec(
            maxNumberOfTransactionsPerBlock: 100, maxStateGrowth: 100_000, premine: 0,
            targetBlockTime: 1_000, initialReward: 10, halvingInterval: 10_000, halfLife: 10,
            wasmPolicies: [WasmPolicyRef(moduleCID: moduleCID, scope: .transaction)]
        )
        let specCID = try VolumeImpl<ChainSpec>(node: spec).rawCID
        let producer = try host(keyByte: 0xd7, hosted: true, alphaSpec: spec, policyModules: [module])
        let (producerRuntime, _) = try await start(producer)
        for _ in 0..<5 {
            let before = await producerRuntime.levelReads[Self.alpha]?.readSnapshot().height
            _ = try await producerRuntime.mineBlock(MiningTemplateRequest(recipients: [
                MiningRecipient(chainPath: ["Nexus"], address: address(CryptoUtils.generateKeyPair())),
                MiningRecipient(chainPath: Self.alpha, address: address(CryptoUtils.generateKeyPair())),
            ]))
            try await eventually("the producer's Alpha executes the block it carried") {
                let height = await producerRuntime.levelReads[Self.alpha]?.readSnapshot().height
                return height.map { h in before.map { h > $0 } ?? true } ?? false
            }
        }
        let produced = await producerRuntime.levelReads[Self.alpha]?.readSnapshot()
        let alphaTip = try XCTUnwrap(produced?.tipCID)

        // The node is told Alpha's spec, not given its module.
        let node = try host(keyByte: 0xd8, peers: [producer.endpoint], state: .recent, stateWindow: 2, hosted: true, alphaSpec: spec)
        let (runtime, storage) = try await start(node)
        try await eventually("the node executes Alpha's tip") {
            await runtime.levelReads[Self.alpha]?.readSnapshot().tipCID == alphaTip
        }
        try await eventually("nothing a block read is held once it has executed") {
            (try? await storage.broker.retainedScopes(prefix: storage.scopes.readsPrefix))?.isEmpty == true
        }
        await producerRuntime.stop()
        _ = try await storage.broker.sweep()
        let rules = try await storage.broker.retainedRoots(scope: storage.scopes.rules(at: Self.alpha))
        XCTAssertTrue(rules.contains(moduleCID), "the policy module is kept for the chain")
        XCTAssertTrue(rules.contains(specCID), "and its spec")
        let held = await storage.broker.hasVolume(root: moduleCID)
        XCTAssertTrue(held, "the module is held with no peer")
        let nexusRules = try await storage.broker.retainedRoots(scope: storage.scopes.rules(at: ["Nexus"]))
        XCTAssertFalse(nexusRules.isEmpty, "Nexus keeps its spec too")

        try await runtime.host([])
        try await eventually("a chain no longer hosted keeps no store, and no rules") {
            storage.stores.opened(at: Self.alpha) == nil
        }
        // Its data goes off the loop, after its store.
        try await eventually("its policy module goes") {
            _ = try await storage.broker.sweep()
            return await !storage.stores.anyChain.hasVolume(root: moduleCID)
        }
        await runtime.stop()
    }

    /// The default keeps the state of every block, under no window.
    func testANodeOnAllKeepsEveryState() async throws {
        let node = try host(keyByte: 0xb6)
        let (runtime, storage) = try await start(node)
        var blocks: [String] = []
        for _ in 0..<3 { blocks.append(try BlockHeader(node: try await runtime.mineBlock()).rawCID) }
        for block in blocks {
            let state = try await stateNodes(of: block, in: storage)
            XCTAssertNotNil(state)
        }
        await runtime.stop()
    }

    /// The window each setting gives a chain: 64 unless the operator sets
    /// one, for every chain or for one; one block on `none`; none on `all`.
    func testTheStateWindowIsTheOperatorsWithASaneDefault() throws {
        func configuration(_ state: StateRetention, _ windows: FinalityWindows = FinalityWindows()) throws -> NodeConfiguration {
            try NodeConfiguration(
                chainPath: ["Nexus"],
                storagePath: FileManager.default.temporaryDirectory,
                privateKeyHex: String(repeating: "d4", count: 32),
                listenPort: 1, rpcPort: 2, webSocket: .off,
                state: state, stateWindows: windows
            )
        }
        XCTAssertEqual(StateRetention(named: "tip"), .recent, "the earlier name")
        XCTAssertNil(StateRetention(named: "some"))
        XCTAssertEqual(try configuration(.recent).stateWindow(for: ["Nexus"]), 64)
        let set = try configuration(.recent, FinalityWindows(all: 10, byChain: [["Nexus", "Alpha"]: 500]))
        XCTAssertEqual(set.stateWindow(for: ["Nexus"]), 10)
        XCTAssertEqual(set.stateWindow(for: ["Nexus", "Alpha"]), 500)
        XCTAssertEqual(try configuration(.none, FinalityWindows(all: 10)).stateWindow(for: ["Nexus"]), 1)
        XCTAssertNil(try configuration(.all, FinalityWindows(all: 10)).stateWindow(for: ["Nexus"]))
    }
}

/// SplitMix64: the same walk on every run.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
