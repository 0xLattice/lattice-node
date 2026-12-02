import Foundation
import Lattice
import LatticeNodeAPI
import LatticeNodeCore
import cashew
@testable import LatticeNode

/// Shorthands tests use to seed a store or fetch a root: each the one-item
/// form of what the node does.
extension NodeStorage {
    /// `storeValidBlocks` of one block. Returns the CIDs of the transactions
    /// it carries; throws when it was not stored.
    @discardableResult
    nonisolated func storeValidBlock(
        _ cid: String, decoded: Block? = nil, at path: ChainPath, from fetcher: any Fetcher
    ) async throws -> [String] {
        guard let transactions = try await storeValidBlocks([(cid, decoded)], at: path, from: fetcher)[cid] else {
            throw NodeAPIError.unresolvedTransactionContent
        }
        return transactions
    }

    /// Stores an execution's materialized post-state: every Volume the
    /// execution loaded, each as its own boundary.
    static func storeExecutedState(_ state: LatticeState, in storer: any VolumeStorer) async throws {
        try await storeLoaded(LatticeStateHeader(node: state), in: storer)
    }

    private static func storeLoaded(_ header: any Header, in storer: any VolumeStorer) async throws {
        guard isLoaded(header) else { return }
        if let volume = header as? any Volume {
            try await volume.store(storer: storer)
        }
        for child in children(of: header) {
            try await storeLoaded(child, in: storer)
        }
    }

    private static func isLoaded<H: Header>(_ header: H) -> Bool { header.node != nil }
}

extension NodeStore {
    /// `stageNodeFacts` of one level.
    func stageChainFacts(
        _ batches: [BlockImportBatch],
        logID: String,
        cursors: [String: StreamCursor] = [:],
        at path: ChainPath = ["Nexus"]
    ) throws {
        try stageNodeFacts([NodeFactBatch(path: path, facts: batches, cursors: cursors)], logID: logID)
    }
}

extension ChainCreation {
    /// Whether `path` was created here (its spec is under `specs/`).
    static func isCreated(_ path: String, layout: HostLayout) -> Bool {
        FileManager.default.fileExists(atPath: layout.childSpec(for: path).path)
    }
}

extension IvyRootContentSource {
    /// `withRootTracing` without the trace.
    func withRoot<T: Sendable>(
        _ rootCID: String,
        operation: @Sendable (Session) async throws -> T
    ) async rethrows -> T {
        try await withRootTracing(rootCID, operation: operation).value
    }
}
