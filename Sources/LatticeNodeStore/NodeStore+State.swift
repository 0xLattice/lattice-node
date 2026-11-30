import Foundation
import Lattice
import LatticeNodeCore
import cashew

/// The block a chain's state rows are the state of: the "state reflects
/// block X" marker, written with the rows.
package struct StateTip: Sendable, Equatable {
    package let block: String
    package let height: UInt64
    /// That block's post-state root.
    package let root: String

    package init(block: String, height: UInt64, root: String) {
        self.block = block
        self.height = height
        self.root = root
    }
}

/// `state_tips`: the block a chain's rows are the state of.
package struct StateTipRow: NodeStoreRecord {
    package static let table = "state_tips"
    private let row: Row

    package init(_ row: Row) { self.row = row }
    package var chain: ChainPath { get throws { try row.text("chain").split(separator: "/").map(String.init) } }
    package var tip: StateTip {
        get throws { StateTip(block: try row.text("block"), height: try row.uint64("height"), root: try row.text("root")) }
    }
}

/// One level's state in a node step (node design §4.9c): the states its
/// executions produced, in order, each with the block that produced it,
/// and where the rows go, the level's act-on tip.
package struct StateStep: Sendable {
    package struct Executed: Sendable {
        package let block: String
        package let height: UInt64
        /// The state it was executed over.
        package let prevState: String
        package let state: LatticeStateHeader

        package init(block: String, height: UInt64, prevState: String, state: LatticeStateHeader) {
            self.block = block
            self.height = height
            self.prevState = prevState
            self.state = state
        }
    }

    package var executed: [Executed]
    package var tip: StateTip?
    /// The blocks whose states `state_recent` keeps below the tip: nil keeps
    /// every state (`state: all`).
    package var window: UInt64?

    package init(executed: [Executed] = [], tip: StateTip?, window: UInt64?) {
        self.executed = executed
        self.tip = tip
        self.window = window
    }
}

/// A chain's state, stored by position and by hash (node design §4.9c):
///
/// - `state_nodes`: each node of the state of the block in `state_tips`, at
///   its place (`StatePaths`), with an index by CID;
/// - `state_recent`: each node a move took out of `state_nodes`, and each
///   node of a state executed off the rows' chain, by CID, with the height
///   of the block that did: what the window keeps of the states before;
/// - `state_tips`: the block the rows are the state of.
///
/// They move in the step's one transaction, with its facts, so a start finds
/// the rows at the state of a step it holds. A node moves from `state_nodes`
/// to `state_recent` in one statement pair, so a read by CID of any state in
/// the window finds it whatever snapshot the read holds. A CID is keyed by its
/// 32-byte digest when it is a standard CID, by its text otherwise.
extension NodeStore {
    static let stateTables: Set<String> = ["state_nodes", "state_recent", "state_tips"]

    static func createStateTables(in database: NodeSQLite) throws {
        try database.execute(
            "CREATE TABLE IF NOT EXISTS state_nodes (chain TEXT NOT NULL, path BLOB NOT NULL, cid BLOB NOT NULL, node BLOB NOT NULL, PRIMARY KEY (chain, path)) WITHOUT ROWID"
        )
        try database.execute("CREATE INDEX IF NOT EXISTS state_nodes_by_cid ON state_nodes (chain, cid)")
        try database.execute(
            "CREATE TABLE IF NOT EXISTS state_recent (chain TEXT NOT NULL, cid BLOB NOT NULL, height INTEGER NOT NULL, node BLOB NOT NULL, PRIMARY KEY (chain, cid)) WITHOUT ROWID"
        )
        try database.execute("CREATE INDEX IF NOT EXISTS state_recent_by_height ON state_recent (chain, height)")
        try database.execute(
            "CREATE TABLE IF NOT EXISTS state_tips (chain TEXT PRIMARY KEY, block TEXT NOT NULL, height INTEGER NOT NULL, root TEXT NOT NULL) WITHOUT ROWID"
        )
    }

    /// A CID as the state tables key it.
    static func stateKey(_ cid: String) -> NodeSQLiteValue {
        standardCIDDigest(cid).map { .blob(Data($0)) } ?? .text(cid)
    }

    static func stateCID(_ value: NodeSQLiteValue?) -> String? {
        switch value {
        case .blob(let digest)? where digest.count == 32: standardCIDText(digest: Array(digest))
        case .text(let text)?: text
        default: nil
        }
    }

    /// Nodes whose CID fixes their bytes and that every chain's first state
    /// starts from: the empty state and its empty sub-tries. A genesis is
    /// executed over them before any row exists.
    package static let emptyState: [String: Data] = {
        var nodes: [String: Data] = [:]
        for node in (try? StatePaths.loadedNodes(of: LatticeState.emptyHeader)) ?? [] { nodes[node.cid] = node.bytes }
        return nodes
    }()

    /// A chain's rows, as `StatePaths.move` reads them, on `database`.
    struct StateRows: StatePaths.Rows {
        let database: NodeSQLite
        let chain: String

        func row(at path: Data) throws -> (cid: String, bytes: Data)? {
            var found: (cid: String, bytes: Data)?
            try database.forEach(
                "SELECT cid, node FROM state_nodes WHERE chain = ?1 AND path = ?2",
                params: [.text(chain), .blob(path)]
            ) { step in
                guard let bytes = step.blob(1), let cid = NodeStore.stateCID(step.value(0)) else { return }
                found = (cid, bytes)
            }
            return found
        }
    }

    /// The node `cid` as `database` holds it for `chain`: in the rows, or
    /// kept by hash for the window.
    static func stateNode(_ cid: String, chain: String, in database: NodeSQLite) throws -> Data? {
        try stateNode(key: stateKey(cid), chain: chain, in: database)
    }

    private static func stateNode(key: NodeSQLiteValue, chain: String, in database: NodeSQLite) throws -> Data? {
        var found: Data?
        for sql in [
            "SELECT node FROM state_nodes INDEXED BY state_nodes_by_cid WHERE chain = ?1 AND cid = ?2 LIMIT 1",
            "SELECT node FROM state_recent WHERE chain = ?1 AND cid = ?2",
        ] {
            try database.forEach(sql, params: [.text(chain), key]) { found = $0.blob(0) }
            if found != nil { return found }
        }
        return nil
    }

    /// The nodes of `cids` any of `chains` holds, read on the store's read
    /// connection in one read transaction: what every read by CID of state
    /// asks first. A CID fixes its bytes, so any chain's copy is the one.
    /// One kept statement a table, run a chain at a time: an `IN` list of
    /// chains made SQLite build and drop a temporary table on every read.
    package nonisolated func stateNodes(_ cids: Set<String>, chains: [ChainPath]) -> [String: Data] {
        var found: [String: Data] = [:]
        var asked: [(cid: String, key: NodeSQLiteValue)] = []
        for cid in cids {
            if let held = Self.emptyState[cid] { found[cid] = held } else { asked.append((cid, Self.stateKey(cid))) }
        }
        guard !asked.isEmpty, !chains.isEmpty else { return found }
        let names = chains.map { $0.joined(separator: "/") }
        _ = try? reads.reading {
            for (cid, key) in asked {
                for chain in names {
                    if let held = try Self.stateNode(key: key, chain: chain, in: reads) { found[cid] = held; break }
                }
            }
        }
        return found
    }

    /// The node `cid` of any of `chains` (`stateNodes`).
    package nonisolated func stateNode(_ cid: String, chains: [ChainPath]) -> Data? {
        stateNodes([cid], chains: chains)[cid]
    }

    /// The block each chain's rows are the state of.
    package nonisolated func stateTips() throws -> [ChainPath: StateTip] {
        var tips: [ChainPath: StateTip] = [:]
        for row in try reads.rows(StateTipRow.self, "SELECT chain, block, height, root FROM state_tips") {
            tips[try row.chain] = try row.tip
        }
        return tips
    }

    /// The tag of what a fill read: no prune reaches it, and the move that
    /// reaches the tip tags it as the tip's.
    static let filling = UInt64(Int64.max)

    /// Nodes read from peers for a move short of them (a state below the
    /// window, a row lost), kept by hash so the move that reaches the tip
    /// finds them, however far the tip moves meanwhile.
    package func keepStateNodes(_ nodes: [(cid: String, bytes: Data)], at chain: ChainPath) throws {
        let chain = chain.joined(separator: "/")
        try database.transaction {
            try Self.keepRecent(nodes, chain: chain, height: Self.filling, in: database)
        }
    }

    /// Moves `step`'s chain's rows inside the caller's transaction: each
    /// executed state over the rows' own goes into the rows, any other is
    /// kept by hash; then the rows move to the tip, and what the window no
    /// longer keeps goes. False when the rows could not reach the tip for a
    /// node this store lacks: they stay at a state they hold, and their
    /// marker says which.
    static func moveState(_ step: StateStep, at path: ChainPath, in database: NodeSQLite) throws -> Bool {
        let chain = path.joined(separator: "/")
        let rows = StateRows(database: database, chain: chain)
        // What a state names and does not load: in the rows or kept by
        // hash, an earlier state of this step's included, since the
        // transaction reads its own writes.
        let source: (String) throws -> Data? = { cid in
            try emptyState[cid] ?? stateNode(cid, chain: chain, in: database)
        }
        // A node kept by hash is tagged with the height after the last
        // state that holds it: what the rows replace, with the height after
        // the marker's; a state off the rows' chain, with the height after
        // its own.
        let marked = try database.row(
            StateTipRow.self, "SELECT block, height, root FROM state_tips WHERE chain = ?1", params: [.text(chain)]
        )?.tip
        var root = marked?.root
        var block = marked?.block
        var height = marked?.height
        for executed in step.executed {
            let tip = StateTip(block: executed.block, height: executed.height, root: executed.state.rawCID)
            if root == nil || root == executed.prevState {
                let changes = try StatePaths.move(rows, to: executed.state, source: source)
                try apply(changes, at: chain, tip: tip, replacedAt: (height ?? tip.height) + 1, in: database)
                (root, block, height) = (tip.root, tip.block, tip.height)
            } else {
                try keepRecent(
                    try StatePaths.loadedNodes(of: executed.state), chain: chain, height: executed.height + 1, in: database
                )
            }
        }
        guard let tip = step.tip else { return true }
        var reached = true
        if root != tip.root || block != tip.block {
            do {
                // Another block of the same state moves the marker alone.
                let changes = root == tip.root ? [] : try StatePaths.move(rows, to: LatticeStateHeader(rawCID: tip.root), source: source)
                // A jump past states the rows never held (a reorganisation,
                // a catch-up): what it replaces may be held by any of them,
                // up to the one below the tip.
                try apply(changes, at: chain, tip: tip, replacedAt: max((height ?? tip.height) + 1, tip.height), in: database)
            } catch StatePaths.Failure.missing(_) {
                reached = false
            }
        }
        // What a fill read is the tip's now, and goes as the tip's state does.
        if reached {
            try database.execute(
                "UPDATE state_recent SET height = ?3 WHERE chain = ?1 AND height = ?2",
                params: [.text(chain), .int(Int64(clamping: filling)), .int(Int64(clamping: tip.height + 1))]
            )
        }
        // The window counts the tip: its states are the tip's and the
        // `window - 1` below it, so a node tagged at or below
        // `tip - window + 1` is in none of them.
        if let window = step.window, tip.height + 2 > window {
            try database.execute(
                "DELETE FROM state_recent WHERE chain = ?1 AND height < ?2",
                params: [.text(chain), .int(Int64(clamping: tip.height + 2 - window))]
            )
        }
        return reached
    }

    /// `changes` applied to `chain`'s rows, moving them to `tip`: each row
    /// a change replaces or clears is kept by hash, tagged `replacedAt`,
    /// first.
    private static func apply(
        _ changes: [StatePaths.Change], at chain: String, tip: StateTip, replacedAt: UInt64, in database: NodeSQLite
    ) throws {
        let height = NodeSQLiteValue.int(Int64(clamping: replacedAt))
        for change in changes {
            switch change {
            case .put(let path, let cid, let bytes):
                let key = stateKey(cid)
                try database.execute(
                    "INSERT INTO state_recent (chain, cid, height, node) SELECT chain, cid, ?3, node FROM state_nodes WHERE chain = ?1 AND path = ?2 AND cid != ?4 ON CONFLICT (chain, cid) DO UPDATE SET height = max(height, excluded.height)",
                    params: [.text(chain), .blob(path), height, key]
                )
                try database.execute(
                    "INSERT INTO state_nodes (chain, path, cid, node) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (chain, path) DO UPDATE SET cid = excluded.cid, node = excluded.node",
                    params: [.text(chain), .blob(path), key, .blob(bytes)]
                )
            case .clear(let from, let to):
                try database.execute(
                    "INSERT INTO state_recent (chain, cid, height, node) SELECT chain, cid, ?4, node FROM state_nodes WHERE chain = ?1 AND path >= ?2 AND path < ?3 ON CONFLICT (chain, cid) DO UPDATE SET height = max(height, excluded.height)",
                    params: [.text(chain), .blob(from), .blob(to), height]
                )
                try database.execute(
                    "DELETE FROM state_nodes WHERE chain = ?1 AND path >= ?2 AND path < ?3",
                    params: [.text(chain), .blob(from), .blob(to)]
                )
            }
        }
        try database.execute(
            "INSERT INTO state_tips (chain, block, height, root) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (chain) DO UPDATE SET block = excluded.block, height = excluded.height, root = excluded.root",
            params: [.text(chain), .text(tip.block), .int(Int64(clamping: tip.height)), .text(tip.root)]
        )
    }

    private static func keepRecent(
        _ nodes: [(cid: String, bytes: Data)], chain: String, height: UInt64, in database: NodeSQLite
    ) throws {
        for node in nodes where emptyState[node.cid] == nil {
            try database.execute(
                "INSERT INTO state_recent (chain, cid, height, node) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (chain, cid) DO UPDATE SET height = max(height, excluded.height)",
                params: [.text(chain), stateKey(node.cid), .int(Int64(clamping: height)), .blob(node.bytes)]
            )
        }
    }

    /// A chain no longer hosted: its state goes, inside the caller's
    /// transaction.
    static func dropState(at chain: String, in database: NodeSQLite) throws {
        for table in stateTables {
            try database.execute("DELETE FROM \(table) WHERE chain = ?1", params: [.text(chain)])
        }
    }
}
