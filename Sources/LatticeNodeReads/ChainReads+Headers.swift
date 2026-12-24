import Foundation
import Lattice
import LatticeNodeAPI
import LatticeNodeNet
import LatticeNodeStore

extension ChainReads {
    /// The block `cid` and its ancestors, at most `limit` of them, newest
    /// first, each with the proofs this node credited it for: what a peer is
    /// sent for the same blocks (`getAncestors`), for a reader that checks a
    /// chain's work itself. Read from this node's own header records, so a
    /// block whose body it does not keep is answered for too. Nil when this
    /// chain has not accepted `cid`.
    public func blockHeaders(from cid: String, limit: Int) async -> BlockHeadersPage? {
        guard await accepted(cid) else { return nil }
        let limit = min(max(limit, 1), Self.maximumHeadersPage)
        var blocks: [(cid: String, bytes: Data)] = []
        var next: String? = cid
        while let current = next, blocks.count < limit {
            // Checked against its CID, as all a node hands on is.
            guard let bytes = await storage.blockNodeBytes(current),
                  let block = _contentBoundBlock(cid: current, data: bytes) else {
                next = nil
                break
            }
            blocks.append((current, bytes))
            next = block.parent?.rawCID
        }
        guard !blocks.isEmpty, let saved = try? storage.store.savedProofs(at: chainPath, for: blocks.map(\.cid)) else { return nil }
        var headers: [BlockHeadersPage.Header] = []
        var size = 0
        for (cid, bytes) in blocks {
            let proofs = (saved[cid] ?? []).compactMap { try? $0.serialize() }
            size += proofs.reduce(bytes.count) { $0 + $1.count }
            // The first is always answered, whatever it holds.
            if size > Self.maximumHeadersPageBytes, !headers.isEmpty {
                next = cid
                break
            }
            headers.append(.init(hash: cid, block: bytes, proofs: proofs))
        }
        return BlockHeadersPage(headers: headers, next: next)
    }
}
