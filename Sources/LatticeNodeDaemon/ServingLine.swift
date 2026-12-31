/// The public read port's line out, shared by weight while it is full.
///
/// The operator names shares (`PUT /serving-shares/:name`): the Volumes each
/// covers and its weight. While more is asked for than `bytesPerSecond`, those
/// with readers waiting each get the part of the line their weight is of all
/// the weights waiting; what one does not use, the others get. A Volume in no
/// share is served with the rest, whose weight is 1. A turn goes to a share, not
/// to a reader: many readers make no share larger. With no `bytesPerSecond`
/// nothing waits.
///
/// A share may be a peer's: its weight is then for each GiB of the peer's
/// serving standing, so files of a node that serves this one well go first to
/// web readers too. What readers are sent does not lower the standing: they
/// are nobody the peer can answer for.
///
/// Shares are kept in memory: whoever set them sets them again after a restart.
actor ServingLine {
    struct Share: Sendable, Equatable {
        var weight: Double
        var volumes: Set<String>
        var peer: String? = nil
    }

    /// `maximumWaiting` when the operator does not say.
    static let defaultMaximumWaiting = 256
    /// Bytes of a response sent in one turn.
    static let turnBytes = 1 << 16
    /// How far behind its rate the line may catch up, after a late wake-up.
    private static let slack = Duration.milliseconds(20)
    private static let rest = ""

    private struct Waiter {
        let id: UInt64
        let bytes: Int
        let turn: CheckedContinuation<Void, any Error>
    }

    private let bytesPerSecond: Double?
    /// Readers one share may have waiting to begin. Past it a reader is
    /// refused, and can go to another holder.
    private let maximumWaiting: Int
    /// A peer's serving standing, in bytes.
    private let standing: @Sendable (String) -> Int
    private(set) var shares: [String: Share] = [:]
    private var names: [String: Set<String>] = [:]
    private var waiting: [String: [Waiter]] = [:]
    /// What each share had, over its weight: the lowest goes next.
    private var had: [String: Double] = [:]
    private var now = 0.0
    private var free = ContinuousClock.now
    private var nextID: UInt64 = 0
    private var running = false

    /// 0 for either number is no limit.
    init(
        bytesPerSecond: Double? = nil, maximumWaiting: Int = ServingLine.defaultMaximumWaiting,
        standing: @escaping @Sendable (String) -> Int = { _ in 0 }
    ) {
        self.bytesPerSecond = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
        self.maximumWaiting = maximumWaiting > 0 ? maximumWaiting : .max
        self.standing = standing
    }

    func set(_ name: String, _ share: Share?) {
        for volume in shares[name]?.volumes ?? [] {
            names[volume]?.remove(name)
            if names[volume]?.isEmpty == true { names[volume] = nil }
        }
        shares[name] = share
        for volume in share?.volumes ?? [] { names[volume, default: []].insert(name) }
    }

    /// Waits until a response with this Volume may begin; false when too many wait.
    func begin(_ volume: String?) async throws -> Bool {
        guard bytesPerSecond != nil else { return true }
        let name = share(of: volume)
        guard waiting[name, default: []].count < maximumWaiting else { return false }
        try await wait(name, bytes: 0)
        return true
    }

    /// Waits until `bytes` of this Volume may go.
    func turn(_ volume: String?, bytes: Int) async throws {
        guard bytesPerSecond != nil else { return }
        try await wait(share(of: volume), bytes: bytes)
    }

    /// What a share weighs now. The rest weighs 1.
    private func weight(_ name: String) -> Double {
        guard let share = shares[name] else { return 1 }
        guard let peer = share.peer else { return share.weight }
        return max(1, share.weight * Double(standing(peer)) / Double(1 << 30))
    }

    /// Of the shares that cover a Volume, the one that had least for its
    /// weight. A peer's that weighs no more than the rest goes with the rest,
    /// so that a little standing is never worse than none.
    private func share(of volume: String?) -> String {
        guard let volume, let covering = names[volume] else { return Self.rest }
        return covering.filter { shares[$0]?.peer == nil || weight($0) > 1 }.min { (had[$0] ?? 0, $0) < (had[$1] ?? 0, $1) } ?? Self.rest
    }

    private func wait(_ name: String, bytes: Int) async throws {
        nextID += 1
        let id = nextID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    turn.resume(throwing: CancellationError())
                    return
                }
                // Time a share did not use is not saved up.
                if waiting[name] == nil { had[name] = max(now, had[name] ?? 0) }
                waiting[name, default: []].append(Waiter(id: id, bytes: bytes, turn: turn))
                if !running {
                    running = true
                    Task { await run() }
                }
            }
        } onCancel: {
            Task { await self.leave(name, id) }
        }
    }

    private func leave(_ name: String, _ id: UInt64) {
        guard let index = waiting[name]?.firstIndex(where: { $0.id == id }),
              let waiter = waiting[name]?.remove(at: index) else { return }
        if waiting[name]?.isEmpty == true { waiting[name] = nil }
        waiter.turn.resume(throwing: CancellationError())
    }

    private func run() async {
        let clock = ContinuousClock()
        while !waiting.isEmpty {
            if free > clock.now {
                try? await clock.sleep(until: free)
                continue
            }
            guard let name = waiting.keys.min(by: { (had[$0] ?? 0, $0) < (had[$1] ?? 0, $1) }),
                  let next = waiting[name]?.removeFirst() else { break }
            if waiting[name]?.isEmpty == true { waiting[name] = nil }
            now = had[name] ?? now
            had[name] = now + Double(next.bytes) / weight(name)
            free = max(free, clock.now - Self.slack) + .seconds(Double(next.bytes) / (bytesPerSecond ?? .infinity))
            next.turn.resume()
        }
        // With nobody waiting, a share level with the rest needs no record.
        had = had.filter { $0.value > now }
        running = false
    }
}

/// `PUT /serving-shares/:name`.
struct ServingShareRequest: Codable, Sendable {
    let weight: Double
    let volumes: [String]
    /// Whose standing the weight is for, for each GiB of it.
    var peer: String? = nil
}

/// The shares as set, without their Volumes, which may be many.
struct ServingSharesResponse: Codable, Sendable {
    struct Share: Codable, Sendable, Equatable {
        let name: String
        let weight: Double
        let volumes: Int
        var peer: String? = nil
    }
    let shares: [Share]

    init(_ shares: [String: ServingLine.Share]) {
        self.shares = shares.map { .init(name: $0.key, weight: $0.value.weight, volumes: $0.value.volumes.count, peer: $0.value.peer) }
            .sorted { $0.name < $1.name }
    }
}
