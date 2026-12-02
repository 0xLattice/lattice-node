import Crypto
import Foundation
import Lattice
import LatticeNodeCore
import LatticeNodeConfig

/// One level's durable part of a node step. `NodeStore` commits every item in
/// the enclosing array in one SQLite transaction.
package struct NodeFactBatch: Sendable {
    package let path: ChainPath
    package let facts: [BlockImportBatch]
    /// The level's state: what its executions produced and where its rows
    /// go (`StateStep`), moved in the same transaction.
    package var state: StateStep?
    package var headers: [StoredHeader] = []
    package var proofs: [StoredProof] = []
    package let cursors: [String: StreamCursor]

    package init(
        path: ChainPath,
        facts: [BlockImportBatch],
        state: StateStep? = nil,
        headers: [StoredHeader] = [],
        proofs: [StoredProof] = [],
        cursors: [String: StreamCursor]
    ) {
        self.path = path
        self.facts = facts
        self.state = state
        self.headers = headers
        self.proofs = proofs
        self.cursors = cursors
    }
}

extension NodeStore {
    /// Commit one whole node step across all affected levels. Content is
    /// durable before this runs; every header, proof, fact, normalized index
    /// row, and cursor for the step becomes visible atomically, and each
    /// level's state rows move with them (`moveState`). Returns the levels
    /// whose rows could not reach their tip for a node this store lacks.
    @discardableResult
    package func stageNodeFacts(_ levels: [NodeFactBatch], logID: String) throws -> [ChainPath] {
        struct PreparedRow {
            let facts: [(fact: ChainFact, payload: Data)]
        }
        struct PreparedLevel {
            let path: String
            let evidence: PreparedEvidence
            let rows: [PreparedRow]
            let cursors: [String: StreamCursor]
            let state: StateStep?
            let chain: ChainPath
        }

        guard Set(levels.map(\.path)).count == levels.count else {
            throw NodeStoreError.invalidConfiguration(
                "a node fact transaction contains a duplicate chain path"
            )
        }
        let prepared = try levels.map { level -> PreparedLevel in
            guard ChainAddress(level.path) != nil else {
                throw NodeStoreError.invalidConfiguration(
                    "chain path must be Nexus-rooted and consensus-valid"
                )
            }
            var rows: [PreparedRow] = []
            for batch in level.facts {
                rows.append(PreparedRow(facts: try batch.facts.map { ($0, try Self.encode($0)) }))
            }
            return PreparedLevel(
                path: level.path.joined(separator: "/"),
                evidence: try Self.prepareEvidence(
                    headers: level.headers, proofs: level.proofs, at: level.path
                ),
                rows: rows,
                cursors: level.cursors,
                state: level.state,
                chain: level.path
            )
        }

        return try database.transaction {
            if prepared.contains(where: { !$0.rows.isEmpty }) {
                try database.execute(
                    "INSERT OR IGNORE INTO core_meta (key, value) VALUES ('log_id', ?1)",
                    params: [.text(logID)]
                )
            }
            for level in prepared {
                try Self.writeEvidence(level.evidence, at: level.path, in: database)
                // Each batch that adds a fact takes the level's next seq; a
                // fact already held keeps the seq it was first staged in.
                var seq = try Self.lastSeq(at: level.path, in: database)
                for row in level.rows {
                    var added = false
                    for (ord, fact) in row.facts.enumerated() {
                        if try Self.stage(
                            fact.fact, payload: fact.payload, at: level.path, seq: seq + 1, ord: Int64(ord), in: database
                        ) { added = true }
                    }
                    if added { seq += 1 }
                }
                // An empty log id is an ended cursor: the peer does not run
                // this level (`StreamPage` with no log). It is a valid state.
                for (peerKey, cursor) in level.cursors.sorted(by: { $0.key < $1.key }) {
                    guard !peerKey.isEmpty,
                          let position = Int64(exactly: cursor.position) else {
                        throw NodeStoreError.invalidConfiguration(
                            "stream cursor is malformed"
                        )
                    }
                    try database.execute(
                        "INSERT INTO stream_cursors (chain_path, peer_key, log_id, position) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(chain_path, peer_key) DO UPDATE SET log_id = excluded.log_id, position = excluded.position",
                        params: [
                            .text(level.path), .text(peerKey),
                            .text(cursor.logID), .int(position),
                        ]
                    )
                }
            }
            var behind: [ChainPath] = []
            for level in prepared {
                guard let state = level.state else { continue }
                if try !Self.moveState(state, at: level.chain, in: database) { behind.append(level.chain) }
            }
            return behind
        }
    }

    /// Stages `fact` as the `ord`th of the level's batch `seq`, unless the
    /// level holds it: true when it was added. Whether it is held is read
    /// from its block's `accepted_blocks` row, which a block fact makes and
    /// each later fact of the block updates, in the same page while they
    /// come together. A block fact stated again must be the held one,
    /// byte for byte. Every fact but a block fact names a block the level
    /// weighed first.
    private static func stage(
        _ fact: ChainFact, payload: Data, at path: String, seq: Int64, ord: Int64, in database: NodeSQLite
    ) throws -> Bool {
        let block: String = switch fact {
        case .block(let fact): fact.blockHash
        case .work(let fact): fact.blockHash
        case .validation(let fact): fact.blockHash
        case .exclusion(let fact): fact.blockHash
        }
        let held = try database.row(
            AcceptedBlockRow.self,
            "SELECT admission_seq, fact_ord, validated, excluded, works FROM accepted_blocks WHERE chain_path = ?1 AND block_id = (SELECT id FROM blocks WHERE cid = ?2)",
            params: [.text(path), .text(block)]
        )
        let update: (sql: String, value: NodeSQLiteValue)
        switch fact {
        case .block(let blockFact):
            if let held {
                let stated = try database.row(
                    ImportFactRow.self,
                    "SELECT payload FROM admission_facts WHERE chain_path = ?1 AND seq = ?2 AND ord = ?3",
                    params: [.text(path), .int(try held.admissionSequence), .int(try held.factOrdinal)]
                )
                guard let stated else { throw NodeStoreError.corrupt("a block's row names a fact the log lacks") }
                guard try stated.payload == payload else { throw NodeStoreError.conflictingImportFact }
                return false
            }
            try append(payload, at: path, seq: seq, ord: ord, in: database)
            try database.execute(
                "INSERT INTO accepted_blocks (chain_path, block_id, parent_cid, admission_seq, fact_ord, validated) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params: [
                    .text(path), .int(try blockID(block, in: database)), blockFact.parentBlockHash.map(NodeSQLiteValue.text) ?? .null,
                    .int(seq), .int(ord), BlockStatus.header.sqlValue,
                ]
            )
            return true
        case .validation:
            guard let held else { throw NodeStoreError.corrupt("a validation names a block its chain has not weighed") }
            guard try held.status == .header else { return false }
            update = ("validated", BlockStatus.executed.sqlValue)
        case .exclusion:
            guard let held else { throw NodeStoreError.corrupt("an exclusion names a block its chain has not weighed") }
            guard try !held.excluded else { return false }
            update = ("excluded", .int(1))
        case .work:
            guard let held else { throw NodeStoreError.corrupt("work names a block its chain has not weighed") }
            let digest = Data(SHA256.hash(data: try encode(fact.id)))
            let works = try held.works
            guard !stride(from: 0, to: works.count, by: digest.count).contains(where: {
                works[works.startIndex + $0 ..< works.startIndex + $0 + digest.count] == digest
            }) else { return false }
            update = ("works", .blob(works + digest))
        }
        try append(payload, at: path, seq: seq, ord: ord, in: database)
        try database.execute(
            "UPDATE accepted_blocks SET \(update.sql) = ?1 WHERE chain_path = ?2 AND block_id = (SELECT id FROM blocks WHERE cid = ?3)",
            params: [update.value, .text(path), .text(block)]
        )
        return true
    }

    private static func append(_ payload: Data, at path: String, seq: Int64, ord: Int64, in database: NodeSQLite) throws {
        try database.execute(
            "INSERT INTO admission_facts (chain_path, seq, ord, payload) VALUES (?1, ?2, ?3, ?4)",
            params: [.text(path), .int(seq), .int(ord), .blob(payload)]
        )
    }

    /// The executed block's fact, which names the state it produced.
    package func blockFact(_ blockCID: String, at chainPath: [String]) throws -> ChainBlockFact? {
        guard let row = try database.row(
            ImportFactRow.self,
            """
            SELECT f.payload FROM accepted_blocks a JOIN admission_facts f
              ON f.chain_path = a.chain_path AND f.seq = a.admission_seq AND f.ord = a.fact_ord
            WHERE a.chain_path = ?1 AND a.block_id = (SELECT id FROM blocks WHERE cid = ?2)
            """,
            params: [.text(chainPath.joined(separator: "/")), .text(blockCID)]
        ), case .block(let fact) = try Self.decode(ChainFact.self, from: try row.payload) else { return nil }
        return fact
    }

    /// Convenience for seeding and focused store tests.
    package func stageChainFacts(
        _ batches: [BlockImportBatch],
        logID: String,
        cursors: [String: StreamCursor] = [:],
        at path: ChainPath = ["Nexus"]
    ) throws {
        try stageNodeFacts([
            NodeFactBatch(
                path: path,
                facts: batches,
                cursors: cursors
            ),
        ], logID: logID)
    }

    /// The level's newest seq, 0 when it holds no fact.
    package static func lastSeq(at path: String, in database: NodeSQLite) throws -> Int64 {
        try database.row(
            from: "admission_facts",
            "SELECT COALESCE(MAX(seq), 0) AS seq FROM admission_facts WHERE chain_path = ?1",
            params: [.text(path)]
        )?.int("seq") ?? 0
    }

    /// The host weigh-log id recorded with the first fact, if any.
    package func chainLogID() throws -> String? {
        try database.row(
            ChainFactMetadataRow.self,
            "SELECT value FROM core_meta WHERE key = 'log_id'"
        )?.value
    }

    package func chainCursors(at path: ChainPath = ["Nexus"]) throws -> [String: StreamCursor] {
        Dictionary(uniqueKeysWithValues: try database.rows(
            StreamCursorRow.self,
            "SELECT chain_path, peer_key, log_id, position FROM stream_cursors WHERE chain_path = ?1 ORDER BY peer_key",
            params: [.text(path.joined(separator: "/"))]
        ).map { row in
            (try row.peerKey, StreamCursor(
                logID: try row.logID,
                position: try row.position
            ))
        })
    }

    /// Every chain this store holds a fact, a cursor or a child proof of,
    /// or began to forget: one index seek per chain, not a pass over the
    /// rows.
    package func chainPaths() throws -> Set<ChainPath> {
        var paths = try forgetting()
        for (table, column) in [("admission_facts", "chain_path"), ("stream_cursors", "chain_path"), ("child_proofs", "chain")] {
            var last = ""
            while let chain = try database.row(
                from: table,
                "SELECT \(column) AS chain FROM \(table) WHERE \(column) > ?1 ORDER BY \(column) LIMIT 1",
                params: [.text(last)]
            )?.text("chain") {
                paths.insert(chain.split(separator: "/").map(String.init))
                last = chain
            }
        }
        return paths
    }

    /// How many of a chain's blocks, facts and state rows of each table one
    /// `forget` transaction drops. A chain of 300,000 blocks dropped in one
    /// transaction held the store 7 s on a laptop's SSD and minutes on a
    /// Fly volume, and every other chain's step waited for it; a batch
    /// takes tens of milliseconds.
    package static let forgetBatch: Int64 = 1000

    /// The chains a `forget` began and has not finished.
    package func forgetting() throws -> Set<ChainPath> {
        Set(try database.rows(ChainFactMetadataRow.self, "SELECT key, value FROM core_meta WHERE key LIKE 'forget %'").map {
            try $0.key.dropFirst("forget ".count).split(separator: "/").map(String.init)
        })
    }

    /// Drops part of what this store keeps for the chain at `path`, in a
    /// transaction of its own so the node's other writes come between;
    /// called again until it returns done. Each drops up to
    /// `forgetBatch` of its blocks (their index rows, and the header
    /// records of those no other chain holds too), of its facts, and of
    /// each table's state rows; the last its cursors, its child proofs and
    /// the proof entries no proof left names. Child indexes stay: a leaf
    /// chain's blocks carry no child, and all such blocks, on any chain,
    /// share one child index; telling which of a parent chain's another
    /// header still names takes a pass over every header.
    /// The first marks the chain (`forgetting`) until the last: one cut
    /// short is still held, and is finished before it is hosted again.
    /// Returns how many blocks' header records went, and whether nothing of
    /// the chain is left.
    package func forget(_ path: ChainPath, batch: Int64 = forgetBatch) throws -> (blocks: Int, done: Bool) {
        let chain = path.joined(separator: "/")
        let others = try chainPaths().map { $0.joined(separator: "/") }.filter { $0 != chain }.sorted()
        return try database.transaction {
            try database.execute(
                "INSERT OR IGNORE INTO core_meta (key, value) VALUES (?1, '')", params: [.text("forget " + chain)]
            )
            // A batch of one chain's rows of `table`, by its index: those up
            // to the batch's last key, or all when fewer are left. As SQL,
            // `name` naming the table, and its parameters.
            func batchOf(
                _ table: String, _ chainColumn: String, _ key: String, as name: String? = nil
            ) throws -> (String, [NodeSQLiteValue]) {
                let name = name ?? table
                let last = try database.query(
                    "SELECT \(key) AS key FROM \(table) WHERE \(chainColumn) = ?1 ORDER BY \(key) LIMIT 1 OFFSET ?2",
                    params: [.text(chain), .int(batch - 1)]
                ).first?["key"]
                // ?2 named either way: the parameters after it keep their place.
                guard let last else { return ("\(name).\(chainColumn) = ?1 AND ?2 IS NULL", [.text(chain), .null]) }
                return ("\(name).\(chainColumn) = ?1 AND \(name).\(key) <= ?2", [.text(chain), last])
            }
            let (blockBatch, blockParams) = try batchOf("accepted_blocks", "chain_path", "block_id", as: "a")
            let own = """
                SELECT a.block_id FROM accepted_blocks a
                WHERE \(blockBatch) AND NOT EXISTS (
                    SELECT 1 FROM accepted_blocks o
                    WHERE o.chain_path IN (\(others.indices.map { "?\($0 + 3)" }.joined(separator: ", ")))
                      AND o.block_id = a.block_id
                )
                """
            let params = blockParams + others.map { .text($0) }
            let blocks = try database.execute("DELETE FROM headers WHERE id IN (\(own))", params: params)
            try database.execute("DELETE FROM blocks WHERE id IN (\(own))", params: params)
            var dropped = 0
            for (table, chainColumn, key) in [
                ("accepted_blocks", "chain_path", "block_id"), ("admission_facts", "chain_path", "seq"),
                ("state_nodes", "chain", "path"), ("state_recent", "chain", "cid"),
            ] {
                let (rows, values) = try batchOf(table, chainColumn, key)
                dropped += try database.execute("DELETE FROM \(table) WHERE \(rows)", params: values)
            }
            guard dropped == 0 else { return (blocks, false) }
            var named: Set<String> = []
            for row in try database.rows(
                from: "child_proofs", "SELECT entries FROM child_proofs WHERE chain = ?1", params: [.text(chain)]
            ) {
                named.formUnion(try row.text("entries").split(separator: " ").map(String.init))
            }
            try database.execute("DELETE FROM child_proofs WHERE chain = ?1", params: [.text(chain)])
            // A proof entry goes once no proof left names it.
            let entries = try named.filter {
                try !database.query("SELECT 1 FROM proof_entries WHERE cid = ?1", params: [.text($0)]).isEmpty
            }
            if !entries.isEmpty {
                var kept: Set<String> = []
                for row in try database.rows(from: "child_proofs", "SELECT entries FROM child_proofs") {
                    kept.formUnion(try row.text("entries").split(separator: " ").map(String.init))
                }
                for cid in entries.subtracting(kept) {
                    try database.execute("DELETE FROM proof_entries WHERE cid = ?1", params: [.text(cid)])
                }
            }
            try database.execute("DELETE FROM stream_cursors WHERE chain_path = ?1", params: [.text(chain)])
            try database.execute("DELETE FROM state_tips WHERE chain = ?1", params: [.text(chain)])
            try database.execute("DELETE FROM core_meta WHERE key = ?1", params: [.text("forget " + chain)])
            return (blocks, true)
        }
    }
}

package struct ChainFactMetadataRow: NodeStoreRecord {
    package static let table = "core_meta"
    private let row: Row

    package init(_ row: Row) { self.row = row }
    package var key: String { get throws { try row.text("key") } }
    package var value: String { get throws { try row.text("value") } }
}

package struct StreamCursorRow: NodeStoreRecord {
    package static let table = "stream_cursors"
    private let row: Row

    package init(_ row: Row) { self.row = row }
    package var peerKey: String { get throws { try row.nonEmptyText("peer_key") } }
    package var logID: String { get throws { try row.text("log_id") } }
    package var position: UInt64 { get throws { try row.uint64("position") } }
}
