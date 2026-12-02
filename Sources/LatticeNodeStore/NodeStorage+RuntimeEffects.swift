import Foundation
import Lattice
import LatticeNodeCore
import LatticeNodeAPI
import VolumeBroker
import cashew
import LatticeNodeSupport

/// The store side of the node runtime: the existing NodeStore (state.db) and
/// Volume broker of an opened `NodeStorage`, used as the effect executor's
/// persistence and content layer. Nothing here decides anything.
extension NodeStorage {
    /// One level's stored facts, in the order it took them.
    package nonisolated func nodeFacts(at path: ChainPath) async throws -> StoredFacts {
        try await store.storedFacts(at: path)
    }

    /// One level's facts with the spec each genesis among them names, as a
    /// start reads them. `operatorSpecs` as for `chainGenesisSpec`.
    package nonisolated func journal(
        at path: ChainPath, operatorSpecs: [ChainPath: ChainSpec]? = nil
    ) async throws -> (facts: StoredFacts, specs: [ChainSpec]) {
        let facts = try await nodeFacts(at: path)
        var specs: [ChainSpec] = []
        for case .block(let block) in facts.facts where block.parentBlockHash == nil {
            guard let spec = try await chainGenesisSpec(block.blockHash, operatorSpecs: operatorSpecs) else {
                throw NodeStorageError.missingMaterializedVolume(block.blockHash)
            }
            specs.append(spec)
        }
        return (facts, specs)
    }

    /// Policy modules an operator supplies while the node runs, stored as
    /// at start, with the root chain's constants, so a genesis that names
    /// one can be stored.
    package nonisolated func storePolicyModules(_ modules: [Data]) async throws {
        guard !modules.isEmpty else { return }
        let storage = NodeImportStorage(storage: stores.root)
        for bytes in modules {
            try await WasmPolicyModuleHeader(node: WasmPolicyModule(bytes: bytes)).store(storer: storage)
        }
        try await storage.commit()
        try await retainHeld(await storage.takeStoredVolumeRoots(), in: stores.root)
    }

    /// The weigh log id state.db recorded with its first chain fact.
    package nonisolated func chainLogID() async throws -> String? {
        try await store.chainLogID()
    }

    package nonisolated func chainCursors(at path: ChainPath) async throws -> [String: StreamCursor] {
        try await store.chainCursors(at: path)
    }

    /// `NodeEffect.persist`: content first (a child genesis's spec, in the
    /// root chain's store), then the complete node step's headers, proofs,
    /// facts and cursors in one state.db transaction, and in it each level's
    /// state moved (node design §4.9c): what its executions produced, and its
    /// rows to `tips`, each level's act-on tip. A level in `tips` with no
    /// batch moves its rows alone. Returns the levels whose rows could not
    /// reach their tip for a node this node lacks (`fillState`).
    @discardableResult
    package nonisolated func persistNodeBatch(
        _ batch: NodeBatch, tips: [ChainPath: StateTip] = [:], logID: String
    ) async throws -> [ChainPath] {
        var durable: [NodeFactBatch] = []
        var specs: [ValidatedVolume] = []
        var specRoots: [String] = []
        var stateOnly = tips
        for (path, level) in batch.levels.sorted(by: {
            $0.path.count != $1.path.count
                ? $0.path.count < $1.path.count
                : $0.path.joined(separator: "/") < $1.path.joined(separator: "/")
        }) {
            stateOnly[path] = nil
            // The states this step executed, each with its block: a header
            // only weighed names a state it did not produce.
            let facts = level.facts.flatMap(\.facts)
            let validated = Set(facts.compactMap { fact -> String? in
                guard case .validation(let validation) = fact else { return nil }
                return validation.blockHash
            })
            // In order: two blocks can produce the same state.
            var blocks: [ChainBlockFact] = []
            for case .block(let block) in facts where validated.contains(block.blockHash) { blocks.append(block) }
            var executed: [StateStep.Executed] = []
            for state in level.states {
                let header = try LatticeStateHeader(node: state)
                guard let index = blocks.firstIndex(where: { $0.postStateCID == header.rawCID }) else { continue }
                let block = blocks.remove(at: index)
                executed.append(StateStep.Executed(
                    block: block.blockHash, height: block.blockHeight, prevState: block.prevStateCID, state: header
                ))
            }
            // A child genesis's spec, what restore holds as its root's, is
            // the node's, in the root chain's store: a chain hosted again
            // after its own store went still starts from it.
            let storer = NodeImportStorage(storage: stores.root)
            for spec in level.headers.compactMap(\.spec) {
                try await VolumeImpl<ChainSpec>(node: spec).store(storer: storer)
            }
            specRoots += await storer.takeStoredVolumeRoots()
            specs += await storer.takeVolumes()
            durable.append(NodeFactBatch(
                path: path,
                facts: level.facts,
                state: StateStep(executed: executed, tip: tips[path], window: configuration.stateWindow(for: path)),
                headers: level.headers,
                proofs: level.proofs,
                cursors: level.cursors
            ))
        }
        for (path, tip) in stateOnly.sorted(by: { $0.key.joined(separator: "/") < $1.key.joined(separator: "/") }) {
            durable.append(NodeFactBatch(
                path: path, facts: [],
                state: StateStep(tip: tip, window: configuration.stateWindow(for: path)), cursors: [:]
            ))
        }
        if !specs.isEmpty {
            try await stores.root.storeVolumesLocal(specs, retaining: [retentionScope: specRoots])
        }
        return try await store.stageNodeFacts(durable, logID: logID)
    }

    /// A trace line's account of what a block store took: its Volumes,
    /// their entries, the entries' bytes and their CIDs' text.
    package static func storedLine(_ volumes: [SerializedVolume]) -> String {
        let entries = volumes.flatMap(\.entries)
        return "volumes \(volumes.count) entries \(entries.count) bytes \(entries.reduce(0) { $0 + $1.value.count })"
            + " cidBytes \(entries.reduce(0) { $0 + $1.key.utf8.count })"
    }

    /// Retains the roots this store holds, and returns the ones it lacks.
    /// One it lacks (a body fetched for this step and gone since) is no
    /// fault here: the facts still name it, and whatever reads it next
    /// fetches it. A merge refused for a root it lacks is made again with
    /// only the roots held.
    /// `broker` is the store of the chain the roots are kept for.
    @discardableResult
    package nonisolated func retainHeld(_ roots: [String], scope: String? = nil, in broker: DiskBroker) async throws -> [String] {
        var roots = Set(roots)
        var lacked: [String] = []
        while !roots.isEmpty {
            do {
                try await broker.mergeRetainedRoots(scope: scope ?? retentionScope, roots: roots.sorted())
                break
            } catch BrokerError.missingRetainedRoot(let missing) {
                for root in roots {
                    let held = root == missing ? false : await broker.hasVolume(root: root)
                    guard !held else { continue }
                    roots.remove(root)
                    lacked.append(root)
                }
            }
        }
        return lacked
    }

    /// How the operator's own work reads: the stores `scope` names, a
    /// block's header record, what is in memory (`readCache`), then peers,
    /// whose answers are kept there for the next read. Every read of
    /// materialized state the node's work makes (a block's pre-state when it
    /// executes, a template's, a mined block's) goes through here, so a peer
    /// is asked only for what neither these stores nor memory holds: a state
    /// this node let go of, as a reorganization past its kept windows needs.
    /// A block's body is fetched without its state (`fetchChainBody`).
    package nonisolated func ownReads(through peers: any ContentSource, _ scope: ReadScope) -> CoalescingFetcher {
        CoalescingFetcher(CompositeContentSource([
            stores.readers(scope).workSource, ReadTally.wrap("memory", readCache),
            ReadTally.wrap("peers", readCache.remembering(peers)),
        ]))
    }

    /// The stores `scope` names, and behind them the header records: a
    /// block's own node is read from them when its body is not held.
    /// Execution and mining build on blocks through this. One per scope,
    /// shared by its reads in flight.
    package nonisolated func workFetcher(_ scope: ReadScope) -> CoalescingFetcher {
        stores.readers(scope).work
    }

    /// The stores `scope` names alone.
    package nonisolated func localFetcher(_ scope: ReadScope) -> CoalescingFetcher {
        stores.readers(scope).local
    }

    /// How a reader's state read reads: the stores `scope` names, a block's
    /// header record, what is in memory, then peers, whose answers are not
    /// kept for later reads.
    package nonisolated func readersReads(through peers: any ContentSource, _ scope: ReadScope) -> CoalescingFetcher {
        CoalescingFetcher(CompositeContentSource([
            stores.readers(scope).workSource, ReadTally.wrap("memory", readCache), ReadTally.wrap("peers", peers),
        ]))
    }

    /// Stores a block: its body is what `fetcher`, the content it was
    /// stored from, says it carries, in its chain's block store; the rest
    /// (its spec and policy modules, and for a genesis the empty state it
    /// starts from) in the node's, where the state scheme keeps it
    /// (`StateBackend.keepStored`). Returns every root stored.
    @discardableResult
    package nonisolated func storingAndRetaining(
        _ header: BlockHeader, at path: ChainPath, from fetcher: any Fetcher,
        _ store: (NodeImportStorage) async throws -> Void
    ) async throws -> [String] {
        let blockCID = header.rawCID
        let storage = NodeImportStorage(storage: nil, keepsVolumes: true)
        try await store(storage)
        let content = await storage.takeVolumes().map(\.volume)
        // The witness is read through the block's transactions, which may
        // be only in what was just walked.
        var entries: [String: Data] = [:]
        for volume in content { entries.merge(volume.entries) { first, _ in first } }
        let walked = Overlay(entries: entries, base: fetcher)
        let witness = await receiptWitness(of: header, fetcher: walked)
        let body = Set([blockCID] + (try await Self.carriedTransactionIDs(ofBlock: blockCID, fetcher: walked)) + witness.map(\.root))
        var volumes: [String: SerializedVolume] = [:]
        for volume in content + witness { volumes[volume.root] = volume }
        let rest = volumes.values.filter { !body.contains($0.root) }
        try await stateBackend.keepStored(rest, ofBlock: blockCID, at: path, fetcher: walked)
        try stores.store(at: path).store([BlockStore.Block(
            cid: blockCID, volumes: volumes.values.filter { body.contains($0.root) }, rules: rest.map(\.root)
        )])
        return volumes.keys.sorted()
    }

    /// `base`, with `entries` read first.
    private struct Overlay: Fetcher {
        let entries: [String: Data]
        let base: any Fetcher

        func fetch(rawCid: String) async throws -> Data {
            if let held = entries[rawCid] { return held }
            return try await base.fetch(rawCid: rawCid)
        }
    }

    /// The transactions a block carries, by CID, as storing the block
    /// finds them: every entry of its transaction index, whatever its key.
    package static func carriedTransactionIDs(ofBlock cid: String, fetcher: any Fetcher) async throws -> [String] {
        guard let block = try await BlockHeader(rawCID: cid).resolve(fetcher: fetcher).node else {
            throw NodeAPIError.unresolvedTransactionContent
        }
        return try await carriedTransactionIDs(of: block, fetcher: fetcher)
    }

    /// `carriedTransactionIDs(ofBlock:)` of a block already decoded.
    package static func carriedTransactionIDs(of block: Block, fetcher: any Fetcher) async throws -> [String] {
        guard let index = try await block.transactions.resolve(fetcher: fetcher).node else {
            throw NodeAPIError.unresolvedTransactionContent
        }
        return try await index.boundedKeysAndValues(limit: index.count, fetcher: fetcher).map(\.1.rawCID)
    }

    /// A block's parent-receipt witness (`storeParentReceiptWitness`): the
    /// Volumes under its parent state on the path to each of its
    /// withdrawals' receipts, which its execution reads. They are its body's
    /// as much as its transactions are: fetched, stored, pinned under its
    /// name, and served with it, so the block executes where its parent's
    /// state is gone. None for a block without withdrawals, or when
    /// `fetcher` cannot read them (the execution then reads them itself).
    package nonisolated func receiptWitness(of block: BlockHeader, fetcher: any Fetcher) async -> [SerializedVolume] {
        let walked = NodeImportStorage(storage: nil, keepsVolumes: true)
        do {
            try await block.storeParentReceiptWitness(fetcher: fetcher, storer: walked)
        } catch {
            syncTrace("receipt witness of \(block.rawCID) not read: \(error)")
            return []
        }
        return await walked.takeVolumes().map(\.volume)
    }

    /// Stores a block execution found valid, and pins it
    /// (`storeValidBlocks` of the one block). Returns the CIDs of the
    /// transactions the block carries; throws when it was not stored.
    @discardableResult
    package nonisolated func storeValidBlock(
        _ cid: String, decoded: Block? = nil, at path: ChainPath, from fetcher: any Fetcher
    ) async throws -> [String] {
        guard let transactions = try await storeValidBlocks([(cid, decoded)], at: path, from: fetcher)[cid] else {
            throw NodeAPIError.unresolvedTransactionContent
        }
        return transactions
    }

    /// Stores the blocks of one connect job execution found valid, and pins
    /// them, in one transaction of the chain's Volume store. A body fetched from peers is
    /// held in memory until then. Each block's Volumes are the ones its
    /// body's fetch derived and kept, or else derived again as `fetcher`
    /// reads them: its content (`storeBlockContent`) and its receipt witness
    /// (`receiptWitness`), never the rest of the state it read. What is
    /// stored is its body (its own Volume, its transactions' and its
    /// witness's), pinned under its name, and, with the chain, its spec and
    /// policy modules. The state it read is its parent's, which
    /// this node stored executing the parent, and its state rows or window
    /// keep or peers serve. Returns, by block stored, the CIDs of the
    /// transactions it carries, read once from its transaction index. A
    /// block whose body or witness cannot be read ends the run: it and the
    /// blocks after it are not stored, and not in the result, so the job
    /// does not connect them (geth's `insertChain` stops at the first block
    /// it cannot import). Throws only when the store's write fails.
    /// `decoded` is the
    /// block's node as its connect decoded it (`ConnectVerdict.connectedBlock`),
    /// or nil to resolve it through `fetcher`.
    package nonisolated func storeValidBlocks(
        _ blocks: [(cid: String, decoded: Block?)], at path: ChainPath, from fetcher: any Fetcher
    ) async throws -> [String: [String]] {
        var bodies: [BlockStore.Block] = []
        var kept: [String: SerializedVolume] = [:]
        var retaining: [String: [String]] = [:]
        var carried: [String: [String]] = [:]
        // A chain's blocks all name its genesis's spec (spec continuity):
        // its rules are read once for the job, not once a block.
        var rulesBySpec: [String: Set<String>] = [:]
        let backend = stateBackend
        for (cid, decoded) in blocks {
            do {
                let volumes: [SerializedVolume]
                if let fetched = await readCache.body(cid) {
                    volumes = fetched
                } else {
                    let walked = NodeImportStorage(storage: nil, keepsVolumes: true)
                    // A fetch's Volumes carry its witness; this walk reads it
                    // too, or the block is not stored, as for its content.
                    try await BlockHeader(rawCID: cid)
                        .storeBlockContent(fetcher: fetcher, storer: walked, parentReceiptWitness: true)
                    volumes = await walked.takeVolumes().map(\.volume)
                }
                let resolved: Block?
                if let decoded {
                    resolved = decoded
                } else {
                    resolved = try await BlockHeader(rawCID: cid).resolve(fetcher: fetcher).node
                }
                guard let block = resolved else { throw NodeAPIError.unresolvedTransactionContent }
                let transactions = try await Self.carriedTransactionIDs(of: block, fetcher: fetcher)
                // What is neither the block's, its transactions' nor its
                // rules (spec and policy modules) is its receipt witness (for
                // a genesis, the empty state it starts from): body too.
                let roots = Set(volumes.map(\.root))
                let rules: Set<String>
                if let held = rulesBySpec[block.spec.rawCID] {
                    rules = held
                } else {
                    rules = await self.rules(of: block, fetcher: fetcher)
                    if !rules.isEmpty { rulesBySpec[block.spec.rawCID] = rules }
                }
                let body = roots.subtracting(rules).union([cid] + transactions)
                let (rulesScope, rest) = backend.keepWithValidBlock(roots.subtracting(body), rules: rules, at: path)
                bodies.append(BlockStore.Block(
                    cid: cid, volumes: volumes.filter { body.contains($0.root) }, rules: roots.subtracting(body).sorted()
                ))
                for volume in volumes where rest.contains(volume.root) { kept[volume.root] = volume }
                retaining[rulesScope, default: []] += rest.sorted()
                carried[cid] = transactions
            } catch {
                syncTrace("body of \(cid) not stored: \(error)")
                break
            }
        }
        let store = try stores.store(at: path)
        // The rules first, in the node's store: a block names them.
        let rules = try kept.keys.sorted().compactMap { try kept[$0].map(ValidatedVolume.init(trusting:)) }
        if !rules.isEmpty {
            try await stores.root.storeVolumesLocal(rules, retaining: retaining.filter { !$0.value.isEmpty })
        }
        syncTrace("stored body \(Self.storedLine(bodies.flatMap(\.volumes)))")
        try store.store(bodies)
        return carried
    }

    /// Why a body's walk failed: when what it read, with this store, holds
    /// the block's whole content, what no peer served is the receipt proofs
    /// that travel with it (`receiptProofsUnavailable`); otherwise `error`.
    package nonisolated func incompleteBody(_ cid: String, read: [SerializedVolume], error: any Error) async -> any Error {
        var entries: [String: Data] = [:]
        for volume in read { entries.merge(volume.entries) { first, _ in first } }
        let local = CompositeContentSource([InMemoryContentSource(entries), stores.anyChain])
        let content = NodeImportStorage(storage: nil, keepsVolumes: true)
        guard (try? await BlockHeader(rawCID: cid).storeBlockContent(
            fetcher: CoalescingFetcher(local), storer: content
        )) != nil else { return error }
        return NodeStorageError.receiptProofsUnavailable(cid)
    }

    /// The Volume roots served together for `rootCID`, its own first: the
    /// content `storeBlockContent` defines for that block and its rules,
    /// as its block store recorded it. A root that is no block this node
    /// holds bundles only itself. A served bundle names no chain, so this
    /// asks every block store: a known cost per bundle served.
    package nonisolated func volumeBundle(_ rootCID: String) async -> [String] {
        for (_, store) in stores.byChain {
            if let bundle = store.bundle(rootCID) { return bundle }
        }
        return [rootCID]
    }

    package nonisolated func storeMinedBlock(
        _ header: BlockHeader, _ block: Block, at path: ChainPath, fetcher: any Fetcher
    ) async throws -> FlatDictionary<BlockHeader> {
        try await storingAndRetaining(header, at: path, from: fetcher) { storage in
            try await header.storeBlockContent(fetcher: fetcher, storer: storage)
        }
        guard let children = try await block.children.resolve(fetcher: fetcher).node else {
            throw NodeStorageError.missingMaterializedVolume(block.children.rawCID)
        }
        return children
    }

    package nonisolated func carriedGrinds(
        of root: Block, hosted: Set<ChainPath>, fetcher localFetcher: any Fetcher
    ) async throws -> [MinedGrind.Carried] {
        var carried: [MinedGrind.Carried] = []
        // (carrier block, its path, the proof from the root to it)
        var frontier: [(block: Block, path: ChainPath, proof: ChildBlockProof?)] = [(root, configuration.chainPath, nil)]
        while let (carrier, path, proofToCarrier) = frontier.popLast() {
            guard let children = carrier.children.node else { continue }
            for (directory, child) in children.entries.sorted(by: { $0.key < $1.key }) {
                let childPath = path + [directory]
                guard hosted.contains(childPath), let block = child.node else { continue }
                guard let proof = try await ChildBlockProof.extending(
                    proofToCarrier.map { [$0] }, by: BlockHeader(node: carrier), into: directory, fetcher: localFetcher
                ).first else { continue }
                guard case .success(let evidence) = proof.verifySecuringWork(child: block, chainPath: childPath)
                else { continue }
                // A block the grind's work misses is still walked: a carrier
                // need not meet its own target, so a descendant with an easier
                // one can be met through it. Only a met block (a verified
                // contribution) is stored and carried.
                frontier.append((block, childPath, proof))
                guard evidence.contribution != nil else { continue }
                try await storingAndRetaining(child, at: childPath, from: localFetcher) { storage in
                    try await child.storeBlockContent(fetcher: localFetcher, storer: storage)
                }
                guard let grandchildren = try await block.children.resolve(fetcher: localFetcher).node else { continue }
                carried.append(MinedGrind.Carried(
                    path: childPath, block: block, children: grandchildren, proof: proof, evidence: evidence
                ))
            }
        }
        return carried.sorted { $0.path.count < $1.path.count }
    }

    /// `MiningEffect.poolChanged`, before any later effect of its step: each
    /// added transaction's Volume stored and pinned for this storage, each
    /// journaled one written to the local journal, and every removed one
    /// unpinned and dropped from the journal. The journal keeps seconds.
    package nonisolated func persistPoolDelta(_ delta: PoolDelta) async throws {
        for item in delta.added {
            _ = try await persistPeerTransaction(item.transaction)
        }
        for item in delta.journaled {
            _ = try await persistLocalTransaction(item.transaction, addedAt: item.addedAt / 1_000)
        }
        guard !delta.removed.isEmpty else { return }
        try await updateLiveMempoolRoots(adding: [], removing: Set(delta.removed))
        let journal = try await localTransactionTimestamps()
        for cid in delta.removed where journal[cid] != nil {
            try await removeLocalTransaction(cid)
        }
    }

    /// The spec a stored genesis header names, from local content.
    /// A child genesis header lives in the header store (its body may not be
    /// fetched yet); its spec Volume was stored with it.
    /// `operatorSpecs` are the operator's specs now, when they changed since
    /// start.
    package nonisolated func chainGenesisSpec(
        _ cid: String, operatorSpecs: [ChainPath: ChainSpec]? = nil
    ) async throws -> ChainSpec? {
        guard let block = await chainHeader(cid)?.block else { return nil }
        if let held = try? await block.spec.resolve(fetcher: localFetcher(.anyChain)).node { return held }
        // Not in the store: the operator's own spec for a chain it created
        // is the same content if it has the same CID, and is stored again.
        for spec in (operatorSpecs ?? configuration.childSpecs).values {
            let volume = try VolumeImpl<ChainSpec>(node: spec)
            guard volume.rawCID == block.spec.rawCID else { continue }
            // With the root chain's constants, as the operator's modules are.
            let storage = NodeImportStorage(storage: stores.root)
            try await volume.store(storer: storage)
            try await storage.commit()
            try await retainHeld(await storage.takeStoredVolumeRoots(), in: stores.root)
            return spec
        }
        return nil
    }

    package nonisolated func chainHeader(_ cid: String) async -> (block: Block, children: FlatDictionary<BlockHeader>)? {
        if let stored = store.header(cid) { return stored }
        guard let blockBytes = try? await localFetcher(.anyChain).fetch(rawCid: cid),
              let block = Block(data: blockBytes),
              let childBytes = try? await localFetcher(.anyChain).fetch(rawCid: block.children.rawCID),
              let children = FlatDictionary<BlockHeader>(data: childBytes) else { return nil }
        return (block, children)
    }

    /// Store an execution's materialized post-state: every Volume the
    /// execution loaded, each as its own boundary.
    package static func storeExecutedState(_ state: LatticeState, in storer: any VolumeStorer) async throws {
        try await storeLoaded(LatticeStateHeader(node: state), in: storer)
    }

    private static func storeLoaded(_ header: any Header, in storer: any VolumeStorer) async throws {
        guard loadedNode(of: header) != nil else { return }
        if let volume = header as? any Volume {
            try await volume.store(storer: storer)
        }
        for child in children(of: header) {
            try await storeLoaded(child, in: storer)
        }
    }

    /// The headers a loaded node names; none when it is not loaded.
    package static func children(of header: any Header) -> [any Header] {
        guard let node: any cashew.Node = loadedNode(of: header) else { return [] }
        var children: [any Header] = node.properties().sorted().compactMap { node.get(property: $0) }
        if let radix = node as? any RadixNode, let value = radix.value as? any Header {
            children.append(value)
        }
        return children
    }

    private static func loadedNode<H: Header>(of header: H) -> (any cashew.Node)? {
        header.node
    }
}
