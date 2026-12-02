import Foundation
import Ivy
import Lattice
import LatticeNodeAPI
import LatticeNodeCore
import BenchVFS
import cashew
import XCTest
@testable import LatticeNode

/// A node keeping recent state and no bodies beyond its working set is
/// crashed below the storage interface: after a number of writes to its
/// files every write, sync and truncate fails (`BenchVFS`, SQLite's own
/// fault-injection shape), as in a process that died there. Swept over the
/// writes of its start, the blocks it follows and a chain it lets go of, the
/// crash lands in a persist, between it and the retention after it, in the
/// start's sweep and in a release. It starts again over the same store: it
/// follows its peer to the tip, its state is the tip's, it answers a read of
/// the tip's state, the transaction it acknowledged before the crash is
/// pooled or on the chain, and what the crash left kept is let go of: no
/// executed block's reads, no body but the tip's, no state below the window,
/// nothing of a chain no longer hosted.
final class RetentionCrashTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        XCTAssertEqual(bench_vfs_install(), 0)
    }

    /// The crash, for files under `directory`: after `writes` more writes.
    private enum Crash {
        static func after(_ writes: Int64, under directory: URL) {
            // SQLite opens the files by their real path, links resolved
            // (on macOS the temporary directory is under /private).
            let real = realpath(directory.path, nil).map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            } ?? directory.path
            bench_vfs_fail_after(real, writes)
        }

        static var came: Bool { bench_vfs_failed() != 0 }

        static func off() { bench_vfs_fail_off() }
    }

    private typealias Key = (privateKey: String, publicKey: String)

    private func address(_ key: Key) -> String { CryptoUtils.createAddress(from: key.publicKey) }

    private static let alpha = ["Nexus", "Alpha"]

    private func node(
        keyByte: UInt8, directory: URL, peers: [PeerEndpoint], state: StateRetention, bodies: BlockBodies,
        hosted: Bool = false
    ) throws -> (NodeConfiguration, IvyConfig, PeerEndpoint) {
        let node = try testNode(keyByte: keyByte, peers: peers, reusing: directory) {
            try NodeConfiguration(
                chainPath: ["Nexus"], storagePath: $0.storagePath,
                privateKeyHex: $0.privateKeyHex,
                listenPort: $0.listenPort, rpcPort: $0.rpcPort, webSocket: .off,
                peerSearchInterval: 600, blockBodies: bodies, state: state,
                hostedChildren: hosted ? [Self.alpha] : [],
                childSpecs: hosted ? [Self.alpha: StateWindowTests.alphaSpec] : [:],
                stateWindows: FinalityWindows(all: 2)
            )
        }
        return (node.configuration, node.overlay, node.endpoint)
    }

    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "lattice-node-crash-\(UUID().uuidString)", isDirectory: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func transaction(_ signer: Key, nonce: UInt64, paying payee: String) throws -> Transaction {
        let header = try HeaderImpl(node: TransactionBody(
            accountActions: [AccountAction(owner: address(signer), delta: -2), AccountAction(owner: payee, delta: 1)],
            actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [address(signer)], nonce: nonce, chainPath: ["Nexus"]
        ))
        return Transaction(
            signatures: [signer.publicKey: try XCTUnwrap(TransactionSigning.sign(
                bodyHeader: header, privateKeyHex: signer.privateKey
            ))],
            body: header
        )
    }

    func testACrashAtAnyWriteRecoversOnTheNextStart() async throws {
        // While the node starts.
        for writes: Int64 in [0, 2, 8, 30, 100] {
            try await crashAndRecover(afterWrites: writes, armedAtStart: true)
        }
        // While it follows blocks.
        for writes: Int64 in [0, 1, 2, 3, 5, 8, 13, 21, 34] {
            try await crashAndRecover(afterWrites: writes, armedAtStart: false)
        }
    }

    /// What the node keeps at `path` once its tip is `tip`: no reads of an
    /// executed block, no body of an executed block but the tip's and the
    /// genesis's, and no state below the window.
    private func keepsOnlyWhatItShould(_ storage: NodeStorage, tip: String, at path: [String] = ["Nexus"]) async throws -> Bool {
        let scopes = storage.scopes
        for scope in try await storage.broker.retainedScopes(prefix: scopes.readsPrefix) {
            guard let (at, cid) = scopes.block(named: scope, after: scopes.readsPrefix) else { continue }
            if at == path, try await storage.store.hasExecutedBlock(cid, at: at) { return false }
        }
        for cid in try storage.stores.opened(at: path)?.blocks() ?? [] where cid != tip {
            if try await storage.store.hasExecutedBlock(cid, at: path), !(try await storage.store.isGenesis(cid, at: path)) {
                return false
            }
        }
        return try await storage.statesHeld(at: path, window: 2) != nil
    }

    private func crashAndRecover(afterWrites writes: Int64, armedAtStart: Bool) async throws {
        let at = "\(armedAtStart ? "start" : "following"), \(writes) writes"
        let (payer, payee): (Key, Key) = (CryptoUtils.generateKeyPair(), CryptoUtils.generateKeyPair())
        let paid = MiningTemplateRequest(recipients: [MiningRecipient(chainPath: ["Nexus"], address: address(payer))])
        let producer = try node(keyByte: 0xc1, directory: directory(), peers: [], state: .all, bodies: .all)
        let producerStorage = try await NodeStorage.openWhenFree(configuration: producer.0)
        let producerRuntime = try await NodeRuntime.start(
            storage: producerStorage, configuration: producer.0, overlay: producer.1
        )
        var tip = ""
        func mine(_ count: Int) async throws {
            for _ in 0..<count { tip = try BlockHeader(node: try await producerRuntime.mineBlock(paid)).rawCID }
        }
        try await mine(3)

        let followerDirectory = directory()
        let follower = try node(
            keyByte: 0xc2, directory: followerDirectory, peers: [producer.2], state: .recent, bodies: .none
        )
        var acknowledged: String?
        defer { Crash.off() }
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: follower.0)
            if armedAtStart { Crash.after(writes, under: followerDirectory) }
            // A crash fail-stops the persist it lands in; the loop ends there.
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: follower.0, overlay: follower.1, failStop: { _ in }, observeJob: nil
            )
            if !armedAtStart {
                try await eventually("\(at): the follower reaches the tip") {
                    runtime.published.value?.actOnTip == tip
                }
                let submitted = try await runtime.submitTransaction(SubmitTransactionRequest(
                    transaction: try transaction(payer, nonce: 0, paying: address(payee))
                ))
                acknowledged = submitted.transactionCID
                Crash.after(writes, under: followerDirectory)
            }
            // A new block every 20 polls keeps the node writing: a start
            // that ends in fewer writes than armed, as one whose blocks
            // came in fewer batches does, crashes in what follows it.
            var polls = 0
            try await eventually("\(at): the crash comes", within: .seconds(60)) {
                if Crash.came { return true }
                polls += 1
                if polls % 20 == 0 {
                    try await mine(1)
                    runtime.inputs.yield(.maintenance)
                }
                return false
            }
            await runtime.stop()
        }
        Crash.off()

        try await mine(2)
        let storage = try await NodeStorage.openWhenFree(configuration: follower.0)
        let runtime = try await NodeRuntime.start(storage: storage, configuration: follower.0, overlay: follower.1)
        try await eventually(
            "\(at): after the restart the follower reaches the tip and its state is the tip's", passes: runtime,
            within: .seconds(60)
        ) {
            guard runtime.published.value?.actOnTip == tip,
                  try await storage.statesHeld(at: ["Nexus"], window: 2)?.tip == tip else { return false }
            return try await self.keepsOnlyWhatItShould(storage, tip: tip)
        }
        let account = await runtime.reads.account(owner: address(payer), blockCID: tip)
        XCTAssertNotNil(account, "\(at): the tip's state answers a read")
        if let acknowledged {
            try await eventually("\(at): the acknowledged transaction is pooled or on the chain") {
                let pooled = try await storage.localTransactions().contains { item in
                    (try? Mempool.cid(of: item.transaction)) == acknowledged
                }
                let onChain = await runtime.reads.account(owner: address(payee), blockCID: tip)?.balance == 1
                return pooled || onChain
            }
        }
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// A crash while a chain is let go: after its store went, before or
    /// while its facts go (its local and pooled transactions, its bundles,
    /// then its facts in one transaction). The next start, hosting Nexus
    /// alone, finishes it, and Nexus's state is still its tip's.
    func testACrashWhileAChainIsLetGoRecoversOnTheNextStart() async throws {
        for writes: Int64 in [0, 1, 2] {
            try await crashWhileUnhosting(afterWrites: writes)
        }
    }

    /// A release cut short after its first batch of a chain's rows (it
    /// drops them a few at a time), and the next start hosts the chain
    /// again: what the release left goes before its level starts, which
    /// syncs it again from peers to the producer's tip.
    func testAChainHostedAgainAfterItsReleaseWasCutShortSyncsAgain() async throws {
        try await crashWhileUnhosting(afterWrites: nil)
    }

    /// With no `writes`, the release is cut short after its first batch of
    /// Alpha's rows, two blocks', instead of by a crash.
    private func crashWhileUnhosting(afterWrites writes: Int64?) async throws {
        let boundary = writes.map { "letting Alpha go, \($0) writes" } ?? "Alpha's release cut short, hosted again"
        let producer = try node(keyByte: 0xc3, directory: directory(), peers: [], state: .all, bodies: .all, hosted: true)
        let producerStorage = try await NodeStorage.openWhenFree(configuration: producer.0)
        let producerRuntime = try await NodeRuntime.start(
            storage: producerStorage, configuration: producer.0, overlay: producer.1
        )
        // Each Alpha block executes before the next template is built, so
        // each Nexus block carries one.
        for _ in 0..<5 {
            let before = await producerRuntime.levelReads[Self.alpha]?.readSnapshot().height
            _ = try await producerRuntime.mineBlock(MiningTemplateRequest(recipients: [
                MiningRecipient(chainPath: ["Nexus"], address: address(CryptoUtils.generateKeyPair())),
                MiningRecipient(chainPath: Self.alpha, address: address(CryptoUtils.generateKeyPair())),
            ]))
            try await eventually("\(boundary): the producer's Alpha executes the block it carried") {
                let height = await producerRuntime.levelReads[Self.alpha]?.readSnapshot().height
                return height.map { h in before.map { h > $0 } ?? true } ?? false
            }
        }
        let produced = await producerRuntime.levelReads[Self.alpha]?.readSnapshot()
        let alphaTip = try XCTUnwrap(produced?.tipCID)
        let nexusTip = try XCTUnwrap(producerRuntime.published.value?.actOnTip)

        let followerDirectory = directory()
        let follower = try node(
            keyByte: 0xc4, directory: followerDirectory, peers: [producer.2], state: .recent, bodies: .none, hosted: true
        )
        defer { Crash.off() }
        do {
            let storage = try await NodeStorage.openWhenFree(configuration: follower.0)
            let runtime = try await NodeRuntime.start(
                storage: storage, configuration: follower.0, overlay: follower.1, failStop: { _ in }, observeJob: nil
            )
            // Maintenance lets no chain go: the start's let-go is still
            // what this checks.
            try await eventually("\(boundary): Alpha's state reaches its tip", passes: runtime, within: .seconds(60)) {
                try await storage.statesHeld(at: Self.alpha, window: 2)?.tip == alphaTip
            }
            if let writes {
                Crash.after(writes, under: followerDirectory)
                try await runtime.host([])
                let file = followerDirectory.appendingPathComponent("volumes")
                    .appendingPathComponent(VolumeStores.fileName(Self.alpha))
                // Its store goes first, then the crash stops the rest.
                try await eventually("\(boundary): the crash comes while Alpha is let go") { Crash.came }
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "\(boundary): its store went first")
                let facts = try await storage.store.chainPaths()
                XCTAssertTrue(facts.contains(Self.alpha), "\(boundary): its facts outlived the crash")
                await runtime.stop()
            } else {
                await runtime.stop()
                let first = try await storage.store.forget(Self.alpha, batch: 2)
                XCTAssertFalse(first.done, "\(boundary): Alpha holds more than one batch")
            }
        }
        Crash.off()
        guard writes != nil else {
            try await hostAgain(followerDirectory, producer: producer, alphaTip: alphaTip)
            await producerRuntime.stop()
            return
        }

        let alone = try node(keyByte: 0xc4, directory: followerDirectory, peers: [producer.2], state: .recent, bodies: .none)
        let storage = try await NodeStorage.openWhenFree(configuration: alone.0)
        let runtime = try await NodeRuntime.start(storage: storage, configuration: alone.0, overlay: alone.1)
        try await eventually(
            "\(boundary): after the restart Nexus is at its tip and its state is the tip's", passes: runtime,
            within: .seconds(60)
        ) {
            guard runtime.published.value?.actOnTip == nexusTip,
                  try await storage.statesHeld(at: ["Nexus"], window: 2)?.tip == nexusTip else { return false }
            guard try await storage.statesHeld(at: Self.alpha, window: 2) == nil else { return false }
            return try await !storage.store.chainPaths().contains(Self.alpha)
        }
        // A chain's store holds all it kept beside its state: its rules and
        // bodies; its facts and state went after it.
        let file = followerDirectory.appendingPathComponent("volumes")
            .appendingPathComponent(VolumeStores.fileName(Self.alpha))
        XCTAssertNil(storage.stores.opened(at: Self.alpha), "\(boundary): Alpha has no store open")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "\(boundary): nor a file")
        await runtime.stop()
        await producerRuntime.stop()
    }

    /// A start hosting Alpha again, where the release left it: it syncs
    /// again from the producer to its tip.
    private func hostAgain(
        _ directory: URL, producer: (NodeConfiguration, IvyConfig, PeerEndpoint), alphaTip: String
    ) async throws {
        let again = try node(keyByte: 0xc4, directory: directory, peers: [producer.2], state: .recent, bodies: .none, hosted: true)
        let storage = try await NodeStorage.openWhenFree(configuration: again.0)
        let runtime = try await NodeRuntime.start(storage: storage, configuration: again.0, overlay: again.1)
        let forgetting = try await storage.store.forgetting()
        XCTAssertFalse(forgetting.contains(Self.alpha), "the release finished before Alpha started")
        try await eventually("Alpha syncs again to its tip", passes: runtime, within: .seconds(60)) {
            try await storage.statesHeld(at: Self.alpha, window: 2)?.tip == alphaTip
        }
        await runtime.stop()
    }
}

extension NodeStorage {
    /// The state a chain's store holds, as a reader of it would find it:
    /// the block its state is (nil when it holds none), when that state
    /// reads whole from this node alone and nothing is kept for a state
    /// outside its window of `window` states, the tip's counted; nil
    /// otherwise.
    func statesHeld(at path: [String], window: UInt64) async throws -> (tip: String, height: UInt64)? {
        guard let held = try store.stateTips()[path] else { return nil }
        guard (try? await LatticeStateHeader(rawCID: held.root).resolveRecursive(fetcher: localFetcher(.chain(path)))) != nil
        else { return nil }
        let lowest = try store.reads.query(
            "SELECT min(height) AS low FROM state_recent WHERE chain = ?1", params: [.text(path.joined(separator: "/"))]
        ).first?["low"]?.intValue
        if let lowest, held.height + 2 > window, UInt64(lowest) < held.height + 2 - window { return nil }
        return (held.block, held.height)
    }
}
