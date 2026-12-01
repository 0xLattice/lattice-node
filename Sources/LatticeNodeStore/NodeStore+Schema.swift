import Foundation
import Lattice
import UInt256
import VolumeBroker
import cashew

/// `node_metadata`: the store's identity singleton.
package struct NodeMetadataRow: NodeStoreRecord {
    package static let table = "node_metadata"
    private let row: Row

    package init(_ row: Row) { self.row = row }

    package var schemaEpoch: Int64 { get throws { try row.int("schema_epoch") } }
    package var nexusGenesisCID: String { get throws { try row.text("nexus_genesis_cid") } }
}

extension NodeStore {
    /// Epoch 56: a block's CID is indexed once, in `blocks`, which gives
    /// it an id in the order blocks come; `headers`, `accepted_blocks` and
    /// `child_proofs` are keyed by that id, so their inserts append, where
    /// each index by CID cost a random page an insert (node design §4.9d).
    /// Epoch 55: `accepted_blocks` rows are appended in the order blocks are
    /// weighed, found by a unique index on (chain, block), so a block's
    /// later facts update a recent page (node design §4.9d).
    /// Epoch 54: each hosted chain's block bodies are in a block store of
    /// its own, `blocks/<chain>.db` (`BlockStore`), rows appended with one
    /// index by CID; the node's own content is in `volumes/node.db`; the
    /// bundle cache (`volume-bundles.db`) and the body scopes are gone
    /// (node design §4.9d).
    /// Epoch 53: facts are DAG-CBOR and kept once through their block's
    /// `accepted_blocks` row, not a second index by id (node design §4.9d).
    /// Epoch 52: each hosted chain's state is in this store, by position
    /// and, for the window, by hash (`state_nodes`, `state_recent`,
    /// `state_tips`), moved with each step's facts; the Volume stores no
    /// longer hold state, and `state_diffs` is gone (node design §4.9c).
    /// Epoch 51: each Volume store is VolumeBroker schema v4, which keys a
    /// standard CID by its 32-byte digest and refuses v3; state.db and the
    /// Volume stores are one recovery unit, so all are rebuilt.
    /// Epoch 50: one Volume store per hosted chain, `volumes/<chain>.db`,
    /// replaces the one `volumes.db`; a store from before is not converted.
    /// Epoch 49: volumes.db is VolumeBroker schema v3, which drops the second
    /// index by root and refuses v2. state.db and volumes.db are one recovery
    /// unit, so both are rebuilt.
    /// Epoch 48: each fact is kept once, by id, with the staged batch that
    /// first held it; the batch journal is gone and boot restores from the
    /// facts. A block fact no longer carries its state diff: `state_diffs`
    /// keeps it for the state window. A child proof names its entries by
    /// CID.
    /// Epoch 47: block facts record the block's `parentState`, which an
    /// attributed run checks before crediting a child block (§9.10). Older
    /// child-chain facts lack it and would read as the empty state.
    /// Epoch 46: weighed header material and credited child proofs live in
    /// this store, written with their facts. Older stores must be wiped; Nexus
    /// deterministically recreates the configured exact genesis.
    package static let currentSchemaEpoch: Int64 = 56

    package static func validateMetadata(
        in database: NodeSQLite,
        tableNames: Set<String>,
        schemaEpoch: Int64,
        nexusGenesisCID: String
    ) throws {
        guard tableNames.contains("node_metadata") else {
            throw NodeStoreError.wipeRequired("missing schema metadata")
        }
        let rows: [NodeMetadataRow]
        do {
            rows = try database.rows(
                NodeMetadataRow.self,
                "SELECT schema_epoch, nexus_genesis_cid FROM node_metadata WHERE singleton = 1"
            )
        } catch {
            throw NodeStoreError.wipeRequired("unreadable schema metadata")
        }
        // A malformed metadata column is a wipe, not a typed refusal: the
        // store is not this node's to repair.
        let changed = NodeStoreError.wipeRequired(
            "schema epoch or Nexus genesis changed"
        )
        guard rows.count == 1 else { throw changed }
        do {
            guard try rows[0].schemaEpoch == schemaEpoch,
                  try rows[0].nexusGenesisCID == nexusGenesisCID else {
                throw changed
            }
        } catch NodeStoreError.malformedRow {
            throw changed
        }
    }

    package static let expectedTables: Set<String> = Set([
        "node_metadata",
        "admission_facts",
        "accepted_blocks",
        "local_mempool_transactions",
        "core_meta",
        "stream_cursors",
        "blocks",
        "headers",
        "child_indexes",
        "child_proofs",
        "proof_entries",
    ]).union(stateTables)

    /// Owner: NodeStore.init — runs before the store exists, on an empty database.
    package static func createSchema(
        in database: NodeSQLite,
        schemaEpoch: Int64,
        nexusGenesisCID: String
    ) throws {
        try database.transaction {
            try database.execute("""
                CREATE TABLE node_metadata (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    schema_epoch INTEGER NOT NULL,
                    nexus_genesis_cid TEXT NOT NULL
                )
                """)
            try database.execute(
                "INSERT INTO node_metadata (singleton, schema_epoch, nexus_genesis_cid) VALUES (1, ?1, ?2)",
                params: [
                    .int(schemaEpoch),
                    .text(nexusGenesisCID),
                ]
            )
            try createDataTables(in: database)
        }
    }

    private static func createDataTables(in database: NodeSQLite) throws {
        // Every fact once, kept forever, in the order the level took it:
        // `seq` is the level's staged batch that first held it and `ord`
        // its place in that batch, so a level reads back as one key range
        // and appends at its end. Payloads are DAG-CBOR. A fact is kept
        // once through its block's `accepted_blocks` row, which names the
        // block fact's place, whether the block was executed or excluded,
        // and the work contributions held (each a 32-byte digest of its
        // id): no second index by id, which cost a random insert a fact
        // (node design §4.9d). That row is appended in the order blocks are
        // weighed, with a rowid, and found by its unique index: a block's
        // validation and work come a few commits after its weigh and update
        // a recent page, where a row kept at its block's random key cost a
        // page each (72 MiB of 281 on the four-chain bench).
        try database.execute("""
            CREATE TABLE IF NOT EXISTS admission_facts (
                chain_path TEXT NOT NULL,
                seq INTEGER NOT NULL,
                ord INTEGER NOT NULL,
                payload BLOB NOT NULL,
                PRIMARY KEY (chain_path, seq, ord)
            ) WITHOUT ROWID
            """)
        try database.execute("""
            CREATE TABLE IF NOT EXISTS accepted_blocks (
                chain_path TEXT NOT NULL,
                block_id INTEGER NOT NULL,
                parent_cid TEXT,
                admission_seq INTEGER NOT NULL,
                fact_ord INTEGER NOT NULL,
                validated INTEGER NOT NULL DEFAULT \(BlockStatus.executed.rawValue),
                excluded INTEGER NOT NULL DEFAULT 0,
                works BLOB NOT NULL DEFAULT x'',
                UNIQUE (chain_path, block_id)
            )
            """)
        try database.execute("""
            CREATE TABLE IF NOT EXISTS local_mempool_transactions (
                transaction_cid TEXT PRIMARY KEY,
                added_at INTEGER NOT NULL CHECK (added_at >= 0)
            ) WITHOUT ROWID
            """)
        // The node runtime's weigh log id: written with the first chain fact.
        try database.execute("""
            CREATE TABLE IF NOT EXISTS core_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            ) WITHOUT ROWID
            """)
        try database.execute("""
            CREATE TABLE IF NOT EXISTS stream_cursors (
                chain_path TEXT NOT NULL,
                peer_key TEXT NOT NULL,
                log_id TEXT NOT NULL,
                position INTEGER NOT NULL CHECK (position >= 0),
                PRIMARY KEY (chain_path, peer_key)
            ) WITHOUT ROWID
            """)
        // A block's CID is indexed once, here: the id it is given, in the
        // order blocks come, keys `headers`, `accepted_blocks` and
        // `child_proofs`, so their rows and indexes append and only this
        // index takes a random key, a page an insert once it outgrows a
        // commit (the convention's one index from hash to number). Never
        // reused (AUTOINCREMENT): a row `forget` left naming an id finds
        // nothing, never a later block.
        try database.execute(
            "CREATE TABLE IF NOT EXISTS blocks (id INTEGER PRIMARY KEY AUTOINCREMENT, cid TEXT NOT NULL UNIQUE)"
        )
        // The evidence tables keep their rowid: their rows (a block node is
        // about 800 bytes) append in rowid order. Stored by CID with no
        // rowid, each insert split a page of large rows: headers wrote four
        // times as much.
        try database.execute(
            "CREATE TABLE IF NOT EXISTS headers (id INTEGER PRIMARY KEY, block BLOB NOT NULL, children_cid TEXT NOT NULL)"
        )
        try database.execute(
            "CREATE TABLE IF NOT EXISTS child_indexes (cid TEXT PRIMARY KEY, bytes BLOB NOT NULL)"
        )
        // A credited proof names its entries by CID: the block nodes and
        // child indexes `headers` and `child_indexes` hold are read from
        // there, and only the rest (a carrier's node and child index when
        // no level weighed it) is kept in `proof_entries`, once per CID.
        try database.execute(
            "CREATE TABLE IF NOT EXISTS child_proofs (chain TEXT NOT NULL, child_id INTEGER NOT NULL, root TEXT NOT NULL, entries TEXT NOT NULL, PRIMARY KEY (chain, child_id, root))"
        )
        try database.execute(
            "CREATE TABLE IF NOT EXISTS proof_entries (cid TEXT PRIMARY KEY, bytes BLOB NOT NULL)"
        )
        try createStateTables(in: database)
    }
}
