import Foundation
import Hummingbird
import Ivy
import XCTest
@testable import LatticeNode
@testable import LatticeNodeDaemon
import LatticeNodeAPI

extension XCTestCase {
    /// A node runtime over `storage`, opened from `configuration`, on a
    /// loopback overlay with no peers, stopped at teardown.
    func startRuntime(_ storage: NodeStorage, _ configuration: NodeConfiguration) async throws -> NodeRuntime {
        let port = NetworkTransportTestPorts.allocate()
        let runtime = try await NodeRuntime.start(
            storage: storage,
            configuration: configuration,
            overlay: IvyConfig(
                signingKey: configuration.signingKey,
                listenPort: port,
                bootstrapPeers: [],
                requestTimeout: .seconds(5),
                stunServers: [],
                healthConfig: PeerHealthConfig(enabled: false),
                mode: .overlay
            )
        )
        addTeardownBlock { await runtime.stop() }
        return runtime
    }
}

/// The daemon's loopback application over a runtime, as `runNodeRuntime` builds it.
func makeApplication(
    service runtime: NodeRuntime, host: String, port: Int,
    auth: OperatorAccess = .loopback(testOperatorAuth),
    control: OperatorControl = OperatorControl(),
    serving: WebServing? = nil
) -> Application<RouterResponder<BasicRequestContext>> {
    makeApplication(
        reads: runtime.reads,
        levelReads: { Array(runtime.levelReads.values) },
        writes: runtime,
        status: { await runtime.status(chainPath: $0) },
        metrics: { await runtime.metricsExposition(peers: $0, processStartTime: $1) },
        host: host,
        port: port,
        peers: { ExplorerPeersResponse(count: runtime.peerCount, peers: []) },
        processStartTime: Date(),
        auth: auth,
        endpoints: { await runtime.chainEndpoints($0) },
        providers: { await runtime.volumeProviders($0) },
        control: control,
        serving: serving ?? WebServing(runtime: runtime)
    )
}

/// The daemon's public read application over a runtime.
func makePublicReadApplication(
    service runtime: NodeRuntime,
    host: String,
    port: Int,
    limits: PublicReadRateLimits = .default,
    healthClock: @escaping @Sendable () -> Double = PublicReadRateLimiter.monotonicSeconds,
    submit: Bool = false,
    fetches: PublicVolumeFetches? = nil,
    serving: WebServing? = nil
) -> Application<RouterResponder<BasicRequestContext>> {
    makePublicReadApplication(
        reads: runtime.reads, levelReads: { Array(runtime.levelReads.values) }, host: host, port: port,
        peers: { ExplorerPeersResponse(count: runtime.peerCount, peers: []) },
        limits: limits, healthClock: healthClock, endpoints: { await runtime.chainEndpoints($0) }, providers: { await runtime.volumeProviders($0) },
        submit: submit ? { @Sendable request in try await runtime.submitPublicTransaction(request) } : nil,
        fetches: fetches,
        serving: serving ?? WebServing(runtime: runtime)
    )
}

/// The loopback application's cookie in tests, and the header carrying it.
let testOperatorAuth = LoopbackRPCAuth(token: "test-cookie", allowedOrigins: [])
let testOperatorAuthorization = "Bearer test-cookie"
