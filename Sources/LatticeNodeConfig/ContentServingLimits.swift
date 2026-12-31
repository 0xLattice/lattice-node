import Ivy

/// How much content this node serves to peers at once: operator policy, with
/// the overlay's defaults. Without pressure every request is served at once;
/// when all slots are busy requests wait, never refused, and freed slots are
/// shared by weight among the accounts waiting: content the operator gave a
/// share, peers with standing, and everything else together.
public struct ContentServingLimits: Sendable, Equatable {
    /// Requests served at once, all peers combined.
    public var maxConcurrent: Int
    /// Bytes of Volumes being read or sent at once.
    public var maxInFlightVolumeBytes: Int
    /// Volume bytes served each second, to peers and web readers together;
    /// 0 for no limit.
    public var bytesPerSecond: Double
    /// What each GiB of a peer's standing weighs, in the unit of shares.
    public var weightPerGiB: Double
    /// What every request with no share and no standing weighs together.
    public var restWeight: Double

    public init(
        maxConcurrent: Int = 64,
        maxInFlightVolumeBytes: Int = IvyConfig.defaultMaxInFlightVolumeBytes,
        bytesPerSecond: Double = 0,
        weightPerGiB: Double = 1,
        restWeight: Double = 1
    ) {
        self.maxConcurrent = maxConcurrent
        self.maxInFlightVolumeBytes = maxInFlightVolumeBytes
        self.bytesPerSecond = bytesPerSecond
        self.weightPerGiB = weightPerGiB
        self.restWeight = restWeight
    }

    public static let `default` = ContentServingLimits()
}
