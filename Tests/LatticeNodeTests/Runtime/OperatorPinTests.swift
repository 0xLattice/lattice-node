import Foundation
@testable import Ivy
import Lattice
import LatticeNodeCore
import VolumeBroker
import XCTest
import cashew
@testable import LatticeNode
import Hummingbird
import HummingbirdTesting
import LatticeNodeAPI
@testable import LatticeNodeDaemon

/// Operator pins: a Volume the operator names by CID is held, served and
/// announced until the operator unpins it, whatever it is.
final class OperatorPinTests: XCTestCase {
    /// Each node advertises a routable address, since a loopback address is
    /// never accepted as a referral; dials to it are rewritten to loopback.
    private static func advertised(_ port: UInt16) -> String { "8.8.\(port >> 8).\(port & 0xFF)" }

    private static let alpha = ["Nexus", "Alpha"]

    private func host(
        keyByte: UInt8, peers: [PeerEndpoint] = [], storageDirectory reused: URL? = nil,
        hosted: [[String]] = [], announcePins: Bool = true, announceLifetime: UInt64 = 1_200,
        webSocketURL: String? = nil, maxConnectionsPerNetgroup: Int = 2
    ) throws -> TestNode {
        // No background routing refresh: a node meets only the peers it is
        // given, and finds the rest by lookup.
        try testNode(keyByte: keyByte, peers: peers, reusing: reused, routingRefreshInterval: .seconds(3_600),
                     maxConnectionsPerNetgroup: maxConnectionsPerNetgroup) {
            try NodeConfiguration(
                chainPath: ["Nexus"],
                storagePath: $0.storagePath,
                privateKeyHex: $0.privateKeyHex,
                listenPort: $0.listenPort,
                rpcPort: $0.rpcPort,
                webSocket: webSocketURL == nil ? .off : .required(NetworkTransportTestPorts.allocate()),
                bootstrapPeers: peers,
                // One peer is enough: a node does not go looking for others.
                peerTarget: 1,
                externalAddress: Self.advertised($0.listenPort),
                peerSearchInterval: 3_600,
                announceLifetime: announceLifetime,
                announcePins: announcePins,
                hostedChildren: hosted,
                webSocketURL: webSocketURL
            )
        }
    }

    private func startRewritingDials(_ host: TestNode) async throws -> (NodeRuntime, NodeStorage) {
        let (runtime, storage) = try await start(host)
        await runtime.ivy.setDialEndpointRewriteForTesting { endpoint in
            endpoint.host.hasPrefix("8.8.")
                ? PeerEndpoint(publicKey: endpoint.publicKey, host: "127.0.0.1", port: endpoint.port)
                : endpoint
        }
        return (runtime, storage)
    }

    /// A node given a Volume by its operator holds it, keeps it across a
    /// restart, serves it to another node that finds it by lookup, and
    /// drops it when unpinned. Each node is connected only to a relay,
    /// which does not hold it.
    func testAVolumeTheOperatorProvidesIsHeldServedKeptAndDroppedWhenUnpinned() async throws {
        // Content outside any chain, as the operator has it.
        let volume = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 7, maxStateGrowth: 7_777, premine: 7,
            targetBlockTime: 7_000, initialReward: 7, halvingInterval: 7_777, halfLife: 7
        ))
        let root = volume.rawCID
        let captured = CapturedVolumes()
        try await volume.store(storer: captured)
        let volumes = await captured.volumes
        let entries = try XCTUnwrap(volumes.first { $0.root == root }).entries
        let (relayRuntime, _) = try await startRewritingDials(try host(keyByte: 0xc4))
        let relay = PeerEndpoint(
            publicKey: relayRuntime.configuration.processPublicKey, host: "127.0.0.1",
            port: relayRuntime.configuration.listenPort
        )

        var pinner = try host(keyByte: 0xc1, peers: [relay])
        do {
            let (runtime, storage) = try await startRewritingDials(pinner)
            try await runtime.pinVolume(root, entries: entries)
            let held = await storage.volume(root)
            XCTAssertNotNil(held)
            let pins = await runtime.pinnedVolumes()
            XCTAssertEqual(pins, [root])
            await runtime.stop()
        }

        pinner = try host(keyByte: 0xc1, peers: [relay], storageDirectory: pinner.configuration.storagePath)
        let (runtime, storage) = try await startRewritingDials(pinner)
        let held = await storage.volume(root)
        XCTAssertNotNil(held, "a pin survives a restart, which sweeps what no scope names")
        let (reader, readerStorage) = try await startRewritingDials(try host(keyByte: 0xc2, peers: [relay]))
        try await eventually("another node's operator reads it, found by lookup", within: .seconds(20)) {
            try await reader.fetchVolume(root)?.entries == entries
        }
        let notStored = await readerStorage.volume(root)
        XCTAssertNil(notStored, "what an operator reads from peers is not stored")
        // Once its application has validated it, it pins what it read.
        let fetched = try await reader.fetchVolume(root)
        let read = try XCTUnwrap(fetched)
        try await reader.pinVolume(root, entries: read.entries)
        let pinned = await readerStorage.volume(root)
        XCTAssertNotNil(pinned)
        await reader.stop()
        await relayRuntime.stop()

        try await runtime.unpinVolume(root)
        let dropped = await storage.volume(root)
        XCTAssertNil(dropped, "an unpinned Volume nothing else names goes")
        let left = await runtime.pinnedVolumes()
        XCTAssertEqual(left, [])
        await runtime.stop()
        do {
            try await runtime.pinVolume(root, entries: entries)
            XCTFail("a stopped node pins nothing")
        } catch NodeRuntimeError.stopped {}
    }

    /// A reader asking any node who holds a pinned Volume is given the web
    /// addresses its holders declared, by a node given neither as a peer; a
    /// holder names itself first, and an unknown CID has none.
    func testTheWebAddressesOfAPinnedVolumesHoldersAreFoundFromAnyNode() async throws {
        let volume = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 5, maxStateGrowth: 5_555, premine: 5,
            targetBlockTime: 5_000, initialReward: 5, halvingInterval: 5_555, halfLife: 5
        ))
        let root = volume.rawCID
        let captured = CapturedVolumes()
        try await volume.store(storer: captured)
        let volumes = await captured.volumes
        let entries = try XCTUnwrap(volumes.first { $0.root == root }).entries
        // Two relays, a holder at each, and the reader at the second, which
        // finds the first's holder through it. All share one address, of
        // which a node by default takes few connections.
        var relays: [PeerEndpoint] = []
        for keyByte in [UInt8(0xd0), 0xd5] {
            let (runtime, _) = try await startRewritingDials(try host(keyByte: keyByte, peers: relays, maxConnectionsPerNetgroup: 16))
            addTeardownBlock { await runtime.stop() }
            relays.append(PeerEndpoint(
                publicKey: runtime.configuration.processPublicKey, host: "127.0.0.1",
                port: runtime.configuration.listenPort
            ))
        }
        let urls = ["wss://one.example/ivy", "wss://two.example/ivy"]
        var holders: [NodeRuntime] = []
        for (index, url) in urls.enumerated() {
            let (runtime, _) = try await startRewritingDials(
                try host(keyByte: 0xd1 + UInt8(index), peers: [relays[index]], webSocketURL: url,
                         maxConnectionsPerNetgroup: 16)
            )
            addTeardownBlock { await runtime.stop() }
            try await runtime.pinVolume(root, entries: entries)
            holders.append(runtime)
        }
        let (reader, _) = try await startRewritingDials(try host(keyByte: 0xd4, peers: [relays[1]], maxConnectionsPerNetgroup: 16))
        addTeardownBlock { await reader.stop() }
        try await eventually("a node that holds nothing finds both", within: .seconds(30)) {
            await reader.volumeProviders(root)?.webAddresses.sorted() == urls
        }
        try await eventually("a holder names itself first", within: .seconds(30)) {
            await holders[1].volumeProviders(root)?.webAddresses == urls.reversed()
        }
        let app = makePublicReadApplication(service: reader, host: "127.0.0.1", port: 8081)
        try await app.test(.router) { client in
            try await client.execute(uri: "/api/providers/\(root)", method: .get) { response in
                XCTAssertEqual(response.status, .ok)
                let answer = try JSONDecoder().decode(VolumeProviders.self, from: response.body)
                XCTAssertEqual(answer.cid, root)
                XCTAssertEqual(answer.webAddresses.sorted(), urls)
            }
            let unknown = try VolumeImpl<ChainSpec>(node: Self.unheld).rawCID
            try await client.execute(uri: "/api/providers/\(unknown)", method: .get) { response in
                XCTAssertEqual(try JSONDecoder().decode(VolumeProviders.self, from: response.body).webAddresses, [])
            }
            try await client.execute(uri: "/api/providers/no", method: .get) { XCTAssertEqual($0.status, .badRequest) }
        }
    }

    private static let unheld = ChainSpec(
        maxNumberOfTransactionsPerBlock: 3, maxStateGrowth: 3_333, premine: 3,
        targetBlockTime: 3_000, initialReward: 3, halvingInterval: 3_333, halfLife: 3
    )

    /// A Volume the node does not hold and the operator does not provide
    /// is not pinned, even when a peer holds it: a pin is never read from
    /// peers.
    func testAPinTheOperatorDoesNotProvideIsRefusedEvenWhenAPeerHoldsIt() async throws {
        let volume = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 9, maxStateGrowth: 9_999, premine: 9,
            targetBlockTime: 9_000, initialReward: 9, halvingInterval: 9_999, halfLife: 9
        ))
        let holder = try host(keyByte: 0xc0)
        let (holderRuntime, holderStorage) = try await startRewritingDials(holder)
        let storer = NodeImportStorage(storage: await holderStorage.broker)
        try await volume.store(storer: storer)
        try await storer.commit()
        try await holderRuntime.pinVolume(volume.rawCID)

        let (runtime, storage) = try await startRewritingDials(try host(keyByte: 0xc3, peers: [holder.endpoint]))
        try await eventually("the node is connected to the holder") { await runtime.ivy.connectedPeers.count == 1 }
        do {
            try await runtime.pinVolume(volume.rawCID)
            XCTFail("a Volume the operator does not provide is not pinned")
        } catch NodeStorageError.missingMaterializedVolume(let root) {
            XCTAssertEqual(root, volume.rawCID)
        }
        let pins = await runtime.pinnedVolumes()
        XCTAssertEqual(pins, [])
        let held = await storage.volume(volume.rawCID)
        XCTAssertNil(held)
        await runtime.stop()
        await holderRuntime.stop()
    }

    /// With `announcePins` off, a pin is held but announced neither when it
    /// is pinned nor by a maintenance pass; on, the same pass announces it.
    /// Each node's own provider record is read: an announcement records it.
    func testPinsAreNotAnnouncedWhenAnnouncingPinsIsOff() async throws {
        let volume = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 5, maxStateGrowth: 5_555, premine: 5,
            targetBlockTime: 5_000, initialReward: 5, halvingInterval: 5_555, halfLife: 5
        ))
        let root = volume.rawCID
        let captured = CapturedVolumes()
        try await volume.store(storer: captured)
        let volumes = await captured.volumes
        let entries = try XCTUnwrap(volumes.first { $0.root == root }).entries

        var pinner = try host(keyByte: 0xc9, hosted: [Self.alpha], announcePins: false)
        let ownKey = pinner.configuration.processPublicKey
        let alphaKey = ChainPeersKey.key(
            nexusGenesisCID: pinner.configuration.nexusGenesisCID, chainPath: Self.alpha
        )
        do {
            let (runtime, storage) = try await startRewritingDials(pinner)
            try await runtime.pinVolume(root, entries: entries)
            let held = await storage.volume(root)
            XCTAssertNotNil(held)
            let announced = await runtime.ivy.providers(for: root)
            XCTAssertEqual(announced, [], "pinning does not announce it")
            await runtime.stop()
        }

        // A restart's first pass reads the pins and announces Alpha's
        // rendezvous; with pins not announced, the pin is not.
        pinner = try host(
            keyByte: 0xc9, storageDirectory: pinner.configuration.storagePath, hosted: [Self.alpha],
            announcePins: false
        )
        do {
            let (runtime, _) = try await startRewritingDials(pinner)
            try await eventually("the first pass announces Alpha") {
                await runtime.ivy.providers(for: alphaKey).map(\.publicKey).contains(ownKey)
            }
            runtime.inputs.yield(.maintenance)
            try await alwaysDuring("no pass announces it", .seconds(1), poll: .milliseconds(50)) {
                await runtime.ivy.providers(for: root).isEmpty
            }
            let pins = await runtime.pinnedVolumes()
            XCTAssertEqual(pins, [root])
            await runtime.stop()
        }

        pinner = try host(keyByte: 0xc9, storageDirectory: pinner.configuration.storagePath, hosted: [Self.alpha])
        let (runtime, _) = try await startRewritingDials(pinner)
        try await eventually("with pins announced, the first pass announces it") {
            await runtime.ivy.providers(for: root).map(\.publicKey).contains(ownKey)
        }
        await runtime.stop()
    }

    /// A node that loses every session announces again to the next one,
    /// however long its records last: the peers it told are gone. Its only
    /// peer leaves, another connects, and that one is told the pin.
    func testANodeThatLosesEverySessionAnnouncesAgainToTheNext() async throws {
        let volume = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 4, maxStateGrowth: 4_444, premine: 4,
            targetBlockTime: 4_000, initialReward: 4, halvingInterval: 4_444, halfLife: 4
        ))
        let root = volume.rawCID
        let captured = CapturedVolumes()
        try await volume.store(storer: captured)
        let volumes = await captured.volumes
        let entries = try XCTUnwrap(volumes.first { $0.root == root }).entries

        // Records lasting a day: no timed pass renews them in this test.
        var pinner = try host(keyByte: 0xca, announceLifetime: NodeConfiguration.maximumAnnounceLifetime)
        let ownKey = pinner.configuration.processPublicKey
        do {
            let (runtime, _) = try await startRewritingDials(pinner)
            try await runtime.pinVolume(root, entries: entries)
            await runtime.stop()
        }
        // Restarted, its first pass reads the pin; the pass the first
        // session starts announces it.
        pinner = try host(
            keyByte: 0xca, storageDirectory: pinner.configuration.storagePath,
            announceLifetime: NodeConfiguration.maximumAnnounceLifetime
        )
        let (runtime, _) = try await startRewritingDials(pinner)
        try await eventually("the first pass reads the pin") {
            await runtime.ivy.providers(for: root).map(\.publicKey).contains(ownKey)
        }

        let (first, _) = try await startRewritingDials(try host(keyByte: 0xcb, peers: [pinner.endpoint]))
        try await eventually("the first peer is told the pin", within: .seconds(20)) {
            await first.ivy.providers(for: root).map(\.publicKey).contains(ownKey)
        }
        await first.stop()
        try await eventually("the pinner has no session left", within: .seconds(20)) {
            await runtime.ivy.connectedPeers.isEmpty
        }

        let (next, _) = try await startRewritingDials(try host(keyByte: 0xcc, peers: [pinner.endpoint]))
        try await eventually("the next peer is told the pin", within: .seconds(20)) {
            await next.ivy.providers(for: root).map(\.publicKey).contains(ownKey)
        }
        await next.stop()
        await runtime.stop()
    }

    /// Bytes the operator provides that are not the Volume its CID names are
    /// refused as invalid, not taken for a Volume the node lacks.
    func testProvidedBytesThatAreNotTheVolumeAreRefused() async throws {
        let storage = try await NodeStorage.openWhenFree(configuration: try host(keyByte: 0xc8).configuration)
        let volume = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 8, maxStateGrowth: 8_888, premine: 8,
            targetBlockTime: 8_000, initialReward: 8, halvingInterval: 8_888, halfLife: 8
        ))
        do {
            try await storage.pin(volume.rawCID, entries: [volume.rawCID: Data("not the volume".utf8)])
            XCTFail("bytes that are not the Volume are not pinned")
        } catch NodeStorageError.invalidVolume(let root) {
            XCTAssertEqual(root, volume.rawCID)
        }
        let pins = await storage.operatorPins()
        XCTAssertEqual(pins, [])
        let held = await storage.volume(volume.rawCID)
        XCTAssertNil(held)
    }

    /// Unpinning a CID the operator did not pin lets go of nothing.
    func testUnpinningWhatWasNotPinnedKeepsIt() async throws {
        let storage = try await NodeStorage.openWhenFree(configuration: try host(keyByte: 0xc6).configuration)
        let volume = try VolumeImpl<ChainSpec>(node: ChainSpec(
            maxNumberOfTransactionsPerBlock: 6, maxStateGrowth: 6_666, premine: 6,
            targetBlockTime: 6_000, initialReward: 6, halvingInterval: 6_666, halfLife: 6
        ))
        let storer = NodeImportStorage(storage: await storage.broker)
        try await volume.store(storer: storer)
        try await storer.commit()
        try await storage.unpin(volume.rawCID)
        let kept = await storage.volume(volume.rawCID)
        XCTAssertNotNil(kept)
    }
}

/// The Volumes a store was given, in order.
private actor CapturedVolumes: VolumeStorer {
    private(set) var volumes: [SerializedVolume] = []

    func store(volume: SerializedVolume) async throws { volumes.append(volume) }
}
