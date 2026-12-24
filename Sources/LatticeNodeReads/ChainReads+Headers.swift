import Foundation
import Lattice
import LatticeNodeAPI
import LatticeNodeNet
import LatticeNodeStore

extension ChainReads {
    /// The block `cid` and its ancestors, at most `limit` of them, newest
    /// first, each with proofs of its work this node credited it for, at most
    /// `maximumProofsPerHeader`: for a reader that checks a chain's work
    /// itself, as a peer does with the answer to `getAncestors`. A block
    /// whose body this node does not keep is answered for from its header
    /// record. Each block is read as it is reached, so what is read is what
    /// is answered. Nil when this chain has not accepted `cid`; throws when
    /// the store cannot be read.
    public func blockHeaders(from cid: String, limit: Int) async throws -> BlockHeadersPage? {
        guard await accepted(cid) else { return nil }
        let limit = min(max(limit, 1), Self.maximumHeadersPage)
        var headers: [BlockHeadersPage.Header] = []
        var next: String? = cid
        while let current = next, headers.count < limit {
            // Checked against its CID, as all a node hands on is.
            guard let bytes = await storage.blockNodeBytes(current),
                  let block = _contentBoundBlock(cid: current, data: bytes) else {
                next = nil
                break
            }
            let proofs = try storage.store.savedProofs(
                at: chainPath, for: [current], atMost: Self.maximumProofsPerHeader
            )[current] ?? []
            headers.append(.init(hash: current, block: bytes, proofs: try proofs.map { try $0.serialize() }))
            next = block.parent?.rawCID
        }
        return headers.isEmpty ? nil : BlockHeadersPage(headers: headers, next: next)
    }
}
