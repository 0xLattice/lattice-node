import Foundation
import Hummingbird
import Ivy
import LatticeNode
import Synchronization

/// The HTTP listeners' way into the node's one serving queue. A Volume read
/// over HTTP waits for a slot beside every peer's request and is charged to
/// the same accounts by the same weights (see `IvyConfig`), so one rule
/// shares the line however the bytes leave.
struct WebServing: Sendable {
    static let defaultMaximumWaiting = 256

    private let take: @Sendable (String) async -> ServingTurn?
    private let finish: @Sendable (ServingTurn, Int) async -> Void
    let setShare: @Sendable (_ name: String, _ weight: Double, _ volumes: [String], _ app: AppGrant?) async throws -> Void
    let shares: @Sendable (_ app: String?) async -> [String: ServingShare]
    private let maximumWaiting: Int
    private let waiting = Waiting()

    /// Web reads waiting for a slot. Peers' requests wait in Ivy, bounded by
    /// their sessions; readers on the web are bounded here.
    private final class Waiting: Sendable {
        private let count = Mutex(0)

        func enter(limit: Int) -> Bool {
            count.withLock {
                guard limit == 0 || $0 < limit else { return false }
                $0 += 1
                return true
            }
        }

        func leave() { count.withLock { $0 -= 1 } }
    }

    /// A slot held for one answer, given back with the bytes that left: when
    /// the body is sent, when sending fails, or when the answer is dropped
    /// unsent.
    final class Held: Sendable {
        private let turn: Mutex<ServingTurn?>
        private let finish: @Sendable (ServingTurn, Int) async -> Void

        fileprivate init(_ turn: ServingTurn, _ finish: @escaping @Sendable (ServingTurn, Int) async -> Void) {
            self.turn = Mutex(turn)
            self.finish = finish
        }

        func done(bytes: Int) async {
            guard let turn = take() else { return }
            await finish(turn, bytes)
        }

        private func take() -> ServingTurn? {
            turn.withLock { held in
                defer { held = nil }
                return held
            }
        }

        deinit {
            guard let turn = take() else { return }
            let finish = finish
            Task { await finish(turn, 0) }
        }
    }

    init(runtime: NodeRuntime, maximumWaiting: Int = WebServing.defaultMaximumWaiting) {
        take = { await runtime.takeServingTurn(rootCID: $0) }
        finish = { await runtime.finishServingTurn($0, bytes: $1) }
        setShare = { try await runtime.setServingShare(name: $0, weight: $1, volumes: $2, app: $3) }
        shares = { await runtime.servingShares(app: $0) }
        self.maximumWaiting = maximumWaiting
    }

    /// No queue: for an application built without a runtime.
    static let unqueued = WebServing()

    private init() {
        take = { _ in ServingTurn(id: RequestID(0)) }
        finish = { _, _ in }
        setShare = { _, _, _, _ in }
        shares = { _ in [:] }
        maximumWaiting = 0
    }

    /// Waits for a slot to serve `cid` (nil: a body of several Volumes,
    /// which no share covers). Busy when too many already wait, or the node
    /// is stopping.
    func begin(_ cid: String?) async throws -> Held {
        let busy = HTTPError(.serviceUnavailable, headers: [.retryAfter: "1"], message: "busy")
        guard waiting.enter(limit: maximumWaiting) else { throw busy }
        let turn = await take(cid ?? "")
        waiting.leave()
        guard let turn else { throw busy }
        return Held(turn, finish)
    }
}

/// A body sent under a held slot, a part at a time, so the slot is charged
/// the bytes that left even when the reader goes away.
func served(_ body: ByteBuffer, under held: WebServing.Held) -> ResponseBody {
    ResponseBody(contentLength: body.readableBytes) { writer in
        var left = body
        var sent = 0
        do {
            while let part = left.readSlice(length: min(left.readableBytes, 1 << 16)), part.readableBytes > 0 {
                try await writer.write(part)
                sent += part.readableBytes
            }
            try await writer.finish(nil)
        } catch {
            await held.done(bytes: sent)
            throw error
        }
        await held.done(bytes: sent)
    }
}

/// `PUT /serving-shares/:name`.
struct ServingShareRequest: Codable, Sendable {
    let weight: Double
    let volumes: [String]
}

/// The shares as set, without their Volumes, which may be many.
struct ServingSharesResponse: Codable, Sendable {
    struct Share: Codable, Sendable, Equatable {
        let name: String
        let weight: Double
        let volumes: Int
        /// Volume bytes served on the share's account since it was first set.
        let servedBytes: UInt64
    }
    let shares: [Share]

    init(_ shares: [String: ServingShare]) {
        self.shares = shares.map {
            .init(name: $0.key, weight: $0.value.weight, volumes: $0.value.roots.count, servedBytes: $0.value.servedBytes)
        }.sorted { $0.name < $1.name }
    }
}
