import Foundation
import LatticeNodeConfig
import LatticeNodeCore
import VolumeBroker
import cashew

/// What the node does with what blocks read beside state, by the
/// operator's `state` setting (all, recent, none), its `scheme`, read from
/// the configuration, which does not change while the store is open
/// (`NodeStorage.stateBackend` builds one on each access). State itself is
/// in state.db, by position and by hash, moved with each step's facts
/// (`NodeStore+State`, node design §4.9c); the setting is its window
/// (`window(for:)`). Here: where a block's spec, policy modules and reads
/// are kept, in the node's store, and what a block read goes once it
/// executed.
///
/// Block bodies and operator pins are beside it, not in it: they are
/// content the node serves or promised to keep, whatever it keeps of state.
package struct StateBackend: Sendable {
    package let storage: NodeStorage
    package let scheme: StateRetention

    package init(storage: NodeStorage) {
        self.storage = storage
        scheme = storage.configuration.state
    }

    /// The blocks of the chain at `path` whose state is kept, counting its
    /// tip: nil when every state is.
    package func window(for path: ChainPath) -> UInt64? {
        storage.configuration.stateWindow(for: path)
    }

    // MARK: - Apply: what a block's storing and execution stored

    /// Keeps what storing a block wrote beside its body, `rest`, in the
    /// node's store: its spec and policy modules (and for a genesis the
    /// empty state it starts from). With all state kept, with the chain;
    /// otherwise the spec and policy modules with the chain at `path` while
    /// it is hosted, and any state with the block until it executes.
    /// `fetcher` reads the block.
    package func keepStored(
        _ rest: [SerializedVolume], ofBlock blockCID: String, at path: ChainPath, fetcher: any Fetcher
    ) async throws {
        guard !rest.isEmpty else { return }
        let volumes = try rest.sorted { $0.root < $1.root }.map(ValidatedVolume.init(trusting:))
        let roots = rest.map(\.root).sorted()
        guard scheme != .all else {
            try await storage.stores.root.storeVolumesLocal(volumes, retaining: [storage.retentionScope: roots])
            return
        }
        let rules = await storage.rules(ofBlock: blockCID, fetcher: fetcher)
        let retaining = [
            storage.scopes.rules(at: path): roots.filter(rules.contains),
            storage.scopes.reads(blockCID, at: path): roots.filter { !rules.contains($0) },
        ].filter { !$0.value.isEmpty }
        try await storage.stores.root.storeVolumesLocal(volumes, retaining: retaining)
    }

    /// Where a block a connect found valid keeps what is neither its body
    /// nor its parent's state, `rest`, of which `rules` are its spec and
    /// policy modules: with the chain when all state is kept, else only its
    /// rules, with the chain at `path` while it is hosted.
    package func keepWithValidBlock(
        _ rest: Set<String>, rules: Set<String>, at path: ChainPath
    ) -> (scope: String, roots: Set<String>) {
        scheme == .all ? (storage.retentionScope, rest) : (storage.scopes.rules(at: path), rest.intersection(rules))
    }

    // MARK: - Reads

    /// What a block read goes once it has executed, or was found invalid,
    /// when the operator does not keep all state.
    package func releaseReads(_ blockCID: String, at path: ChainPath) async {
        guard scheme != .all else { return }
        await storage.releaseReads(blockCID, at: path)
    }

    // MARK: - A start

    /// At a start: what a block read goes when the block has executed (a
    /// stop came between), or when the operator keeps all state.
    package func letGoOfReads() async {
        do {
            let broker = storage.stores.root
            for scope in try await broker.retainedScopes(prefix: storage.scopes.readsPrefix) {
                guard let (path, cid) = storage.scopes.block(named: scope, after: storage.scopes.readsPrefix) else { continue }
                if scheme == .all, let roots = try? await broker.retainedRoots(scope: scope) {
                    try await broker.releaseRetainedRoots(scope: scope, roots: roots)
                } else if try await storage.store.hasExecutedBlock(cid, at: path) {
                    await releaseReads(cid, at: path)
                }
            }
        } catch {
            storage.syncTrace("reads not let go of at start: \(error)")
        }
    }
}

extension NodeStorage {
    /// The state scheme the operator chose (`StateBackend`).
    package nonisolated var stateBackend: StateBackend { StateBackend(storage: self) }
}
