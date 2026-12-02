import Foundation
import Ivy
import IvyWebSocket
import Lattice
import LatticeNodeAPI
import LatticeNodeCore
import Synchronization
import cashew
import LatticeNodeSupport

extension NodeRuntime {
    /// Everything the loop task owns. Only the loop touches it. It takes
    /// each input, steps the core, and hands each effect, in order, to the
    /// component that runs it (`JobPool`, `BodyFetches`, `Retention`,
    /// `Counts`, `ReadModel`, `Maintenance`, `TransactionFetches`); a job's
    /// or a task's result comes back as an input.
    ///
    /// Its contract (docs/design/sync-architecture.md, "The loop's
    /// contract"): the core performs no I/O; the loop never waits for the
    /// network or long computation, nor on
    /// anything only the loop can finish; only the loop changes the core, by stepping it; a step's
    /// writes complete before what they make true is published (persist,
    /// then publish, then the rest); and every job and task has a rule for
    /// when it is superseded, listed there.
    struct Loop: Sendable {
        var core: NodeCore
        let storage: NodeStorage
        let ivy: Ivy
        let punch: PunchConnector
        /// Each session's outgoing sync messages, in order, surviving backpressure.
        let outbox: SessionOutbox
        /// Whether this node's overlay relays, as its hello says.
        let relays: Bool
        var configuration: NodeConfiguration
        var outputs: [ChainPath: LevelOutput]
        /// What RPC and the overlay read of the hosted levels, republished
        /// when the operator changes them.
        let levelReads: PublishedValue<[ChainPath: ChainReads]>
        let hosted: PublishedValue<Set<ChainPath>>
        /// Counts submissions on stale templates (`MiningMetrics`).
        let miningMetrics: MiningMetrics
        let inputs: Inputs
        let gate: NodeRuntimeInputGate
        let helloTimeout: Duration
        let remote: IvyRootContentSource
        let failStop: @Sendable (any Error) -> Void
        let peerMemory: PeerMemory?
        /// Each hosted child level's last template block, reused while
        /// nothing it was built from changes (`ChildTemplateCache`).
        let childTemplates = ChildTemplateCache()

        /// One overlay session per peer key; the core sees `(key, id)`.
        /// Every change publishes what the open sessions' hellos advertised.
        /// A session that opened is told what this node hosts and asked what
        /// it hosts: each level's rendezvous is announced and looked at again.
        var sessions: [String: Session] = [:] {
            didSet {
                let ready = sessions.values.filter(\.ready)
                remote.peerCapabilities.set(ready.sorted { $0.id < $1.id }.map { ($0.peer, $0.capabilities) })
                if ready.isEmpty { maintenance.sessionsClosed() }
                if ready.count > oldValue.values.filter(\.ready).count {
                    startNetworkMaintenance()
                    retention.retryFills(core.levels)
                }
            }
        }
        var nextSession: UInt64 = 1
        /// The keys of the peers connected now hosting each chain.
        var connectedHosts = ConnectedHosts()
        /// RPCs waiting on their answer, by reply ID.
        var replies: [UInt64: (path: ChainPath, reply: CheckedContinuation<NodeRuntimeReply, any Error>)] = [:]
        var nextReply: UInt64 = 1
        /// Submissions taken while their work's root tip was no longer the
        /// act-on tip, by reply ID, until the core judges their nonce: one
        /// it mines is counted stale (`MiningMetrics`), a refused one not.
        var staleWork: Set<UInt64> = []
        var wake: (time: Int64, task: Task<Void, Never>)?
        /// The operator's `.host`s, in order: the first waits for its
        /// starting levels' reads (`Retention.prepare`), the rest for it.
        var hosting: [(next: NodeConfiguration, reply: CheckedContinuation<Void, any Error>)] = []

        // The components each effect and result is dispatched to. Each owns
        // its own state; what one needs of another the loop reads and passes
        // in.

        /// The worker pool and its queues.
        var jobs: JobPool
        /// The body fetches, their waits and the body windows.
        var bodyFetches: BodyFetches
        /// The loop's side of retention: bodies, reads and state.
        var retention: Retention
        /// The read views and template digests published for RPC.
        var readModel: ReadModel
        /// Peer search, provider announcements and each chain's current
        /// peers.
        var maintenance: Maintenance
        /// Announced transactions being fetched and recently fetched.
        var transactionFetches: TransactionFetches

        struct Session {
            let peer: AuthenticatedPeer
            let id: UInt64
            var ready = false
            /// What this session's hello said the peer speaks beyond version 6.
            var capabilities: Set<String> = []
            /// The hello this node last sent on the session.
            var sentHello: Data?
            var coreID: LatticeNodeCore.PeerID { .init(key: peer.key.hex, session: id) }
        }

        init(
            core: NodeCore,
            storage: NodeStorage,
            ivy: Ivy,
            punch: PunchConnector,
            relays: Bool,
            configuration: NodeConfiguration,
            outputs: [ChainPath: LevelOutput],
            levelReads: PublishedValue<[ChainPath: ChainReads]>,
            hosted: PublishedValue<Set<ChainPath>>,
            templateDigest: PublishedValue<String>,
            miningMetrics: MiningMetrics,
            inputs: Inputs,
            gate: NodeRuntimeInputGate,
            helloTimeout: Duration,
            remote: IvyRootContentSource,
            workers: Int,
            failStop: @escaping @Sendable (any Error) -> Void,
            observeJob: JobObserver?,
            peerMemory: PeerMemory?
        ) {
            self.peerMemory = peerMemory
            self.gate = gate
            self.helloTimeout = helloTimeout
            self.core = core
            self.storage = storage
            self.ivy = ivy
            self.punch = punch
            self.outbox = SessionOutbox(ivy: ivy)
            self.relays = relays
            self.configuration = configuration
            self.outputs = outputs
            self.levelReads = levelReads
            self.hosted = hosted
            self.miningMetrics = miningMetrics
            self.inputs = inputs
            self.remote = remote
            self.bodyFetches = BodyFetches(storage: storage, remote: remote, inputs: inputs)
            let state = storage.stateBackend
            self.retention = Retention(
                storage: storage, state: state, remote: remote, inputs: inputs,
                configured: Set([configuration.chainPath] + configuration.hostedChildren)
            )
            self.readModel = ReadModel(inputs: inputs, templateDigest: templateDigest)
            self.transactionFetches = TransactionFetches(ivy: ivy, inputs: inputs)
            self.maintenance = Maintenance(ivy: ivy, inputs: inputs, capabilities: remote.peerCapabilities, peerMemory: peerMemory)
            self.jobs = JobPool(workers: workers, inputs: inputs, observeJob: observeJob)
            self.failStop = failStop
        }

        /// Returns false once the loop must end.
        mutating func handle(_ input: Input) async -> Bool {
            switch input {
            case .stop:
                return false
            case .event(let event):
                if case .tick = event { wake = nil }
                return await step(event)
            case .bodyStored(let path, let cid, let asked, let held):
                SyncTrace.log(
                    chain: path,
                    "body \(cid) fetch \(SyncTrace.ms(asked, held)) loop \(SyncTrace.ms(held, SyncTrace.now())) ms"
                )
                bodyFetches.stored(BodyKey(path: path, cid: cid))
                return await step(.level(path, .bodyFetched(cid: cid)))
            case .bodyWaiting(let path, let cid, let reason, let detail):
                guard bodyFetches.failed(BodyKey(path: path, cid: cid), reason, detail: detail) else { return true }
                return await step(.level(path, .bodyUnavailable(cid: cid)))
            case .helloDeadline(let key, let id):
                guard let session = sessions[key], session.id == id, !session.ready else { return true }
                sessions[key] = nil
                _ = await ivy.disconnectSession(ifCurrent: session.peer)
                return true
            case .jobDone(let id, let events, let times):
                if let times {
                    let label = events.first?.traceLabel ?? "empty"
                    SyncTrace.log(chain: core.rootPath, "job \(label) \(times.line(taken: SyncTrace.now()))")
                }
                let abandoned = jobs.finished(id)
                jobs.start(in: core)
                // A stopped level's job: what it reports is for no level,
                // or for one hosted again since, which starts over.
                guard !abandoned else {
                    releaseWhenIdle()
                    return true
                }
                for event in events {
                    // A connect without a verdict is a wait with its reason.
                    if case .level(let path, .connected(let results)) = event {
                        for verdict in results.map(\.verdict) {
                            guard let failure = verdict.retryFailure else { continue }
                            bodyFetches.connectFailed(BodyKey(path: path, cid: verdict.blockHash), failure)
                        }
                    }
                    guard await step(event) else { return false }
                }
                return true
            case .network(let network):
                let result = await receive(network)
                switch network {
                case .hello, .sync, .transactionAvailable: await gate.release()
                case .connected, .disconnected: break
                }
                // Peers are in every level's view; a message's step
                // refreshed the levels it ran.
                switch network {
                case .connected, .disconnected, .hello: refreshView()
                case .sync, .transactionAvailable: break
                }
                return result
            case .request(let path, let event, let reply):
                guard core.levels[path] != nil else {
                    reply.resume(throwing: NodeRuntimeError.unknownChain)
                    return true
                }
                let id = nextReply
                let mining = event(id)
                // A level with a backlog to execute (syncing) has no
                // template until it has executed it.
                if case .templateRequested = mining, !mined(path) {
                    reply.resume(throwing: TemplateError.executing)
                    return true
                }
                // Work is stale, as a pool counts it, when the tip its
                // block builds on is no longer the act-on tip: its block can
                // only be a side block. A change to what a template would
                // carry (the pool, a child) leaves it current. Work this node
                // does not know cannot be told.
                if case .submitWork(_, let workID, _) = mining,
                   let level = core.levels[path], let template = level.mining.templates.template(workID),
                   template.tipCID != level.snapshot.actOnTip {
                    staleWork.insert(id)
                }
                nextReply += 1
                replies[id] = (path, reply)
                return await step(.level(path, .mining(mining)))
            case .answer(let id, let result):
                answer(id, result)
                return true
            case .transactionFetched(let cid, let event):
                transactionFetches.fetched(cid)
                guard let event else { return true }
                return await step(event)
            case .maintenance:
                await maintenance.readPins(from: storage, configuration: configuration)
                startNetworkMaintenance()
                retention.retryFills(core.levels)
                await retention.settleState(core.levels)
                return true
            case .currentPeers(let current):
                maintenance.counted(current)
                let running = await meetHosts()
                refreshView()
                return running
            case .reproject(let path):
                readModel.reprojected(path)
                refreshView(path)
                return true
            case .released(let id):
                retention.changed(id)
                releaseWhenIdle()
                return true
            case .prepared(let id, let levels):
                retention.changed(id)
                return await started(levels)
            case .stateFilled(let path, let ok):
                retention.filled(path, ok: ok)
                await retention.settleState(core.levels)
                return true
            case .read(let read):
                read(core.levels)
                return true
            case .host(let next, let reply):
                hosting.append((next, reply))
                return hosting.count == 1 ? await host() : true
            case .maintenanceFinished:
                if maintenance.finished() { startNetworkMaintenance() }
                return true
            }
        }

        /// Lets go of the chains the configuration no longer hosts, once
        /// no running job is one of theirs (`Retention.release`).
        mutating func releaseWhenIdle() {
            let configured = retention.configured
            retention.release(jobsRunning: jobs.runs { !configured.contains($0) })
        }

        /// A maintenance pass (`Maintenance`), unless one runs: then the
        /// next.
        mutating func startNetworkMaintenance() {
            maintenance.start(core, sessionReady: sessions.values.contains(where: \.ready), configuration: configuration)
        }

        mutating func answer(_ id: UInt64, _ result: Result<NodeRuntimeReply, any Error>) {
            staleWork.remove(id)
            replies.removeValue(forKey: id)?.reply.resume(with: result)
        }

        /// Republish the read view when the act-on chain, the pool or the
        /// peers changed: the act-on chain by height (walked down from its
        /// top only as far as it changed), the pool listing and the digest.
        mutating func refreshView() {
            for path in core.levels.keys { refreshView(path) }
        }

        /// The views of `paths` and of the root, whose template digest
        /// names every level's tip and pool.
        mutating func refreshView(_ paths: Set<ChainPath>) {
            guard !paths.isEmpty else { return }
            for path in paths.union([core.rootPath]) { refreshView(path) }
        }

        /// One level's read view, from the core and what the other
        /// components hold of it (`ReadModel`).
        mutating func refreshView(_ path: ChainPath) {
            guard let level = core.levels[path], let output = outputs[path] else { return }
            let snapshot = level.snapshot
            let peers = hosts(of: path).count
            // Status names the wait of the block after the act-on tip.
            let waiting = bodyFetches.waiting(at: path, level: level, tip: snapshot.actOnTip)
            let (window, unavailable) = (bodyFetches.windows[path], bodyFetches.unavailable(at: path))
            let jobsQueued = jobs.waiting(at: path)
            readModel.refresh(
                path, level: level, snapshot: snapshot, core: core, output: output, peers: peers, waiting: waiting,
                window: window, unavailable: unavailable, jobsQueued: jobsQueued
            )
        }

        mutating func cancelAll() {
            for entry in replies.values { entry.reply.resume(throwing: NodeRuntimeError.stopped) }
            replies.removeAll()
            for entry in hosting { entry.reply.resume(throwing: NodeRuntimeError.stopped) }
            hosting.removeAll()
            wake?.task.cancel()
            bodyFetches.cancelAll()
        }
    }
}
