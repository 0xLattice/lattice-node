/// Searches of the overlay for who holds a Volume, asked by public readers:
/// readers of one CID share a search and, for `lifetime`, what it found, so a
/// busy page costs the network one search each while. At most `limit` run at
/// once, so made-up CIDs cannot crowd out the searches the node's chains need.
actor VolumeProviderLookups {
    static let limit = 16
    static let lifetime: Duration = .seconds(10)

    private let search: @Sendable (String) async -> [String]
    private let now: @Sendable () -> ContinuousClock.Instant
    private var inFlight: [String: Task<[String], Never>] = [:]
    /// Only what was found: a CID nobody holds is searched for each time.
    private var recent: [String: (addresses: [String], until: ContinuousClock.Instant)] = [:]

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        search: @escaping @Sendable (String) async -> [String]
    ) {
        self.now = now
        self.search = search
    }

    /// Nil when `limit` other searches are out.
    func addresses(_ cid: String) async -> [String]? {
        if let found = recent[cid], now() < found.until { return found.addresses }
        if let shared = inFlight[cid] { return await shared.value }
        guard inFlight.count < Self.limit else { return nil }
        let task = Task { [search] in await search(cid) }
        inFlight[cid] = task
        let found = await task.value
        inFlight[cid] = nil
        let instant = now()
        recent = recent.filter { instant < $0.value.until }
        if !found.isEmpty { recent[cid] = (found, instant + Self.lifetime) }
        return found
    }
}
