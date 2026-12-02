import Foundation
import Ivy
import Lattice
import LatticeNodeAPI
import LatticeNodeCore
import LatticeNodeSupport
import LatticeNodeStore

/// The operator's `.host`: the levels a running node stops and starts.
extension NodeRuntime.Loop {
    /// Host the children the first `.host` lists, and only those: a
    /// level no longer listed stops with every level below it, and a
    /// newly listed one starts, parent first, as it would at boot, once
    /// its journal is read off the loop (`Retention.prepare`, then
    /// `started`). What a chain no longer configured stored is let go
    /// of off the loop once its level's running jobs end; listing it
    /// again waits for that release, then syncs it from peers. A level
    /// that cannot start is left out, and the error says why; its data
    /// stays, as it is still configured. False when a step fail-stopped.
    mutating func host() async -> Bool {
        guard let next = hosting.first?.next else { return true }
        do {
            try await storage.storePolicyModules(next.policyModules)
        } catch {
            return await answerHost(error)
        }
        let listed = Set(next.hostedChildren)
        retention.configure(listed.union([core.rootPath]))
        for path in core.ordered where path != core.rootPath && !listed.contains(path) {
            guard await step(.unhost(path)) else { return await answerHost(NodeRuntimeError.stopped) }
            retention.unhost(path)
        }
        for path in outputs.keys where core.levels[path] == nil {
            outputs[path] = nil
            readModel.drop(path)
            maintenance.drop(path)
            connectedHosts.keys[path] = nil
        }
        // A stopped level's body fetches would run on though nobody
        // wants them: no `cancelBody` comes from a level that is gone. Its RPCs would
        // wait for good: no answer comes from it either.
        bodyFetches.keep(only: Set(core.levels.keys))
        // A stopped level's jobs: a queued one never runs, and a running
        // one is cancelled, not awaited (it may wait on this loop), and
        // what it reports is dropped. Its chain is let go of once none
        // of them still runs: they store what they execute.
        jobs.abandon { core.levels[$0] == nil }
        releaseWhenIdle()
        for (id, entry) in replies where core.levels[entry.path] == nil {
            replies[id] = nil
            entry.reply.resume(throwing: NodeRuntimeError.unknownChain)
        }
        let starting = next.hostedChildren.filter { core.levels[$0] == nil }
        guard starting.isEmpty else {
            retention.prepare(starting, operatorSpecs: next.childSpecs)
            return true
        }
        return await answerHost(await publishHosted(next))
    }

    /// The first `.host`'s starting levels were read: each starts over
    /// what it journaled, as boot does, with the operator's own pooled
    /// transactions for it.
    mutating func started(_ levels: [Result<StartingLevel, any Error>]) async -> Bool {
        guard let next = hosting.first?.next else { return true }
        var failure: (any Error)?
        for level in levels {
            do {
                try await start(try level.get())
            } catch NodeRuntimeError.stopped {
                return await answerHost(NodeRuntimeError.stopped)
            } catch {
                failure = failure ?? error
            }
        }
        releaseWhenIdle()
        return await answerHost(await publishHosted(next, failure: failure))
    }

    /// What the node hosts now, once `next`'s levels stopped and
    /// started: kept as its configuration, published to reads, and told
    /// open sessions. Returns the first error of the `.host`, if any.
    private mutating func publishHosted(_ next: NodeConfiguration, failure: (any Error)? = nil) async -> (any Error)? {
        var failure = failure
        do {
            try configuration.host(
                next.hostedChildren.filter { core.levels[$0] != nil },
                childSpecs: next.childSpecs,
                childPremineRecipients: next.childPremineRecipients,
                childGenesisTransactions: next.childGenesisTransactions,
                childSeedPeers: next.childSeedPeers.filter { core.levels[$0.key] != nil },
                policyModules: next.policyModules
            )
        } catch {
            failure = failure ?? error
        }
        var reads: [ChainPath: ChainReads] = [:]
        for path in core.ordered where path != core.rootPath {
            guard let output = outputs[path] else { continue }
            reads[path] = levelReads.value?[path] ?? NodeRuntime.reads(
                storage: storage, remote: remote, configuration: configuration,
                published: output.published, view: output.view,
                chainPath: path,
                accepted: { [storage] in await storage.hasAcceptedBlock($0, at: path) }
            )
        }
        levelReads.publish(reads)
        let hostedBefore = hosted.value
        hosted.publish(Set(core.levels.keys))
        refreshView()
        // Open sessions learn what is hosted now from a hello sent again,
        // where they said they take one.
        if hosted.value != hostedBefore, let hello = helloPayload() {
            for session in sessions.values.sorted(by: { $0.id < $1.id })
            where session.ready && session.capabilities.contains(ChainHandshake.helloUpdates) {
                sessions[session.peer.key.hex]?.sentHello = hello
                await outbox.send(to: session.peer, topic: OverlayTopic.overlayHello, payload: hello)
            }
        }
        startNetworkMaintenance()
        return failure
    }

    /// Answers the first `.host` and begins the next. False when a step
    /// fail-stopped: the loop ends.
    private mutating func answerHost(_ failure: (any Error)?) async -> Bool {
        let reply = hosting.removeFirst().reply
        if let failure { reply.resume(throwing: failure) } else { reply.resume() }
        if case NodeRuntimeError.stopped? = failure { return false }
        return hosting.isEmpty ? true : await host()
    }

    /// One child level started over what it journaled, as boot does,
    /// with the operator's own pooled transactions for it.
    private mutating func start(_ level: StartingLevel) async throws {
        let path = level.path
        guard await step(.host(path, facts: level.facts, specs: level.specs, cursors: level.cursors)) else {
            throw NodeRuntimeError.stopped
        }
        // No copy of the level outlives this check: the steps below
        // mutate it.
        guard core.levels[path] != nil else { throw NodeRuntimeError.unknownChain }
        outputs[path] = NodeRuntime.LevelOutput(published: PublishedValue(core.levels[path]?.snapshot), view: PublishedValue())
        await peerMemory?.track(path, now: NodeRuntime.now())
        for item in level.transactions {
            guard await step(.level(path, .mining(.transactionReceived(
                item.transaction, origin: .restored(addedAt: item.addedAt * 1_000)
            )))) else { throw NodeRuntimeError.stopped }
        }
    }
}
