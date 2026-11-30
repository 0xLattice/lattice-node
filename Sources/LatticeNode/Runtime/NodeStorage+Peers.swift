import Foundation
import Lattice
import LatticeNodeCore
import VolumeBroker
import cashew
import LatticeNodeSupport

/// The storage's reads from peers: a block's body, what a mined block names
/// and this store lacks, and a state sync's or a heal's nodes, each read
/// through an `IvyRootContentSource` session. The store does not speak the
/// peer protocol; the runtime hands these the session.
extension NodeStorage {
    /// `ChainEffect.fetchBody`: the block's content (`storeBlockContent`: its
    /// Volume, its transactions', its spec and policy modules) through the
    /// content layer (local store first, then any overlay provider of the
    /// root), read into memory and not stored: the block is stored once its
    /// execution finds it valid. Returns the roots it read. Never the state
    /// its execution reads: this node derives a block's pre-state by
    /// executing its parent, as Bitcoin's initial block download and geth's
    /// full sync do, and a peer keeping recent state only holds no old one.
    /// The execution reads that state through `ownReads`, which asks a
    /// peer only for what this node does not hold.
    ///
    /// `bundle` is false once a fetch of the block failed: a bundle is an
    /// optimisation, so such a block is fetched one Volume at a time, as it
    /// would be from peers that speak no bundles. `hosts` names the
    /// block's child chain: its body is asked of that chain's current peers,
    /// the peers that store it, then of the connected peers known to
    /// provide the block or a Volume of it, and with none of them connected
    /// no peer is asked.
    ///
    /// The session reserves from the node's budget when it first asks a
    /// peer, an estimate of its worst case (`bodyReservation`): the chain's
    /// `maxBlockSize` (when its spec is held) bounds a body's bytes, not
    /// what holding them costs this node. A body past the estimate is
    /// fetched once more under the whole allowance, after the first
    /// reservation is released. The Volumes the
    /// walk derives, once it reaches the end of the body, are kept in memory
    /// for the block's connect.
    nonisolated func fetchChainBody(
        _ cid: String, remote: IvyRootContentSource, bundle: Bool = true, hosts: ChainHosts? = nil,
        maxBlockSize: Int? = nil
    ) async throws -> [String] {
        let allowance = remote.maximumStorageBytes
        let first = Self.bodyReservation(maxBlockSize: maxBlockSize, allowance: allowance)
        do {
            return try await fetchChainBody(cid, remote: remote, bundle: bundle, hosts: hosts, reserving: first)
        } catch NodeStorageError.bodyExceedsLocalBudget where first < allowance {
            return try await fetchChainBody(cid, remote: remote, bundle: bundle, hosts: hosts, reserving: allowance)
        }
    }

    /// What a body session reserves: four times `maxBlockSize`, at most
    /// `allowance` (the whole allowance when the spec is not held).
    /// `maxBlockSize` counts the data of the block's own Volume and its
    /// transactions, which is all the walk reads from peers. Holding an
    /// entry costs its CID and `retainedEntryOverhead` beside its data: a
    /// body of 0.97 MB of minimal transactions costs 3.5 MB to hold, hence
    /// four. A body past that (one of unusually small entries, or one whose
    /// spec or policy modules are not held yet) is fetched once more under
    /// the whole allowance. The spec and modules cost the session nothing
    /// once held (stored with the chain's genesis, then with each block):
    /// the walk reads the store first.
    static func bodyReservation(maxBlockSize: Int?, allowance: Int) -> Int {
        guard let maxBlockSize, maxBlockSize < allowance / 4 else { return allowance }
        return 4 * max(maxBlockSize, 0)
    }

    private nonisolated func fetchChainBody(
        _ cid: String, remote: IvyRootContentSource, bundle: Bool, hosts: ChainHosts?, reserving bytes: Int
    ) async throws -> [String] {
        let capture = IvyRootContentSource.AttributionCapture()
        do {
            return try await remote.withRootTracing(
                cid, bundle: bundle, hosts: hosts, onlyHosts: true, capture: capture, reserving: bytes, priority: .body(
                    cid, depth: hosts.map { $0.path.count - 1 } ?? 0
                )
            ) { session in
                // Read into memory, never into the store: what a peer sent is
                // stored once the block's execution has found it valid. What
                // the session already received first: once the bundle is in,
                // the body's entries are there and in no store.
                let fetcher = CoalescingFetcher(CompositeContentSource([
                    session.received,
                    ReadTally.wrap("store", stores.reads(.chain(hosts?.path ?? stores.rootPath))), ReadTally.wrap("peers", session),
                ]))
                let walked = NodeImportStorage(storage: nil, keepsVolumes: true)
                do {
                    // With its receipt witness, which the bundle carries,
                    // read from the content this walk resolved: a witness
                    // not obtained fails the fetch as content not obtained
                    // does (its execution could not read it either), and one
                    // past the reservation is retried under the whole
                    // allowance.
                    try await BlockHeader(rawCID: cid)
                        .storeBlockContent(fetcher: fetcher, storer: walked, parentReceiptWitness: true)
                    // The walk reached the end: the Volumes it derived are the
                    // ones storing the block would, and serve its connect.
                    await readCache.put(walked.takeVolumes().map(\.volume), block: cid)
                } catch BlockContentSizeError.exceedsLimit {
                    // Past the chain's own maxBlockSize the block is invalid,
                    // and its execution proves it from what was read: run it
                    // rather than retry a fetch that can never succeed.
                } catch {
                    throw await incompleteBody(cid, read: walked.takeVolumes().map(\.volume), error: error)
                }
                return await walked.takeStoredVolumeRoots()
            }.value
        } catch {
            // Content this node's own budget declined is named as that, not
            // as content nobody served.
            guard capture.snapshot()?.byteBudgetExceeded == true else { throw error }
            throw NodeStorageError.bodyExceedsLocalBudget(bytes: bytes)
        }
    }

    /// `MiningEffect.mined`: the mined block's content, stored and retained
    /// before its header is weighed (content first). Returns its child
    /// index, which the root header is inserted with. What the block names
    /// and this store lacks is read from peers, as the template that built
    /// it read it. A child block built for its author to commit (`at` its
    /// chain) is stored the same way, before any parent commits it.
    nonisolated func storeMinedBlock(
        _ block: Block, at path: ChainPath? = nil, remote: IvyRootContentSource? = nil
    ) async throws -> FlatDictionary<BlockHeader> {
        let header = try BlockHeader(node: block)
        let path = path ?? configuration.chainPath
        // A mined block carries the levels below it.
        guard let remote else {
            return try await storeMinedBlock(header, block, at: path, fetcher: localFetcher(.subtree(path)))
        }
        return try await remote.withRootTracing(header.rawCID, bundle: false) { session in
            let children = try await storeMinedBlock(
                header, block, at: path, fetcher: ownReads(through: session, .subtree(path))
            )
            return children
        }.value
    }

    /// The child blocks a mined root carries at hosted levels, outermost
    /// first, each stored and with its proof from this root: only those the
    /// grind's work meets (a verified contribution), at any depth below
    /// carriers it misses.
    nonisolated func carriedGrinds(
        of root: Block, hosted: Set<ChainPath>, remote: IvyRootContentSource? = nil
    ) async throws -> [MinedGrind.Carried] {
        guard let remote else {
            return try await carriedGrinds(of: root, hosted: hosted, fetcher: localFetcher(.subtree(stores.rootPath)))
        }
        let rootCID = try BlockHeader(node: root).rawCID
        return try await remote.withRootTracing(rootCID, bundle: false) { session in
            let carried = try await carriedGrinds(
                of: root, hosted: hosted, fetcher: ownReads(through: session, .subtree(stores.rootPath))
            )
            return carried
        }.value
    }

    /// What a move of the chain at `path`'s rows to `tip` lacked (a state
    /// below the window, a row lost), read from peers off the loop: every
    /// node of the tip's state that no state this node keeps holds, checked
    /// against its CID as a session checks what it receives, then kept by
    /// hash at the tip's height (node design §4.9c), so the next move finds
    /// it. The state is walked one depth at a time; what is held locally is
    /// read from here.
    nonisolated func fillState(_ tip: StateTip, at path: ChainPath, remote: IvyRootContentSource) async throws {
        let hosts = ChainHosts.of(path, nexusGenesisCID: configuration.nexusGenesisCID)
        var places: [String: Int] = [:]
        try await walkState(tip.root, into: &places) { batch in
            // The chain's own state, as the move reads it: a node another
            // chain holds is read (from that chain, as it may) and kept for
            // this one.
            let asked = Set(batch.map(\.rawCID))
            let read = asked.subtracting(store.stateNodes(asked, chains: [path]).keys)
            return try await remote.withRootTracing(tip.root, bundle: false, hosts: hosts) { session in
                let fetcher = readersReads(through: session, .chain(path))
                let resolved = try await withThrowingTaskGroup(of: (any Header).self) { group in
                    for header in batch { group.addTask { try await header.resolve(fetcher: fetcher) } }
                    return try await group.reduce(into: [any Header]()) { $0.append($1) }
                }
                let nodes = resolved.filter { read.contains($0.rawCID) }.compactMap { header -> (cid: String, bytes: Data)? in
                    Self.encoded(header).map { (header.rawCID, $0) }
                }
                if !nodes.isEmpty { try await store.keepStateNodes(nodes, at: path) }
                return Dictionary(resolved.map { ($0.rawCID, Self.children(of: $0)) }) { first, _ in first }
            }.value
        }
    }

    private static func encoded<H: Header>(_ header: H) -> Data? {
        header.node?.toData()
    }
}
