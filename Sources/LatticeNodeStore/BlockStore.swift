import Foundation
import Synchronization
import VolumeBroker
import cashew

/// What the node reads of a local store of Volumes, by CID: a chain's block
/// store (`BlockStore`) or the node's own (`DiskBroker`).
package protocol LocalVolumes: Sendable {
    func fetchDataLocal(cid: String) async -> Data?
    func fetchDataLocal(cids: Set<String>) async -> [String: Data]
    func fetchVolumeLocal(root: String) async -> SerializedVolume?
    func hasVolume(root: String) async -> Bool
}

extension DiskBroker: LocalVolumes {}

/// One hosted chain's block bodies, a file of its own (node design §4.9d):
/// each stored block's Volumes (its own, its transactions', its receipt
/// witness's) as rows appended in the order they come, a block's together
/// and each Volume's root first, with one narrow index by CID. Rows append,
/// so only the index takes a random key: one an entry.
///
/// A block is stored once: storing it again is nothing. A transaction two
/// blocks carry is a row of each, and each block's rows go with it alone;
/// nothing counts references. A block's rows say which other roots its
/// bundle names (its spec and policy modules, kept by the node's own
/// store), so a bundle served is the one served before.
///
/// Writes are serialized here; reads use a connection of their own and
/// never wait on a write.
package final class BlockStore: Sendable {
    private let writer: Mutex<NodeSQLite>
    private let reader: NodeSQLite

    package init(path: String) throws {
        let writer = try NodeSQLite(path: path)
        try writer.configureDurability()
        try writer.transaction {
            // `seq` is never reused (AUTOINCREMENT): a read of a block let
            // go of finds nothing, never a later block's rows.
            // `volume_end` on a Volume's root row, the seq of its last;
            // `block_end` and `rules` on a block's first row (its own
            // Volume's root), the seq of its last row and the roots its
            // bundle names beside its rows.
            try writer.execute("""
                CREATE TABLE IF NOT EXISTS content (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    cid BLOB NOT NULL,
                    bytes BLOB NOT NULL,
                    volume_end INTEGER,
                    block_end INTEGER,
                    rules TEXT
                )
                """)
            try writer.execute("CREATE INDEX IF NOT EXISTS content_by_cid ON content (cid)")
        }
        self.writer = Mutex(writer)
        reader = try NodeSQLite(path: path, create: false)
    }

    /// A block to store: its Volumes, its own first, and the roots its
    /// bundle names that are not among them.
    package struct Block: Sendable {
        package let cid: String
        package let volumes: [SerializedVolume]
        package let rules: [String]

        package init(cid: String, volumes: [SerializedVolume], rules: [String] = []) {
            self.cid = cid
            self.volumes = volumes
            self.rules = rules
        }
    }

    /// Stores `blocks` in one transaction, each not already held: its own
    /// Volume first, then the rest by root.
    package func store(_ blocks: [Block]) throws {
        try writer.withLock { database in
            try database.transaction {
                for block in blocks where try Self.blockRow(block.cid, in: database) == nil {
                    // A block's rows begin with its own Volume, which is
                    // what finds them.
                    guard let own = block.volumes.first(where: { $0.root == block.cid }) else {
                        throw NodeStoreError.corrupt("block \(block.cid) stored without its own Volume")
                    }
                    let volumes = [own] + block.volumes.filter { $0.root != block.cid }.sorted { $0.root < $1.root }
                    var first: Int64?
                    for volume in volumes {
                        guard let bytes = volume.entries[volume.root] else {
                            throw NodeStoreError.corrupt("Volume \(volume.root) stored without its root")
                        }
                        let root = try Self.append(volume.root, bytes, in: database)
                        if first == nil { first = root }
                        var last = root
                        for (cid, bytes) in volume.entries.sorted(by: { $0.key < $1.key }) where cid != volume.root {
                            last = try Self.append(cid, bytes, in: database)
                        }
                        try database.execute(
                            "UPDATE content SET volume_end = ?1 WHERE seq = ?2", params: [.int(last), .int(root)]
                        )
                    }
                    try database.execute(
                        "UPDATE content SET block_end = (SELECT MAX(seq) FROM content), rules = ?1 WHERE seq = ?2",
                        params: [block.rules.isEmpty ? .null : .text(block.rules.sorted().joined(separator: " ")), .int(first ?? 0)]
                    )
                }
            }
        }
    }

    /// Lets go of the block `cid`'s rows: false when it is not held.
    @discardableResult
    package func remove(_ cid: String) throws -> Bool {
        try writer.withLock { database in
            try database.transaction {
                guard let (seq, end, _) = try Self.blockRow(cid, in: database) else { return false }
                try database.execute("DELETE FROM content WHERE seq BETWEEN ?1 AND ?2", params: [.int(seq), .int(end)])
                return true
            }
        }
    }

    /// Every block held, by CID. A pass over the rows: for a start that
    /// lets go of bodies, which keeps few.
    package func blocks() throws -> [String] {
        var blocks: [String] = []
        try reader.forEach("SELECT cid FROM content WHERE block_end IS NOT NULL") { row in
            if let cid = Self.cid(row.value(0)) { blocks.append(cid) }
        }
        return blocks
    }

    /// Whether the block `cid` is held.
    package func holds(block cid: String) -> Bool {
        (try? Self.blockRow(cid, in: reader)) != nil
    }

    /// The roots of the Volumes held for the block `cid`, its own first;
    /// nil when it is not held.
    package func volumes(of cid: String) -> [String]? {
        guard let (seq, end, _) = try? Self.blockRow(cid, in: reader) else { return nil }
        var roots: [String] = []
        try? reader.forEach(
            "SELECT cid FROM content WHERE seq BETWEEN ?1 AND ?2 AND volume_end IS NOT NULL ORDER BY seq",
            params: [.int(seq), .int(end)]
        ) { row in
            if let root = Self.cid(row.value(0)) { roots.append(root) }
        }
        return roots
    }

    /// The roots served with the block `cid`, its own first: its Volumes
    /// and the roots it names beside them. Nil when it is not held.
    package func bundle(_ cid: String) -> [String]? {
        guard let roots = volumes(of: cid), let (_, _, rules) = try? Self.blockRow(cid, in: reader) else { return nil }
        return [cid] + Set(roots).union(rules).subtracting([cid]).sorted()
    }

    // MARK: - Reads

    package func fetchDataLocal(cid: String) async -> Data? {
        var found: Data?
        try? reader.forEach("SELECT bytes FROM content WHERE cid = ?1 LIMIT 1", params: [Self.key(cid)]) { row in
            found = row.blob(0)
        }
        return found
    }

    /// One query a batch of up to 500.
    package func fetchDataLocal(cids: Set<String>) async -> [String: Data] {
        var found: [String: Data] = [:]
        let all = Array(cids)
        for start in stride(from: 0, to: all.count, by: 500) {
            let chunk = all[start..<min(start + 500, all.count)]
            let marks = (1...chunk.count).map { "?\($0)" }.joined(separator: ", ")
            try? reader.forEach(
                "SELECT cid, bytes FROM content WHERE cid IN (\(marks))", params: chunk.map(Self.key)
            ) { row in
                if let cid = Self.cid(row.value(0)), let bytes = row.blob(1) { found[cid] = bytes }
            }
        }
        return found
    }

    package func fetchVolumeLocal(root: String) async -> SerializedVolume? {
        guard let (seq, end) = try? Self.volumeRow(root, in: reader) else { return nil }
        var entries: [String: Data] = [:]
        try? reader.forEach(
            "SELECT cid, bytes FROM content WHERE seq BETWEEN ?1 AND ?2", params: [.int(seq), .int(end)]
        ) { row in
            if let cid = Self.cid(row.value(0)), let bytes = row.blob(1) { entries[cid] = bytes }
        }
        return entries[root] == nil ? nil : SerializedVolume(root: root, entries: entries)
    }

    package func hasVolume(root: String) async -> Bool {
        (try? Self.volumeRow(root, in: reader)) != nil
    }

    // MARK: - Rows

    private static func append(_ cid: String, _ bytes: Data, in database: NodeSQLite) throws -> Int64 {
        var seq: Int64?
        try database.forEach(
            "INSERT INTO content (cid, bytes) VALUES (?1, ?2) RETURNING seq", params: [key(cid), .blob(bytes)]
        ) { row in seq = row.int(0) }
        guard let seq else { throw NodeStoreError.corrupt("a block row was not appended") }
        return seq
    }

    /// The first and last seq of the block `cid`'s rows, and the roots its
    /// bundle names beside them.
    private static func blockRow(_ cid: String, in database: NodeSQLite) throws -> (Int64, Int64, [String])? {
        var found: (Int64, Int64, [String])?
        try database.forEach(
            "SELECT seq, block_end, rules FROM content WHERE cid = ?1 AND block_end IS NOT NULL LIMIT 1",
            params: [key(cid)]
        ) { row in
            guard let seq = row.int(0), let end = row.int(1) else { return }
            let rules: [String] = if case .text(let text) = row.value(2) {
                text.split(separator: " ").map(String.init)
            } else { [] }
            found = (seq, end, rules)
        }
        return found
    }

    /// The first and last seq of the Volume `root`'s rows.
    private static func volumeRow(_ root: String, in database: NodeSQLite) throws -> (Int64, Int64)? {
        var found: (Int64, Int64)?
        try database.forEach(
            "SELECT seq, volume_end FROM content WHERE cid = ?1 AND volume_end IS NOT NULL LIMIT 1",
            params: [key(root)]
        ) { row in
            if let seq = row.int(0), let end = row.int(1) { found = (seq, end) }
        }
        return found
    }

    /// A CID's key: the 32-byte digest of a standard CID, the text of any
    /// other (as the state's rows and VolumeBroker key them).
    private static func key(_ cid: String) -> NodeSQLiteValue {
        standardCIDDigest(cid).map { .blob(Data($0)) } ?? .text(cid)
    }

    private static func cid(_ value: NodeSQLiteValue) -> String? {
        switch value {
        case .blob(let digest) where digest.count == 32: standardCIDText(digest: Array(digest))
        case .text(let text): text
        default: nil
        }
    }
}

extension BlockStore: LocalVolumes {}
