import Foundation
import Lattice
import VolumeBroker
import cashew
import LatticeNodeAPI
import LatticeNodeConfig

/// Verified content in memory, for reads that would otherwise ask peers
/// again: the Volumes a body fetch derived for its block, whole, serve
/// the block's connect; what the operator's own reads asked of peers, the
/// entries as they asked for them, serves the next read (a template's
/// reads the block mined on it). Only the operator's own reads consult
/// it: a body's fetch reads only what it fetches itself.
///
/// Only the whole Volumes are Volumes this node derived itself, walking a
/// body it fetched to its end, as storing the block would derive them. A
/// peer chooses what it sends with a Volume, so nothing a peer sent is
/// kept as a Volume. Each entry was checked against its CID, and its
/// reader checks it again. It is not the Volume store: nothing here is
/// stored until a block's execution finds it valid.
///
/// A body goes when its block leaves every chain's body window (connected,
/// or off the best chain). Bounded in bytes, each entry charged as a
/// session charges it. When room is needed, what goes first: bodies put
/// for blocks in no window, then the entries reads asked for,
/// then bodies furthest ahead of their chain's next block to connect
/// (`order(bodies:leaving:)`), the least recently read first among equals.
/// What would go before everything it would have to evict is not kept. What
/// is evicted is fetched again when it is read: this decides only what is
/// asked of peers twice. What is put again replaces what is held.
package actor ReadCache: ContentSource {
    private enum Key: Hashable {
        /// A whole Volume a body's fetch derived for its block, by its root.
        case body(block: String, root: String)
        /// One entry a read asked for, by its CID.
        case entry(String)

        var root: String? {
            if case .body(_, let root) = self { root } else { nil }
        }
    }

    private struct Held {
        let entries: [String: Data]
        let bytes: Int
        /// When an entry was last read; a body's is its block's (`Body`).
        var read: UInt64 = 0
        var older: Key? = nil
        var newer: Key? = nil
    }

    /// A block's body: the roots of its Volumes held, and when it was last
    /// read. A body of a block in no window is in a list of them, oldest
    /// read first, linked through `older` and `newer`: the bodies that go
    /// first, in the order they go.
    private struct Body {
        let roots: [String]
        var read: UInt64
        var older: String? = nil
        var newer: String? = nil
    }

    /// Which goes first when room is needed: the greater.
    private typealias Rank = (Int, Int, UInt64)

    private var held: [Key: Held] = [:]
    /// The entries reads asked for, in recency order, a list linked
    /// through `older` and `newer`.
    private var oldest: Key?
    private var newest: Key?
    private var bodies: [String: Body] = [:]
    /// The held body Volumes each CID is in.
    private var containing: [String: Set<Key>] = [:]
    /// Each window block's distance from its chain's next block to connect.
    private var distances: [String: Int] = [:]
    /// The held bodies of blocks in no window, the bodies that go before a
    /// read's entries: the least and the most recently read.
    private var outsideOldest: String?
    private var outsideNewest: String?
    private var clock: UInt64 = 0
    private var bytes = 0
    private let maximumBytes: Int

    package init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
    }

    package var isEmpty: Bool { held.isEmpty }

    /// The bytes held now.
    package var heldBytes: Int { bytes }

    /// The window blocks whose distance from their chain's next block to
    /// connect (0 for that block) changed, each by its distance, and the
    /// blocks that left every window: the order their bodies are needed in.
    /// A block that left connected, its body stored, or left the best
    /// chain: its body goes now, not when room is needed. Kept until then,
    /// the bodies of connected blocks filled the bound on a long sync, a
    /// third of the node's memory, for reads that never came (§4.9d).
    package func order(bodies distances: [String: Int], leaving left: Set<String>) {
        for (block, distance) in distances where self.distances.updateValue(distance, forKey: block) == nil {
            if bodies[block] != nil { unlinkOutside(block) }
        }
        for block in left where self.distances.removeValue(forKey: block) != nil {
            evict(body: block)
        }
    }

    /// The whole Volume under `root`, when this node derived it and it is held.
    package func volume(_ root: String) -> SerializedVolume? {
        guard let key = containing[root]?.first(where: { $0.root == root }),
              let entries = held[key]?.entries else { return nil }
        touch(key)
        return SerializedVolume(root: root, entries: entries)
    }

    /// The whole Volumes a fetch of `block`'s body derived, when held: the
    /// Volumes storing the block derives.
    package func body(_ block: String) -> [SerializedVolume]? {
        bodies[block]?.roots.compactMap { root in
            held[.body(block: block, root: root)].map { SerializedVolume(root: root, entries: $0.entries) }
        }
    }

    package func fetch(_ cids: Set<String>) async -> [String: Data] {
        var found: [String: Data] = [:]
        for cid in cids {
            guard let key = held[.entry(cid)] != nil ? .entry(cid) : containing[cid]?.first,
                  let data = held[key]?.entries[cid] else { continue }
            found[cid] = data
            touch(key)
        }
        return found
    }

    /// Keeps the Volumes a fetch of `block`'s body derived, all or none.
    package func put(_ volumes: [SerializedVolume], block: String) {
        evict(body: block)
        var unique: [String: [String: Data]] = [:]
        for volume in volumes { unique[volume.root] = volume.entries }
        let charges = unique.mapValues(Self.charge)
        guard makeRoom(charges.values.reduce(0, +), for: rank(body: block, read: clock + 1)) else { return }
        clock += 1
        for (root, entries) in unique {
            let key = Key.body(block: block, root: root)
            held[key] = Held(entries: entries, bytes: charges[root] ?? 0)
            for cid in entries.keys { containing[cid, default: []].insert(key) }
            bytes += charges[root] ?? 0
        }
        bodies[block] = Body(roots: Array(unique.keys), read: clock)
        if distances[block] == nil { linkOutside(block) }
    }

    /// Keeps entries a read asked for, each on its own.
    package func put(entries: [String: Data]) {
        for (cid, data) in entries {
            let key = Key.entry(cid)
            evict(entry: key)
            let charge = Self.charge([cid: data])
            guard makeRoom(charge, for: (1, 0, UInt64.max - (clock + 1))) else { continue }
            clock += 1
            held[key] = Held(entries: [cid: data], bytes: charge, read: clock)
            link(key)
            bytes += charge
        }
    }

    /// `source`, with the entries a read asks of it kept here.
    package nonisolated func remembering(_ source: any ContentSource) -> any ContentSource {
        Remembering(source: source, cache: self)
    }

    private struct Remembering: ContentSource {
        let source: any ContentSource
        let cache: ReadCache

        func fetch(_ cids: Set<String>) async -> [String: Data] {
            let answer = await source.fetch(cids)
            await cache.put(entries: answer.filter { cids.contains($0.key) })
            return answer
        }
    }

    private static func charge(_ entries: [String: Data]) -> Int {
        entries.reduce(0) {
            $0 + $1.key.utf8.count + $1.value.count + NodeResourcePolicy.retainedEntryOverhead
        }
    }

    /// A body's rank: a block in no window first, then by distance.
    private func rank(body block: String, read: UInt64) -> Rank {
        guard let distance = distances[block] else { return (2, 0, UInt64.max - read) }
        return (0, distance, UInt64.max - read)
    }

    /// Evicts what goes before `rank` until `charge` fits. False, having
    /// evicted only what goes before it, when it does not.
    ///
    /// What goes first is found without looking at every body: once the
    /// cache is full, every put evicts, and a sort of the bodies a put was
    /// most of a long sync's CPU (§4.9d). A body in no window, the oldest
    /// read first, is the first of its list; a read's entry, the first of
    /// its own. Only when every body held is in a window, and what comes
    /// is a body in one, are the bodies looked through, for the furthest
    /// ahead.
    private func makeRoom(_ charge: Int, for rank: Rank) -> Bool {
        guard charge <= maximumBytes else { return false }
        while bytes + charge > maximumBytes {
            var first: (rank: Rank, body: String?)?
            if let block = outsideOldest, let body = bodies[block] {
                first = (self.rank(body: block, read: body.read), block)
            } else if let oldest, let entry = held[oldest] {
                first = ((1, 0, UInt64.max - entry.read), nil)
            } else if rank.0 == 0, let body = furthestAhead() {
                first = (body.rank, body.block)
            }
            guard let first, first.rank > rank else { return false }
            if let block = first.body {
                evict(body: block)
            } else if let oldest {
                evict(entry: oldest)
            }
        }
        return true
    }

    /// The held body of a window block furthest from its chain's next
    /// block to connect, the least recently read among equals.
    private func furthestAhead() -> (rank: Rank, block: String)? {
        var first: (rank: Rank, block: String)?
        for (block, body) in bodies {
            let candidate = self.rank(body: block, read: body.read)
            if first.map({ candidate > $0.rank }) ?? true { first = (candidate, block) }
        }
        return first
    }

    /// Puts `block`'s held body, of a block in no window, in its place in
    /// the list by when it was last read: at the newest end but for a block
    /// that just left its window, whose last read may be older.
    private func linkOutside(_ block: String) {
        guard let read = bodies[block]?.read else { return }
        var older = outsideNewest
        while let candidate = older, let body = bodies[candidate], body.read > read { older = body.older }
        let newer = older.flatMap { bodies[$0]?.newer } ?? (older == nil ? outsideOldest : nil)
        bodies[block]?.older = older
        bodies[block]?.newer = newer
        if let older { bodies[older]?.newer = block } else { outsideOldest = block }
        if let newer { bodies[newer]?.older = block } else { outsideNewest = block }
    }

    private func unlinkOutside(_ block: String) {
        guard let body = bodies[block] else { return }
        if let older = body.older { bodies[older]?.newer = body.newer } else if outsideOldest == block { outsideOldest = body.newer }
        if let newer = body.newer { bodies[newer]?.older = body.older } else if outsideNewest == block { outsideNewest = body.older }
        bodies[block]?.older = nil
        bodies[block]?.newer = nil
    }

    /// Makes `key` the most recently read.
    private func touch(_ key: Key) {
        clock += 1
        switch key {
        case .body(let block, _):
            bodies[block]?.read = clock
            if distances[block] == nil, outsideNewest != block {
                unlinkOutside(block)
                linkOutside(block)
            }
        case .entry:
            held[key]?.read = clock
            guard newest != key else { return }
            unlink(key)
            link(key)
        }
    }

    /// Puts held `key` at the newest end.
    private func link(_ key: Key) {
        held[key]?.older = newest
        held[key]?.newer = nil
        if let newest { held[newest]?.newer = key } else { oldest = key }
        newest = key
    }

    private func unlink(_ key: Key) {
        guard let entry = held[key] else { return }
        if let older = entry.older { held[older]?.newer = entry.newer } else { oldest = entry.newer }
        if let newer = entry.newer { held[newer]?.older = entry.older } else { newest = entry.older }
    }

    private func evict(entry key: Key) {
        guard held[key] != nil else { return }
        unlink(key)
        guard let entry = held.removeValue(forKey: key) else { return }
        bytes -= entry.bytes
    }

    private func evict(body block: String) {
        if distances[block] == nil { unlinkOutside(block) }
        guard let body = bodies.removeValue(forKey: block) else { return }
        for root in body.roots {
            let key = Key.body(block: block, root: root)
            guard let entry = held.removeValue(forKey: key) else { continue }
            for cid in entry.entries.keys {
                containing[cid]?.remove(key)
                if containing[cid]?.isEmpty == true { containing[cid] = nil }
            }
            bytes -= entry.bytes
        }
    }
}
