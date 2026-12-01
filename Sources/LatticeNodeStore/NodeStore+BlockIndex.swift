import Foundation
import Lattice
import UInt256
import VolumeBroker
import cashew

/// `accepted_blocks`: one weighed block's row: where its block fact is in
/// the level's log, and which of its later facts the level holds.
package struct AcceptedBlockRow: NodeStoreRecord {
    package static let table = "accepted_blocks"
    private let row: Row

    package init(_ row: Row) { self.row = row }

    package var admissionSequence: Int64 { get throws { try row.positiveInt("admission_seq") } }
    package var factOrdinal: Int64 { get throws { try row.int("fact_ord") } }
    package var status: BlockStatus {
        get throws {
            guard let status = BlockStatus(rawValue: try row.int("validated")) else {
                throw NodeStoreError.malformedRow(table: Self.table, column: "validated")
            }
            return status
        }
    }
    package var excluded: Bool { get throws { try row.int("excluded") != 0 } }
    package var works: Data { get throws { try row.blob("works") } }
}

extension NodeStore {
    /// The id of the block `cid` in `blocks`, given now if it has none:
    /// ids come in the order blocks do. Inside the caller's transaction.
    package static func blockID(_ cid: String, in database: NodeSQLite) throws -> Int64 {
        try database.execute("INSERT INTO blocks (cid) VALUES (?1) ON CONFLICT (cid) DO NOTHING", params: [.text(cid)])
        guard let id = try database.row(from: "blocks", "SELECT id FROM blocks WHERE cid = ?1", params: [.text(cid)]) else {
            throw NodeStoreError.corrupt("a block given an id has none")
        }
        return try id.int("id")
    }

    /// The store's database in a node's storage directory.
    package static func databasePath(storage: URL) -> URL {
        storage.appendingPathComponent("state.db")
    }

    /// Whether the store in `storage` holds blocks of `chainPath`, by a
    /// query only, never creating a store: false when there is none yet, an
    /// error when there is one that cannot be read. Opened read-write: a WAL
    /// database stopped cleanly has no -wal/-shm files, and SQLite opens it
    /// read-only only with them. Its callers are the node itself, or a CLI
    /// holding the storage lock.
    package static func holdsBlocks(of chainPath: String, storage: URL) throws -> Bool {
        let path = databasePath(storage: storage)
        guard FileManager.default.fileExists(atPath: path.path) else { return false }
        let database = try NodeSQLite(path: path.path, create: false)
        return !(try database.query(
            "SELECT 1 FROM accepted_blocks WHERE chain_path = ?1 LIMIT 1", params: [.text(chainPath)]
        )).isEmpty
    }

    package func hasAcceptedBlock(
        _ blockCID: String,
        at chainPath: [String] = ["Nexus"]
    ) throws -> Bool {
        guard CIDIdentity.isCanonical(blockCID) else {
            throw NodeStoreError.corrupt("invalid accepted block lookup")
        }
        return try !database.query(
            "SELECT 1 FROM accepted_blocks WHERE chain_path = ?1 AND block_id = (SELECT id FROM blocks WHERE cid = ?2) LIMIT 1",
            params: [.text(chainPath.joined(separator: "/")), .text(blockCID)]
        ).isEmpty
    }

    /// Whether `blockCID` is the genesis block of the chain at `chainPath`.
    package func isGenesis(_ blockCID: String, at chainPath: [String]) throws -> Bool {
        try !database.query(
            "SELECT 1 FROM accepted_blocks WHERE chain_path = ?1 AND block_id = (SELECT id FROM blocks WHERE cid = ?2) AND parent_cid IS NULL LIMIT 1",
            params: [.text(chainPath.joined(separator: "/")), .text(blockCID)]
        ).isEmpty
    }

    /// Whether this chain executed `blockCID`: its post-state is the state
    /// of a block this node validated, not one it has only weighed.
    package func hasExecutedBlock(_ blockCID: String, at chainPath: [String]) throws -> Bool {
        guard CIDIdentity.isCanonical(blockCID) else {
            throw NodeStoreError.corrupt("invalid executed block lookup")
        }
        return try !database.query(
            "SELECT 1 FROM accepted_blocks WHERE chain_path = ?1 AND block_id = (SELECT id FROM blocks WHERE cid = ?2) AND validated != ?3 LIMIT 1",
            params: [.text(chainPath.joined(separator: "/")), .text(blockCID), BlockStatus.header.sqlValue]
        ).isEmpty
    }
}
