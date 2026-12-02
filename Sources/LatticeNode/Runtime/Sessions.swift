import Foundation
import Ivy
import LatticeNodeCore
import LatticeNodeNet

extension NodeRuntime {
    /// The overlay sessions, one per peer key, and the hosts each level has
    /// met. Every change publishes what the ready sessions' hellos
    /// advertised (`PeerCapabilities`), which the content layer and
    /// maintenance read; what else follows a change it returns
    /// (`Change`), for the loop to dispatch. Only the loop touches it.
    struct Sessions: Sendable {
        struct Session: Sendable {
            let peer: AuthenticatedPeer
            let id: UInt64
            var ready = false
            /// What this session's hello said the peer speaks beyond version 6.
            var capabilities: Set<String> = []
            /// The hello this node last sent on the session.
            var sentHello: Data?
            var coreID: LatticeNodeCore.PeerID { .init(key: peer.key.hex, session: id) }
        }

        /// What a change did to the ready sessions.
        struct Change: Sendable {
            /// More sessions are ready than before.
            var gained = false
            /// The last ready session went.
            var lastGone = false
        }

        private let capabilities: PeerCapabilities
        private var byKey: [String: Session] = [:]
        private var next: UInt64 = 1
        /// The keys of the peers connected now hosting each chain.
        private var met = ConnectedHosts()

        init(capabilities: PeerCapabilities) {
            self.capabilities = capabilities
        }

        /// The ready sessions, oldest first.
        var ready: [Session] { byKey.values.filter(\.ready).sorted { $0.id < $1.id } }
        var anyReady: Bool { byKey.values.contains(where: \.ready) }
        /// Every session, ready or not.
        var count: Int { byKey.count }

        /// The session of `key`, whichever it is.
        func any(_ key: String) -> Session? { byKey[key] }

        /// The session `peer` is, by key and session: ready or not.
        func current(_ peer: AuthenticatedPeer) -> Session? {
            guard let session = byKey[peer.key.hex], session.peer.sessionID == peer.sessionID else { return nil }
            return session
        }

        /// The session `peer` is, once its hello was taken.
        func ready(_ peer: AuthenticatedPeer) -> Session? {
            current(peer).flatMap { $0.ready ? $0 : nil }
        }

        /// The live, ready session the core's peer names.
        func ready(_ peer: LatticeNodeCore.PeerID) -> Session? {
            guard let session = byKey[peer.key], session.id == peer.session, session.ready else { return nil }
            return session
        }

        /// A session of `key` that `id` still names and that is not ready.
        func waiting(_ key: String, id: UInt64) -> Session? {
            guard let session = byKey[key], session.id == id, !session.ready else { return nil }
            return session
        }

        /// A new session with `peer`, `hello` sent on it, in place of the
        /// one its key had, which it returns.
        mutating func open(_ peer: AuthenticatedPeer, hello: Data?) -> (session: Session, replaced: Session?, change: Change) {
            let before = ready.count
            let session = Session(peer: peer, id: next, sentHello: hello)
            let replaced = byKey.updateValue(session, forKey: peer.key.hex)
            next += 1
            return (session, replaced, changed(from: before))
        }

        /// `session` as its hello left it.
        mutating func update(_ session: Session) -> Change {
            let before = ready.count
            byKey[session.peer.key.hex] = session
            return changed(from: before)
        }

        /// The session of `key` ended: it is no level's host.
        mutating func close(_ key: String) -> Change {
            let before = ready.count
            byKey[key] = nil
            for path in met.keys.keys { met.keys[path]?.remove(key) }
            return changed(from: before)
        }

        /// The hello sent on the session of `key` now.
        mutating func sent(_ hello: Data, to key: String) {
            byKey[key]?.sentHello = hello
        }

        /// The chain's own current peers: every ready session for the root;
        /// for a child, those whose hello named it or that `currentPeers`
        /// (its rendezvous) names.
        func hosts(of path: ChainPath, root: ChainPath, currentPeers: Set<String>?) -> [Session] {
            let hosting = ChainHandshake.hosting(path)
            return byKey.values.filter {
                $0.ready && (path == root || $0.capabilities.contains(hosting)
                    || currentPeers?.contains($0.peer.id.publicKey) == true)
            }
        }

        /// `path`'s hosts are `hosts` now: true when one of them was not
        /// met before.
        mutating func meet(_ path: ChainPath, _ hosts: [Session]) -> Bool {
            met.update(path, Set(hosts.map(\.peer.id.publicKey)))
        }

        /// A level no longer hosted.
        mutating func drop(_ path: ChainPath) {
            met.keys[path] = nil
        }

        private func changed(from before: Int) -> Change {
            let ready = ready
            capabilities.set(ready.map { ($0.peer, $0.capabilities) })
            return Change(gained: ready.count > before, lastGone: ready.isEmpty && before > 0)
        }
    }
}
