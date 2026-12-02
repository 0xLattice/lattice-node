import Crypto
import Foundation
import Lattice
import LatticeNodeCore
import VolumeBroker
import cashew
import LatticeNodeSupport

/// Which stores a read asks, in order.
package enum ReadScope: Hashable, Sendable {
    /// The chain's own store, then its ancestors' nearest first: a child's
    /// receipt proofs travel with its blocks, so a chain's work needs
    /// nothing of a sibling's.
    case chain(ChainPath)
    /// As `chain`, then its descendants': a template carries the levels
    /// below it, as does a mined block.
    case subtree(ChainPath)
    /// Every store, root first: only reads that name no chain, a read by
    /// CID from the API or a peer, a bundle served, a header page served
    /// when the header record lacks it, a child genesis's spec at a start,
    /// and boot.
    case anyChain
}

/// One block store per hosted chain path (`BlockStore`), each a file of its
/// own under `blocks/`, and the node's own Volume store, `volumes/node.db`:
/// a chain's block bodies are in its block store and nowhere else (its state
/// is in `state.db`, by position, `NodeStore+State`), so a chain's tables
/// hold only its rows and its writes do not grow with the chains hosted
/// beside it (node design §4.9b, §4.9d). The node's store holds what belongs
/// to the node rather than a block: the protocol constants, the Nexus
/// genesis, each chain's spec and policy modules, the operator's pins, the
/// mempool's journal pins, and what a block read when the operator keeps
/// all state, each under its retention scope.
///
/// Writes name their chain (`store(at:)`); reads name their scope
/// (`reads(_:)`, `ReadScope`), and every scope reads the node's store last.
/// A chain's reads that asked every store probed each in turn and missed in
/// all but one, which cost 17% more CPU with eight children.
///
/// The set of stores changes one change at a time: at a start, on the loop
/// when the operator's configuration hosts a chain, and in the release of
/// the chains it dropped, which runs off the loop and which the loop waits
/// for before it opens a store (`Retention.clear`); each change
/// publishes an immutable `Snapshot` (the stores, each scope's reading
/// order, and its readers), which every read takes as it is
/// (`PublishedValue`).
package final class VolumeStores: Sendable {
    /// `blocks/`: each chain's block store.
    package let directory: URL
    package let rootPath: ChainPath
    /// The node's own store, open for the stores' life.
    package let root: DiskBroker
    private let headers: any ContentSource
    /// Each chain's state, by CID (`NodeStore+State`), read before its store.
    private let state: NodeStore?
    private let current: PublishedValue<Snapshot>

    /// The open stores, each scope's reading order, and its readers, as the
    /// last change of the set left them.
    package struct Snapshot: Sendable {
        package let stores: [ChainPath: BlockStore]
        /// The root's first, then by depth and path.
        package let ordered: [(path: ChainPath, store: BlockStore)]
        package let readers: [ReadScope: Readers]

        package init(
            _ stores: [ChainPath: BlockStore], node: DiskBroker, root: ChainPath, headers: any ContentSource,
            state: NodeStore?
        ) {
            self.stores = stores
            ordered = stores.map { (path: $0.key, store: $0.value) }
                .sorted { ($0.path.count, $0.path.joined(separator: "/")) < ($1.path.count, $1.path.joined(separator: "/")) }
            var readers: [ReadScope: Readers] = [
                .anyChain: Readers(ordered, node: node, headers: headers, state: state),
            ]
            for path in stores.keys {
                for scope in [ReadScope.chain(path), .subtree(path)] {
                    readers[scope] = Readers(
                        Self.order(scope, root: root, stores: stores, ordered: ordered), node: node, headers: headers,
                        state: state
                    )
                }
            }
            self.readers = readers
        }

        package static func order(
            _ scope: ReadScope, root: ChainPath, stores: [ChainPath: BlockStore],
            ordered: [(path: ChainPath, store: BlockStore)]
        ) -> [(path: ChainPath, store: BlockStore)] {
            switch scope {
            case .anyChain:
                return ordered
            case .chain(let path), .subtree(let path):
                let lineage = (root.count...max(root.count, path.count)).reversed().compactMap { depth in
                    let chain = Array(path.prefix(depth))
                    return stores[chain].map { (path: chain, store: $0) }
                }
                guard case .subtree = scope else { return lineage }
                return lineage + ordered.filter { $0.path.count > path.count && $0.path.starts(with: path) }
            }
        }
    }

    /// A scope's readers: its stores and the node's, and behind them the
    /// header records, each as a fetcher its reads in flight share.
    package struct Readers: Sendable {
        package let stores: StoreReads
        package let local: CoalescingFetcher
        package let workSource: CompositeContentSource
        package let work: CoalescingFetcher

        package init(
            _ stores: [(path: ChainPath, store: BlockStore)], node: DiskBroker, headers: any ContentSource,
            state: NodeStore?
        ) {
            self.stores = StoreReads(
                stores: stores.map { $0.store as any LocalVolumes } + [node],
                state: state.map { ($0, stores.map(\.path)) }
            )
            local = CoalescingFetcher(ReadTally.wrap("store", self.stores))
            workSource = CompositeContentSource([ReadTally.wrap("store", self.stores), ReadTally.wrap("headers", headers)])
            work = CoalescingFetcher(workSource)
        }
    }

    /// Opens the node's store and each of `hosted`'s block stores. Nothing
    /// is removed here: a chain not hosted is let go of at the start, after
    /// state.db is validated, content first (`NodeStorage.letGoOfChains`,
    /// then `removeFiles(except:)`).
    package init(
        directory storage: URL, root rootPath: ChainPath, hosted: [ChainPath], headers: any ContentSource,
        state: NodeStore? = nil
    ) throws {
        directory = storage.appendingPathComponent("blocks", isDirectory: true)
        self.rootPath = rootPath
        self.headers = headers
        self.state = state
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let volumes = storage.appendingPathComponent("volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        do {
            root = try DiskBroker(path: volumes.appendingPathComponent("node.db").path)
        } catch BrokerError.migrationRequired(let found, let required) {
            // A Volume store another version wrote is not converted.
            throw NodeStoreError.wipeRequired("node.db has schema \(found), this version reads \(required)")
        }
        var stores: [ChainPath: BlockStore] = [:]
        for path in Set(hosted + [rootPath]) { stores[path] = try Self.open(directory, path) }
        current = PublishedValue(Snapshot(stores, node: root, root: rootPath, headers: headers, state: state))
    }

    private var snapshot: Snapshot {
        guard let held = current.value else { preconditionFailure("the stores are published at init") }
        return held
    }

    /// The block store of the chain at `path`: every write names the chain
    /// it is for. A chain not hosted has none (`NotHosted`), so no write
    /// makes a file: a late job of a chain let go of writes nowhere.
    package func store(at path: ChainPath) throws -> BlockStore {
        guard let held = snapshot.stores[path] else { throw NotHosted(path: path) }
        return held
    }

    /// The chain at `path` is not hosted here.
    package struct NotHosted: Error, Equatable {
        package let path: ChainPath
    }

    /// A chain this node starts to host: its store is opened (made, the
    /// first time). On the loop, or at a start, only.
    package func open(at path: ChainPath) throws {
        var stores = snapshot.stores
        guard stores[path] == nil else { return }
        stores[path] = try Self.open(directory, path)
        current.publish(Snapshot(stores, node: root, root: rootPath, headers: headers, state: state))
    }

    /// The block store of the chain at `path` if it is open.
    package func opened(at path: ChainPath) -> BlockStore? {
        snapshot.stores[path]
    }

    /// Every open block store with its chain, the root's first.
    package var byChain: [(path: ChainPath, store: BlockStore)] {
        snapshot.ordered
    }

    /// The readers of `scope`: one worked out when the set changed for a
    /// hosted chain, else for this read.
    package func readers(_ scope: ReadScope) -> Readers {
        let held = snapshot
        return held.readers[scope]
            ?? Readers(
                Snapshot.order(scope, root: rootPath, stores: held.stores, ordered: held.ordered), node: root,
                headers: headers, state: state
            )
    }

    /// The stores `scope` reads, by CID.
    package func reads(_ scope: ReadScope) -> StoreReads {
        readers(scope).stores
    }

    /// Every store, root first: reads that name no chain.
    package var anyChain: StoreReads {
        reads(.anyChain)
    }

    /// The chain at `path` is let go of: its store closes and its file
    /// goes, with its log and shared memory, and everything in it. Its jobs
    /// have ended (`Retention.release`); a read in flight finishes on the
    /// file it opened, and a write that comes late is refused (`NotHosted`).
    /// On the loop, or at the start.
    package func remove(at path: ChainPath) {
        guard path != rootPath else { return }
        var stores = snapshot.stores
        stores[path] = nil
        current.publish(Snapshot(stores, node: root, root: rootPath, headers: headers, state: state))
        let file = directory.appendingPathComponent(Self.fileName(path))
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: file.path + suffix)
        }
    }

    /// Removes every file under `blocks/` that is not the store of a chain
    /// in `chains`, logs and shared memory included: what a chain no longer
    /// hosted left with no facts to name it. A stale log never pairs with a
    /// new file.
    package func removeFiles(except chains: Set<ChainPath>) {
        let wanted = Set(chains.flatMap { path in ["", "-wal", "-shm"].map { Self.fileName(path) + $0 } })
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where !wanted.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: - Files

    private static func open(_ directory: URL, _ path: ChainPath) throws -> BlockStore {
        try BlockStore(path: directory.appendingPathComponent(fileName(path)).path)
    }

    /// A chain's file: the hex SHA-256 of its path's directory names joined
    /// by "/" (`printf %s Nexus/Alpha | shasum -a 256`), so any directory
    /// name makes a file name of one length that a case-insensitive file
    /// system cannot confuse with another's.
    package static func fileName(_ path: ChainPath) -> String {
        SHA256.hash(data: Data(path.joined(separator: "/").utf8)).map { String(format: "%02x", $0) }.joined() + ".db"
    }
}

/// Reads by CID over a fixed list of stores, in order (`ReadScope`): the
/// chains' state first (`NodeStore+State`), then their block stores, then
/// the node's. A
/// state node is its own Volume (cashew's `VolumeRadixHeader`), so one read
/// as a Volume is the one entry a peer that asks for it checks.
package struct StoreReads: ContentSource {
    package let stores: [any LocalVolumes]
    /// state.db, and the chains whose state is read, in order.
    package let state: (store: NodeStore, chains: [ChainPath])?

    package init(stores: [any LocalVolumes], state: (store: NodeStore, chains: [ChainPath])? = nil) {
        self.stores = stores
        self.state = state
    }

    private func stateNode(_ cid: String) -> Data? {
        stateNodes([cid])[cid]
    }

    private func stateNodes(_ cids: Set<String>) -> [String: Data] {
        guard let state, !cids.isEmpty else { return [:] }
        return state.store.stateNodes(cids, chains: state.chains)
    }

    /// Content whose CID fixes its bytes and that nearly every block names,
    /// answered without asking a store: the empty child index (a block with
    /// no child blocks) and the empty Merkle dictionary (a block with no
    /// transactions, an empty state trie). Node design §2, "What the
    /// repeated reads are".
    package static let empty: [String: Data] = {
        let childIndex = FlatDictionary<BlockHeader>()
        let dictionary = MerkleDictionaryImpl<VolumeImpl<Transaction>>(children: [:], count: 0)
        let entries: [(String, Data)?] = [
            (try? HeaderImpl(node: childIndex).rawCID).flatMap { cid in childIndex.toData().map { (cid, $0) } },
            (try? HeaderImpl(node: dictionary).rawCID).flatMap { cid in dictionary.toData().map { (cid, $0) } },
        ]
        return Dictionary(entries.compactMap { $0 }) { first, _ in first }
    }()

    package func fetch(_ cids: Set<String>) async -> [String: Data] {
        var found = Self.empty.filter { cids.contains($0.key) }
        var missing = cids.subtracting(found.keys)
        found.merge(stateNodes(missing)) { first, _ in first }
        missing.subtract(found.keys)
        for store in stores {
            guard !missing.isEmpty else { break }
            let held = await store.fetchDataLocal(cids: missing)
            found.merge(held) { first, _ in first }
            missing.subtract(held.keys)
        }
        return found
    }

    package func fetchDataLocal(cid: String) async -> Data? {
        if let held = Self.empty[cid] ?? stateNode(cid) { return held }
        for store in stores { if let held = await store.fetchDataLocal(cid: cid) { return held } }
        return nil
    }

    package func fetchVolumeLocal(root cid: String) async -> SerializedVolume? {
        if let held = stateNode(cid) { return SerializedVolume(root: cid, entries: [cid: held]) }
        for store in stores { if let held = await store.fetchVolumeLocal(root: cid) { return held } }
        return nil
    }

    package func hasVolume(root cid: String) async -> Bool {
        if stateNode(cid) != nil { return true }
        for store in stores where await store.hasVolume(root: cid) { return true }
        return false
    }
}
