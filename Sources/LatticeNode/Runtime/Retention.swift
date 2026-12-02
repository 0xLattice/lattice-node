import LatticeNodeCore
import LatticeNodeNet
import LatticeNodeStore

extension NodeRuntime {
    /// The loop's side of retention: what it lets go of as each level's tip
    /// moves (bodies beyond the working set, executed blocks' reads), and
    /// where each chain's state rows go: its act-on tip, with each step's
    /// facts (`NodeStore+State`, node design §4.9c). A move short of a node
    /// this node lacks is filled from peers off the loop, one chain at a
    /// time (`fillState`). The store holds what is kept; this holds only
    /// where the loop last left each chain. Only the loop touches it.
    struct Retention: Sendable {
        let storage: NodeStorage
        let state: StateBackend
        let remote: IvyRootContentSource
        let inputs: Inputs
        /// Blocks whose execution this step journaled, and each level's
        /// tip as of the last step: what the working set compares to let
        /// go of a body when the operator keeps none beyond it.
        var executedThisStep: [BodyKey] = []
        /// Blocks this step found invalid, whose bodies go after its effects.
        var excludedThisStep: [BodyKey] = []
        var bodyTips: [ChainPath: String] = [:]
        /// Each level's act-on tip its state rows were last sent to (none:
        /// send it at the next step), and the blocks executed or found
        /// invalid this step, whose reads go after it.
        var stateTips: [ChainPath: String] = [:]
        var readsDone: [BodyKey] = []
        /// A fill of a chain's state from peers, at most one a chain, and
        /// the chains whose last fill failed (for want of a peer, most
        /// likely): filled again when a session is ready or at maintenance.
        var fills: [ChainPath: Task<Void, Never>] = [:]
        var waiting: Set<ChainPath> = []

        /// The chains the operator's configuration hosts, a level that did
        /// not start among them: none of their data is let go of.
        private(set) var configured: Set<ChainPath>
        /// Chains left the configuration: their data is let go of once no
        /// running job is of a chain not configured.
        var releasing = false
        /// The release running off the loop, at most one: dropping a large
        /// chain's rows takes minutes on a slow volume, a batch a
        /// transaction, and the steps of the chains still hosted go on
        /// between them. It ends with `.released` and its number: one
        /// awaited before (`clear`) is not the one running.
        var releaseTask: Task<Void, Never>?
        var releases: UInt64 = 0

        init(storage: NodeStorage, state: StateBackend, remote: IvyRootContentSource, inputs: Inputs, configured: Set<ChainPath>) {
            self.storage = storage
            self.state = state
            self.remote = remote
            self.inputs = inputs
            self.configured = configured
        }

        /// The operator's configuration hosts `next` now: a chain it no
        /// longer hosts is let go of once none of its jobs runs (`release`).
        mutating func configure(_ next: Set<ChainPath>) {
            releasing = releasing || !configured.isSubset(of: next)
            configured = next
        }

        /// Lets go of the chains the configuration no longer hosts, off the
        /// loop, unless a job of theirs still runs (they store what they
        /// execute) or a release already does (this one starts when it
        /// ends).
        mutating func release(jobsRunning: Bool) {
            guard releasing, !jobsRunning, releaseTask == nil else { return }
            releasing = false
            releases += 1
            let (storage, inputs, configured, id) = (storage, inputs, configured, releases)
            releaseTask = Task {
                await storage.letGoOfChains(except: configured)
                inputs.yield(.released(id))
            }
        }

        /// The release numbered `id` ended.
        mutating func released(_ id: UInt64) {
            if id == releases { releaseTask = nil }
        }

        /// Before levels start: the running release ends first, as it may
        /// be letting go of one of them; then what a release cut short left
        /// of one is let go of (`NodeStorage.finishReleases`). Returns those
        /// whose release did not finish: they cannot start.
        mutating func clear(for starting: Set<ChainPath>) async throws -> Set<ChainPath> {
            await releaseTask?.value
            releaseTask = nil
            return try await storage.finishReleases(of: starting)
        }

        /// A start, before any step: what a run before left is let go of,
        /// and each chain's rows sent to its act-on tip.
        mutating func start(_ levels: [ChainPath: ChainCore]) async {
            // What a chain the configuration does not host left goes, off
            // the loop (`release`).
            releasing = true
            release(jobsRunning: false)
            // With no bodies kept beyond the working set, a start lets go
            // of the ones a run that kept them left, before any step.
            for (path, level) in levels { bodyTips[path] = level.snapshot.actOnTip }
            await storage.letGoOfBodies(except: bodyTips)
            await state.letGoOfReads()
            await settleState(levels)
        }

        /// A step's batch is durable: its executed and excluded blocks.
        mutating func persisted(_ batch: NodeBatch, configuration: NodeConfiguration) async {
            var persistedBodyKeys: [BodyKey] = []
            for (path, levelBatch) in batch.levels.sorted(by: { $0.path.count < $1.path.count }) {
                persistedBodyKeys += levelBatch.facts.flatMap(\.facts).compactMap { fact -> BodyKey? in
                    guard case .validation(let validation) = fact else { return nil }
                    return BodyKey(path: path, cid: validation.blockHash)
                }
            }
            if configuration.blockBodies == .none { executedThisStep.append(contentsOf: persistedBodyKeys) }
            readsDone.append(contentsOf: persistedBodyKeys)
            // A block found invalid is no block: its body goes after the
            // step's effects (`settleBodies`).
            for (path, levelBatch) in batch.levels {
                for case .exclusion(let excluded) in levelBatch.facts.flatMap(\.facts) {
                    excludedThisStep.append(BodyKey(path: path, cid: excluded.blockHash))
                    readsDone.append(BodyKey(path: path, cid: excluded.blockHash))
                }
            }
        }

        /// What an executed block, or one found invalid, read goes after
        /// the step.
        mutating func releaseReads() async {
            for key in readsDone { await state.releaseReads(key.cid, at: key.path) }
            readsDone.removeAll()
        }

        /// A level the operator no longer hosts. What it kept goes with its
        /// chain's data, once no job of it runs (`release`); a fill of its
        /// state stops.
        mutating func unhost(_ path: ChainPath) async {
            stateTips[path] = nil
            waiting.remove(path)
            // None writes after the chain's data is let go of.
            if let fill = fills.removeValue(forKey: path) {
                fill.cancel()
                await fill.value
            }
        }

        /// A session became ready, or a maintenance pass: the chains whose
        /// last fill failed are filled again.
        mutating func retryFills(_ levels: [ChainPath: ChainCore]) {
            for path in waiting.sorted(by: { $0.joined(separator: "/") < $1.joined(separator: "/") }) {
                waiting.remove(path)
                stateTips[path] = nil
            }
        }

        /// A fill of the chain at `path` ended: its rows are sent to its tip
        /// again at the next settle, or, when it failed, after a retry.
        mutating func filled(_ path: ChainPath, ok: Bool) {
            fills[path] = nil
            if ok { stateTips[path] = nil } else { waiting.insert(path) }
        }

        /// The act-on tips of `levels` the rows were not sent to yet, each
        /// marked sent: a persist moves the rows there with its facts.
        mutating func tips(_ levels: [ChainPath: ChainCore]) -> [ChainPath: StateTip] {
            var tips: [ChainPath: StateTip] = [:]
            for (path, level) in levels where stateTips[path] != level.snapshot.actOnTip {
                let block = level.snapshot.actOnTip
                guard !block.isEmpty, let header = level.tree.headerSnapshot(of: block) else { continue }
                stateTips[path] = block
                tips[path] = StateTip(block: block, height: level.snapshot.actOnHeight, root: header.postStateCID)
            }
            return tips
        }

        /// The chains whose rows a persist could not move to `tips` for a
        /// node this node lacks: each is filled from peers off the loop.
        mutating func behind(_ paths: [ChainPath], tips: [ChainPath: StateTip]) {
            for path in paths {
                guard let tip = tips[path], fills[path] == nil else { continue }
                SyncTrace.log(chain: path, "state rows short of \(tip.block): filling from peers")
                let (storage, remote, inputs) = (storage, remote, inputs)
                fills[path] = Task {
                    var ok = true
                    do {
                        try await storage.fillState(tip, at: path, remote: remote)
                    } catch {
                        SyncTrace.log(chain: path, "state fill failed: \(error)")
                        ok = false
                    }
                    inputs.yield(.stateFilled(path, ok: ok))
                }
            }
        }

        mutating func stop() async {
            for task in fills.values { task.cancel() }
            releaseTask?.cancel()
            for task in fills.values { await task.value }
            await releaseTask?.value
            fills = [:]
            releaseTask = nil
        }

        /// The bodies of the blocks this step found invalid go. Then the
        /// working set, when the operator keeps no bodies beyond it: a body
        /// stays while it is its chain's tip. One that executed this step
        /// and is not, and the tip another block replaced, are let go.
        mutating func settleBodies(_ levels: [ChainPath: ChainCore], configuration: NodeConfiguration) async {
            for key in excludedThisStep {
                await storage.releaseBody(key.cid, at: key.path)
            }
            excludedThisStep.removeAll()
            guard configuration.blockBodies == .none else { return }
            let executed = Dictionary(grouping: executedThisStep, by: \.path)
            executedThisStep.removeAll()
            for (path, level) in levels {
                let tip = level.snapshot.actOnTip
                var past = (executed[path] ?? []).map(\.cid)
                if let last = bodyTips[path], last != tip { past.append(last) }
                bodyTips[path] = tip
                past.removeAll { $0 == tip }
                if !past.isEmpty { await storage.letGo(ofBodies: past, at: path) }
            }
        }

        /// After a step's effects: the levels whose act-on tip moved with no
        /// persist to carry it (a step that only chose another executed
        /// branch, a start, a fill that ended) send their rows there in a
        /// transaction of their own.
        mutating func settleState(_ levels: [ChainPath: ChainCore]) async {
            let tips = tips(levels)
            guard !tips.isEmpty else { return }
            do {
                behind(try await storage.persistNodeBatch(NodeBatch(), tips: tips, logID: ""), tips: tips)
            } catch {
                // Facts are not at stake: the rows stay where they were, and
                // are sent again at the next settle.
                for path in tips.keys { stateTips[path] = nil }
                SyncTrace.log(chain: tips.keys.first ?? [], "state rows not moved: \(error)")
            }
        }
    }
}
