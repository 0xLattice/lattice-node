import Foundation
import Lattice
import LatticeNodeConfig
import LatticeNodeCore
import VolumeBroker
import cashew
import LatticeNodeSupport

/// The names content is pinned under. A Volume stays while any scope names
/// it, and each scope says why.
///
/// State is not here: it is in state.db, by position and by hash
/// (`NodeStore+State`, node design §4.9c).
///
/// - The chain scope holds the constants, specs and policy modules every
///   level reads, and the Nexus genesis block.
/// - When the operator does not keep all state, a chain's rules scope holds
///   its spec and the policy modules the spec names, which every block of
///   the chain reads, until it is no longer hosted.
/// - A block's body, its own Volume and its transactions', is pinned under
///   the name of that block on its chain: two blocks that carry one
///   transaction each keep it, and letting go of one block lets go of
///   nothing the other names.
package struct RetentionScopes: Sendable {
    package let chain: String

    package var bodyPrefix: String { chain + ":body:" }

    package var readsPrefix: String { chain + ":reads:" }

    /// The spec and policy modules of the chain at `path`, when the
    /// operator does not keep all state.
    package func rules(at path: ChainPath) -> String { rulesPrefix + path.joined(separator: "/") }

    package var rulesPrefix: String { chain + ":rules:" }

    /// What a block reads, until it executes, when the operator does not
    /// keep all state.
    package func reads(_ blockCID: String, at path: ChainPath) -> String {
        readsPrefix + path.joined(separator: "/") + ":" + blockCID
    }

    /// The Volumes the operator named on the private port.
    package var operatorPins: String { chain + ":operator" }

    package func body(_ blockCID: String, at path: ChainPath = ["Nexus"]) -> String {
        bodyPrefix + path.joined(separator: "/") + ":" + blockCID
    }

    /// The block a body scope names. A CID holds no colon, so the last one
    /// ends the chain's path.
    package func block(named scope: String, after prefix: String? = nil) -> (path: ChainPath, cid: String)? {
        let name = scope.dropFirst((prefix ?? bodyPrefix).count)
        guard let colon = name.lastIndex(of: ":") else { return nil }
        return (name[..<colon].split(separator: "/").map(String.init), String(name[name.index(after: colon)...]))
    }
}

/// The retention mechanism: pinning and releasing under the scopes above.
/// Where a block's rules and reads are kept the state scheme decides
/// (`StateBackend`); bodies and operator pins are decided here. Nothing
/// here is needed for the node to be right: content let go of is fetched
/// again by whatever reads it next.
extension NodeStorage {
    package nonisolated var scopes: RetentionScopes { RetentionScopes(chain: retentionScope) }

    /// Pins what storing a block wrote: its `body`, the block's own Volume
    /// and its transactions', under the block's name, and the rest, its
    /// spec and its policy modules (and for a genesis the empty state it
    /// starts from), where the state scheme keeps them
    /// (`StateBackend.keepStored`). A body root this store lacks refuses
    /// the pin whole.
    package nonisolated func retainStored(
        _ roots: [String], body: [String], ofBlock blockCID: String, at path: ChainPath = ["Nexus"]
    ) async throws {
        let named = Set(body)
        try await stores.store(at: path).mergeRetainedRoots(scope: scopes.body(blockCID, at: path), roots: named.sorted())
        try await stateBackend.keepStored(roots.filter { !named.contains($0) }, ofBlock: blockCID, at: path)
    }

    /// The spec a block names and the policy modules that spec names, as
    /// `fetcher` reads them.
    package nonisolated func rules(ofBlock blockCID: String, fetcher: any Fetcher) async -> Set<String> {
        guard let block = try? await BlockHeader(rawCID: blockCID).resolve(fetcher: fetcher).node else { return [] }
        return await rules(of: block, fetcher: fetcher)
    }

    /// `rules(ofBlock:)` of a block already decoded.
    package nonisolated func rules(of block: Block, fetcher: any Fetcher) async -> Set<String> {
        guard let spec = try? await block.spec.resolve(fetcher: fetcher).node else { return [] }
        return Set([block.spec.rawCID] + spec.wasmPolicies.map(\.moduleCID))
    }

    /// What a block read goes (`StateBackend.releaseReads`).
    package nonisolated func releaseReads(_ blockCID: String, at path: ChainPath) async {
        do {
            try await release(scope: scopes.reads(blockCID, at: path), at: path)
        } catch {
            syncTrace("reads of \(blockCID) not released: \(error)")
        }
    }

    /// Lets go of a block's body. What another block's body or the chain
    /// also names stays.
    package nonisolated func releaseBody(_ blockCID: String, at path: ChainPath = ["Nexus"]) async {
        do {
            try await release(scope: scopes.body(blockCID, at: path), at: path)
        } catch {
            syncTrace("body of \(blockCID) not released: \(error)")
        }
    }

    // MARK: - Block bodies: none

    /// The working set lets go of these bodies: none is its chain's tip or
    /// waits to execute any more, and the operator keeps no others. Every
    /// node holds each chain's genesis block.
    package nonisolated func letGo(ofBodies blockCIDs: [String], at path: ChainPath) async {
        guard configuration.blockBodies == .none else { return }
        for cid in blockCIDs {
            guard (try? await store.isGenesis(cid, at: path)) == false else { continue }
            await releaseBody(cid, at: path)
        }
    }

    /// At a start with `none`: lets go of every executed body pinned under
    /// its block's name but each chain's tip.
    package nonisolated func letGoOfBodies(except tips: [ChainPath: String]) async {
        guard configuration.blockBodies == .none else { return }
        do {
            for (_, scope) in try await stores.retainedScopes(prefix: scopes.bodyPrefix) {
                guard let (path, cid) = scopes.block(named: scope), tips[path] != cid,
                      try await store.hasExecutedBlock(cid, at: path) else { continue }
                await letGo(ofBodies: [cid], at: path)
            }
        } catch {
            syncTrace("bodies not let go of at start: \(error)")
        }
    }

    // MARK: - Operator pins

    /// The Volumes the operator pinned, kept in the root chain's store
    /// whichever chain's they are.
    package nonisolated func operatorPins() async -> [String] {
        (try? await stores.root.retainedRoots(scope: scopes.operatorPins)) ?? []
    }

    /// Pins the Volume `root` names, already stored or as the operator
    /// provides it in `entries`, each checked against its CID. The node does
    /// not look inside it or follow what it names.
    /// One a chain's store holds is copied into the root's, which keeps
    /// every pin.
    package nonisolated func pin(_ root: String, entries: [String: Data]?) async throws {
        let broker = stores.root
        if await !broker.hasVolume(root: root) {
            guard let volume = await stores.anyChain.fetchVolumeLocal(root: root)
                    ?? entries.map({ SerializedVolume(root: root, entries: $0) }) else {
                throw NodeStorageError.missingMaterializedVolume(root)
            }
            guard let validated = try? ValidatedVolume(validating: volume) else { throw NodeStorageError.invalidVolume(root) }
            try await broker.storeVolumesLocal([validated])
        }
        try await broker.mergeRetainedRoots(scope: scopes.operatorPins, roots: [root])
    }

    /// Unpinning what the operator did not pin changes nothing.
    package nonisolated func unpin(_ root: String) async throws {
        guard await operatorPins().contains(root) else { return }
        try await stores.root.releaseRetainedRoots(scope: scopes.operatorPins, roots: [root])
    }

    // MARK: - Chains the configuration does not host

    /// With `hosted` what the configuration hosts (a chain that failed to
    /// start among them): every other chain this node holds anything of
    /// has its data let go of; hosting it again syncs it from peers like
    /// any new chain. The configuration is the record: a release a stop or
    /// a failure cuts short leaves the chain's facts, and the next call,
    /// at the latest the next start, finishes it. Returns the chains not
    /// let go of (logged).
    @discardableResult
    package nonisolated func letGoOfChains(except hosted: Set<ChainPath>) async -> [ChainPath] {
        let held: Set<ChainPath>
        do {
            held = try await store.chainPaths().union(stores.byChain.map(\.path))
        } catch {
            logLine("lattice-node: chains not hosted not let go of, tried again at the next start: \(error)")
            return []
        }
        var failed: [ChainPath] = []
        // Deepest first: a chain's facts outlive those of the chains under it.
        for path in held.subtracting(hosted).sorted(by: { $0.count > $1.count }) where await !letGo(ofChain: path) {
            failed.append(path)
        }
        // A store no fact names (a chain that never journaled, or one whose
        // facts went after its store did): removed too.
        stores.removeFiles(except: hosted.union(failed))
        return failed
    }

    /// Everything kept only for the chain at `path` goes, content first:
    /// its Volume store, with every body, read, window, rule, count and
    /// staged node it held; its local and pooled transactions (pinned in
    /// the root's store) and its blocks' cached bundles; then its facts, in
    /// one transaction. What another chain needs is in that chain's own
    /// store, and the operator's pins in the root's. A fact naming content
    /// that is gone is no fault: it is read again from peers
    /// (NODE-STORAGE-002.f), so a release cut short leaves a store the
    /// node runs on, and its facts name the chain for the next try. False,
    /// logged, when it failed.
    private nonisolated func letGo(ofChain path: ChainPath) async -> Bool {
        let chain = path.joined(separator: "/")
        do {
            stores.remove(at: path)
            for item in try await localTransactions() where item.transaction.body.node?.chainPath == path {
                try await removeLocalTransaction(item.transactionCID)
            }
            try await releaseLivePool(of: path)
            try bundles.forget(try await store.ownBlocks(path))
            let blocks = try await store.forget(path)
            logLine("lattice-node: \(chain) is not hosted: let go of its data (\(blocks) blocks)")
            return true
        } catch {
            logLine("lattice-node: \(chain) is not hosted, and its data was not let go of; tried again at the next start: \(error)")
            return false
        }
    }

    /// Lets go of everything `scope` names in `broker`.
    package nonisolated func release(scope: String, in broker: DiskBroker) async throws {
        let roots = try await broker.retainedRoots(scope: scope)
        if !roots.isEmpty { try await broker.releaseRetainedRoots(scope: scope, roots: roots) }
    }

    /// Lets go of everything `scope` names in the store of the chain at
    /// `path`; nothing when that store is not open (the chain is not
    /// hosted).
    package nonisolated func release(scope: String, at path: ChainPath) async throws {
        guard let broker = stores.opened(at: path) else { return }
        try await release(scope: scope, in: broker)
    }

    // MARK: - State

    /// Walks the state whose root is `root` one depth at a time, adding to
    /// `places` the places each node holds; `read` gives the nodes each node
    /// of a batch names. A node in places at two depths is read at each.
    package nonisolated func walkState(
        _ root: String, into places: inout [String: Int],
        read: ([any Header]) async throws -> [String: [any Header]]
    ) async throws {
        var depth: [String: (header: any Header, places: Int)] = [root: (LatticeStateHeader(rawCID: root), 1)]
        while !depth.isEmpty {
            let nodes = Array(depth.values)
            depth = [:]
            for start in stride(from: 0, to: nodes.count, by: 256) {
                try Task.checkCancellation()
                let batch = nodes[start..<min(start + 256, nodes.count)]
                let named = try await read(batch.map(\.header))
                for (header, count) in batch {
                    places[header.rawCID, default: 0] += count
                    for child in named[header.rawCID] ?? [] { depth[child.rawCID, default: (child, 0)].places += count }
                }
            }
        }
    }
}
