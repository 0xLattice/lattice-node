/// Searches of the overlay for who holds a Volume, asked by public readers:
/// readers of one CID share a search, and at most `limit` run at once, so
/// made-up CIDs cannot crowd out the searches the node's chains need.
actor VolumeProviderLookups {
    static let limit = 16

    private let search: @Sendable (String) async -> [String]
    private var inFlight: [String: Task<[String], Never>] = [:]

    init(search: @escaping @Sendable (String) async -> [String]) {
        self.search = search
    }

    /// Nil when `limit` other searches are out.
    func addresses(_ cid: String) async -> [String]? {
        if let shared = inFlight[cid] { return await shared.value }
        guard inFlight.count < Self.limit else { return nil }
        let task = Task { [search] in await search(cid) }
        inFlight[cid] = task
        let found = await task.value
        inFlight[cid] = nil
        return found
    }
}
