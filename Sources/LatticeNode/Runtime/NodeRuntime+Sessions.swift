import Foundation
import Ivy
import Lattice
import LatticeNodeAPI
import LatticeNodeCore
import LatticeNodeSupport
import LatticeNodeStore

/// The overlay sessions: a connect, its hello and what it claims, its end,
/// and which sessions host each chain. A step of the core follows each
/// change the core sees.
extension NodeRuntime.Loop {
    // MARK: - Network → events

    mutating func receive(_ input: NodeRuntimeNetworkInput) async -> Bool {
        switch input {
        case .connected(let peer):
            guard peer.role == .endpoint else {
                _ = await ivy.disconnectSession(ifCurrent: peer)
                return true
            }
            let hello = helloPayload()
            let (opened, replaced, change) = sessions.open(peer, hello: hello)
            sessionsChanged(change)
            let (inputs, key) = (inputs, peer.key.hex)
            Timers.deadline(after: helloTimeout, generation: opened.id) { id in
                inputs.yield(.helloDeadline(peerKey: key, session: id))
            }
            // Built at each connect, so it names what is hosted now.
            if let hello {
                await outbox.send(to: peer, topic: OverlayTopic.overlayHello, payload: hello)
            }
            if peer.route != .direct {
                // A peer met through another is worth a connection of
                // its own. One that cannot be made leaves the relayed
                // session as it is, as libp2p's DCUtR does: the relay
                // bounds the routes it carries.
                let punch = punch
                Task { _ = await punch.upgrade(peer) }
            }
            if let replaced, replaced.ready {
                guard await step(.peerGone(replaced.coreID)) else { return false }
                // Forget the host it was, so the new session's hello wakes.
                return await meetHosts()
            }
        case .disconnected(let key):
            guard let session = sessions.any(key),
                  !(await ivy.connectedPeers).contains(session.peer.id) else { return true }
            sessionsChanged(sessions.close(key))
            maintenance.sessionLost(peers: sessions.count, configuration: configuration)
            if session.ready {
                guard await step(.peerGone(session.coreID)) else { return false }
                // Forget the host it was, so its reconnect wakes.
                return await meetHosts()
            }
        case .hello(let peer, let payload):
            // A ready session's later hello replaces its claims, if its
            // first hello said it sends them; otherwise it is ignored.
            guard var session = sessions.current(peer),
                  !session.ready || session.capabilities.contains(ChainHandshake.helloUpdates) else {
                return true
            }
                guard let remote = try? ChainHandshake.decode(payload),
                      (try? remote.validateCompatibility(
                          expectedNexusGenesisCID: configuration.nexusGenesisCID,
                          expectedChainPath: configuration.chainPath
                      )) != nil else {
                    // A later hello that does not hold is ignored: the
                    // session keeps the claims it has.
                    guard !session.ready else { return true }
                    sessionsChanged(sessions.close(peer.key.hex))
                    _ = await ivy.disconnectSession(ifCurrent: peer)
                    return true
                }
            let update = session.ready
            let before = session.capabilities
            session.ready = true
            session.capabilities = Set(remote.capabilities ?? [])
            // What is hosted may have changed since this node's hello
            // was sent, while the session was not yet ready to be told.
            var resend: Data?
            if !update, session.capabilities.contains(ChainHandshake.helloUpdates),
               let current = helloPayload(), current != session.sentHello {
                resend = current
                session.sentHello = current
            }
            sessionsChanged(sessions.update(session))
            if let resend { await outbox.send(to: peer, topic: OverlayTopic.overlayHello, payload: resend) }
            // Asked for a route when a peer cannot be dialled. A session
            // that is itself relayed cannot carry another.
            let peerRelays = session.capabilities.contains(ChainHandshake.relay)
            if peer.route == .direct,
               update ? peerRelays != before.contains(ChainHandshake.relay) : peerRelays {
                await ivy.setRelaying(peer.id, peerRelays)
            }
            guard !update else {
                // What it hosts changed: each chain's peers are counted again.
                func hosting(_ claims: Set<String>) -> Set<String> {
                    claims.filter { $0.hasPrefix(ChainHandshake.hosting([])) }
                }
                if hosting(before) != hosting(session.capabilities) { startNetworkMaintenance() }
                return await meetHosts()
            }
            guard await step(.peerReady(session.coreID)) else { return false }
            return await meetHosts()
        case .sync(let peer, let chainPath, let message):
            guard let session = sessions.ready(peer) else { return true }
            return await step(.received(session.coreID, chainPath, message))
        case .transactionAvailable(let peer, let cid):
            guard let session = sessions.ready(peer) else { return true }
            transactionFetches.fetch(cid, from: session.peer, as: session.coreID, levels: core.levels)
        }
        return true
    }

    /// This node's hello: what it speaks and hosts now.
    func helloPayload() -> Data? {
        try? ChainHandshake(
            nexusGenesisCID: configuration.nexusGenesisCID,
            chainPath: configuration.chainPath,
            capabilities: configuration.helloCapabilities(relays: relays)
        ).encode()
    }

    /// The chain's own current peers: every session for Nexus; for a
    /// child, those whose hello named it or its rendezvous names.
    func hosts(of path: ChainPath) -> [NodeRuntime.Sessions.Session] {
        sessions.hosts(of: path, root: core.rootPath, currentPeers: maintenance.currentPeers[path])
    }

    /// What follows a change to the ready sessions: when the last one went,
    /// what was announced is announced again by the next session's pass;
    /// when one more is ready, it is told what this node hosts and asked
    /// what it hosts (a maintenance pass), and the fills that failed for
    /// want of a peer run again.
    mutating func sessionsChanged(_ change: NodeRuntime.Sessions.Change) {
        if change.lastGone { maintenance.sessionsClosed() }
        if change.gained {
            startNetworkMaintenance()
            retention.retryFills(core.levels)
        }
    }

    /// A level with bodies waiting or in flight asks for them again when a host
    /// connects, a reconnect included: Bitswap sends its wants on every
    /// new connection. False when a step fail-stopped.
    mutating func meetHosts() async -> Bool {
        for path in core.ordered {
            let entered = sessions.meet(path, hosts(of: path))
            guard entered, let bodies = core.levels[path]?.bodies,
                  !bodies.parked.isEmpty || !bodies.requested.isEmpty else { continue }
            guard await step(.level(path, .providerJoined)) else { return false }
        }
        return true
    }
}
