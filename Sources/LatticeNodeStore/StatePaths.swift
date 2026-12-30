import Foundation
import cashew

/// Where each node of a chain's state sits when the state is stored by
/// position (node design §4.9c): one row per node, at a path, replaced in
/// place when the state changes.
///
/// A path is the node's place in the state, never its hash. The state's root
/// is at the empty path. A child of a node that is no trie (the four
/// sub-tries under `LatticeState`) is at its parent's path, its property's
/// name and a 0 byte. A trie node is at its parent's path and its own
/// prefix: in a compressed radix trie a node's path is the part of every key
/// below it that it and its ancestors spell, and every path below a trie
/// node's child begins with that child's edge. A 0xFF byte occurs in no
/// path, so a path followed by 0xFF bounds every path below it.
///
/// A trie's keys are visible ASCII, one byte a character (spec §3.5); a
/// character of any other kind could make one edge's bytes begin another's,
/// so a key holding one is refused (`Failure.unplaceableKey`), never placed
/// wrong.
package enum StatePaths {
    /// A change to a chain's rows, applied in order.
    package enum Change: Equatable, Sendable {
        /// The node `cid`, `bytes` its encoding, is the row at `path`.
        case put(path: Data, cid: String, bytes: Data)
        /// No row has a path in `from..<to`.
        case clear(from: Data, to: Data)
    }

    package enum Failure: Error, Equatable {
        /// A node that does not encode, or whose bytes do not decode.
        case unencodable(String)
        /// A trie key with a character that is not one ASCII byte.
        case unplaceableKey(String)
        /// A node the state names that no source holds.
        case missing(String)
    }

    /// What `move` reads of the table it moves: the rows of one state.
    package protocol Rows {
        /// The node at exactly `path`, if the table has one there.
        func row(at path: Data) throws -> (cid: String, bytes: Data)?
    }

    /// What follows every path below a node's.
    static let end: UInt8 = 0xFF
    /// What follows a property's name in a path.
    static let separator: UInt8 = 0x00

    /// The changes that move a table holding the rows of one state to the
    /// rows of `root`, whatever state the table holds: the parent's (the
    /// usual move, one block on), another branch's, or none. From the root
    /// down, a node whose CID is the row's at its place stays, with all
    /// below it. Any other is put at its place; a child whose CID is the
    /// one the replaced row named at the same edge stays where it is, with
    /// all below it; every other row below is cleared. So what is written
    /// is what differs, and one row is read for each node written.
    ///
    /// A node of `root` that is not loaded is read from `source` by CID.
    ///
    /// A state deep enough is finished on another thread while this one
    /// waits (`deep`), so `rows` and `source` must not need a lock the
    /// caller holds.
    package static func move(
        _ rows: some Rows, to root: any Header, source: (String) throws -> Data?
    ) throws -> [Change] {
        var changes: [Change] = []
        try move(root, at: Data(), rows: rows, source: source, into: &changes)
        return changes
    }

    private static func move<H: Header>(
        _ header: H, at path: Data, rows: some Rows, source: (String) throws -> Data?, into changes: inout [Change]
    ) throws {
        let held = try rows.row(at: path)
        if held?.cid == header.rawCID { return }
        let (node, bytes) = try load(header, source: source)
        changes.append(.put(path: path, cid: header.rawCID, bytes: bytes))
        // The children the replaced row named, by property: a child named
        // again holds its place with all below it.
        let replaced = held.flatMap { H.NodeType(data: $0.bytes) }
        let trie = node is any RadixNode || node is any MerkleDictionary
        var kept: [(from: Data, to: Data)] = []
        for property in node.properties().sorted() {
            guard let child = node.get(property: property) else { continue }
            guard trie else {
                let place = path + Data(property.utf8) + [separator]
                kept.append((place, place + [end]))
                try deep { try move(child, at: place, rows: rows, source: source, into: &changes) }
                continue
            }
            let edge = path + (try pathBytes(of: property))
            // Named again at its edge: everything under the edge is its.
            if replaced?.get(property: property)?.rawCID == child.rawCID {
                kept.append((edge, edge + [end]))
                continue
            }
            // Otherwise only what is under its own place (its prefix may
            // differ from the replaced child's): the rest under the edge goes.
            let place = try moveTrieChild(child, under: path, rows: rows, source: source, into: &changes)
            kept.append((place, place + [end]))
        }
        clear(below: path, keeping: kept, into: &changes)
    }

    /// Moves a trie child to its place, its parent's path and its prefix,
    /// and returns that place.
    private static func moveTrieChild<C: Header>(
        _ child: C, under path: Data, rows: some Rows, source: (String) throws -> Data?, into changes: inout [Change]
    ) throws -> Data {
        let (node, _) = try load(child, source: source)
        guard let radix = node as? any RadixNode else { throw Failure.unencodable(child.rawCID) }
        let place = path + (try pathBytes(of: radix.prefix))
        try deep { try move(C(rawCID: child.rawCID, node: node), at: place, rows: rows, source: source, into: &changes) }
        return place
    }

    /// `header`'s node and its bytes: as loaded, or read from `source`.
    private static func load<H: Header>(_ header: H, source: (String) throws -> Data?) throws -> (H.NodeType, Data) {
        if let node = header.node {
            guard let bytes = node.toData() else { throw Failure.unencodable(header.rawCID) }
            return (node, bytes)
        }
        guard let bytes = try source(header.rawCID) else { throw Failure.missing(header.rawCID) }
        guard let node = H.NodeType(data: bytes) else { throw Failure.unencodable(header.rawCID) }
        return (node, bytes)
    }

    /// Each loaded node under `root`, `root` included, with its bytes: what
    /// an execution made, when it is kept by hash rather than placed.
    package static func loadedNodes(of root: any Header) throws -> [(cid: String, bytes: Data)] {
        var nodes: [(cid: String, bytes: Data)] = []
        func walk(_ header: any Header) throws {
            guard let node = header.node else { return }
            guard let bytes = node.toData() else { throw Failure.unencodable(header.rawCID) }
            nodes.append((header.rawCID, bytes))
            for property in node.properties().sorted() {
                if let child = node.get(property: property) { try deep { try walk(child) } }
            }
        }
        try walk(root)
        return nodes
    }

    /// Every path below `path` but those in `kept` is a node it no longer has.
    private static func clear(below path: Data, keeping kept: [(from: Data, to: Data)], into changes: inout [Change]) {
        var from = path + [separator]
        let to = path + [end]
        for range in kept.sorted(by: { $0.from.lexicographicallyPrecedes($1.from) }) {
            if from.lexicographicallyPrecedes(range.from) {
                changes.append(.clear(from: from, to: range.from))
            }
            if from.lexicographicallyPrecedes(range.to) { from = range.to }
        }
        if from.lexicographicallyPrecedes(to) { changes.append(.clear(from: from, to: to)) }
    }

    /// A trie key's part as path bytes: one per character, each an ASCII
    /// character of one scalar.
    private static func pathBytes(of part: String) throws -> Data {
        guard part.allSatisfy({ $0.unicodeScalars.count == 1 && $0.isASCII }) else {
            throw Failure.unplaceableKey(part)
        }
        return Data(part.utf8)
    }
}
