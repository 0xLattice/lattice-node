import CID
import Foundation
import Hummingbird
import HummingbirdTesting
import Ivy
import LatticeNodeConfig
import Multihash
import LatticeNodeNet
import XCTest
@testable import LatticeNode
@testable import LatticeNodeDaemon

private func shares(_ response: TestResponse) throws -> [ServingSharesResponse.Share] {
    try JSONDecoder().decode(ServingSharesResponse.self, from: Data(buffer: response.body)).shares
}

/// Volumes read over HTTP share the node's one serving queue.
final class WebServingTests: XCTestCase {
    private func volume(_ byte: UInt8, _ count: Int) throws -> (cid: String, bytes: Data) {
        let bytes = Data(repeating: byte, count: count)
        let cid = try CID(version: .v1, codec: .dag_cbor, multihash: Multihash(raw: bytes, hashedWith: .sha2_256))
        return (cid.toBaseEncodedString, bytes)
    }

    func testTheOperatorSetsSharesAndWebReadsAreCountedOnThem() async throws {
        let (runtime, _) = try await start(testNode(
            keyByte: 0x74, serving: ContentServingLimits(maxConcurrent: 1, bytesPerSecond: 1e6)))
        addTeardownBlock { await runtime.stop() }
        let (cid, bytes) = try volume(7, 600_000)
        let (missing, _) = try volume(8, 10)
        try await runtime.pinVolume(cid, entries: [cid: bytes])
        try await makeApplication(service: runtime, host: "127.0.0.1", port: 8080).test(.router) { client in
            func put(_ name: String, _ weight: Double, _ volumes: [String]) async throws -> TestResponse {
                try await client.execute(
                    uri: "/serving-shares/\(name)", method: .put,
                    headers: [.authorization: testOperatorAuthorization, .contentType: "application/json"],
                    body: ByteBuffer(bytes: try JSONEncoder().encode(ServingShareRequest(weight: weight, volumes: volumes)))
                )
            }
            let set = try await put("app", 3, [cid, missing])
            XCTAssertEqual(try shares(set), [.init(name: "app", weight: 3, volumes: 2, servedBytes: 0)])
            let again = try await put("app", 2, [cid])
            XCTAssertEqual(try shares(again), [.init(name: "app", weight: 2, volumes: 1, servedBytes: 0)], "set as a whole")
            let none = try await put("app", 0, [cid])
            XCTAssertEqual(none.status, .badRequest)
            let bad = try await put("app", 1, ["not a cid"])
            XCTAssertEqual(bad.status, .badRequest)
            let anonymous = try await client.execute(uri: "/serving-shares", method: .get)
            XCTAssertEqual(anonymous.status, .unauthorized)
        }
        try await makePublicReadApplication(service: runtime, host: "127.0.0.1", port: 8081).test(.router) { client in
            // One that ends in no answer gives its slot back: the only one there is.
            let absent = try await client.execute(uri: "/volumes/\(missing)", method: .get)
            XCTAssertEqual(absent.status, .notFound)
            let start = ContinuousClock.now
            let first = try await client.execute(uri: "/volumes/\(cid)", method: .get)
            XCTAssertEqual(first.status, .ok)
            XCTAssertNotNil(Data(buffer: first.body).range(of: bytes))
            // At a megabyte a second, the second begins once the first is paid for.
            let second = try await client.execute(uri: "/volumes/\(cid)", method: .get)
            XCTAssertEqual(second.status, .ok)
            XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(500))
            let shares = try await client.execute(uri: "/serving-shares", method: .get)
            XCTAssertEqual(shares.status, .notFound, "not on the public port")
        }
        try await makeApplication(service: runtime, host: "127.0.0.1", port: 8080).test(.router) { client in
            let counted = try await client.execute(
                uri: "/serving-shares", method: .get, headers: [.authorization: testOperatorAuthorization])
            XCTAssertGreaterThanOrEqual(try shares(counted).first?.servedBytes ?? 0, UInt64(2 * bytes.count))
            let gone = try await client.execute(
                uri: "/serving-shares/app", method: .delete, headers: [.authorization: testOperatorAuthorization])
            XCTAssertEqual(try shares(gone), [])
        }
    }

    /// What no share covers, such as the node's chains, is read before any
    /// share, however much the share weighs.
    func testWhatIsInNoShareIsReadFirst() async throws {
        let (runtime, _) = try await start(testNode(
            keyByte: 0x79, serving: ContentServingLimits(bytesPerSecond: 3e6)))
        addTeardownBlock { await runtime.stop() }
        let paid = try volume(1, 50_000), own = try volume(2, 50_000)
        for file in [paid, own] { try await runtime.pinVolume(file.cid, entries: [file.cid: file.bytes]) }
        try await runtime.setServingShare(name: "app", weight: 1_000, volumes: [paid.cid])
        try await makePublicReadApplication(
            service: runtime, host: "127.0.0.1", port: 8081, limits: try PublicReadRateLimits.validated(listenerRate: 0)
        ).test(.router) { client in
            _ = try await client.execute(uri: "/volumes/\(own.cid)", method: .get)
            let end = ContinuousClock.now + .milliseconds(1_500)
            let read = await withTaskGroup(of: (String, Int).self) { group in
                for file in [paid, own] {
                    for _ in 0..<20 {
                        group.addTask {
                            var count = 0
                            while ContinuousClock.now < end {
                                guard let answer = try? await client.execute(uri: "/volumes/\(file.cid)", method: .get),
                                      answer.status == .ok else { break }
                                if ContinuousClock.now < end { count += 1 }
                            }
                            return (file.cid, count)
                        }
                    }
                }
                var read: [String: Int] = [:]
                for await (cid, count) in group { read[cid, default: 0] += count }
                return read
            }
            let theirs = Double(read[paid.cid] ?? 0), ours = Double(read[own.cid] ?? 0)
            XCTAssertGreaterThan(ours, 40)
            XCTAssertLessThan(theirs / (theirs + ours), 0.1)
        }
    }

    /// Applications share the line as the operator weighted them, whatever
    /// weights each gives its own shares.
    func testApplicationsShareTheLineAsTheOperatorWeightedThem() async throws {
        let (runtime, _) = try await start(testNode(
            keyByte: 0x7b, serving: ContentServingLimits(bytesPerSecond: 3e6)))
        addTeardownBlock { await runtime.stop() }
        let paid = try volume(1, 50_000), own = try volume(2, 50_000)
        try await runtime.pinVolume(paid.cid, entries: [paid.cid: paid.bytes], app: AppGrant(name: "loud"))
        try await runtime.pinVolume(own.cid, entries: [own.cid: own.bytes], app: AppGrant(name: "quiet"))
        try await runtime.setServingShare(
            name: "all", weight: 1_000, volumes: [paid.cid], app: AppGrant(name: "loud", weight: 1))
        try await runtime.setServingShare(
            name: "all", weight: 0.001, volumes: [own.cid], app: AppGrant(name: "quiet", weight: 3))
        try await makePublicReadApplication(
            service: runtime, host: "127.0.0.1", port: 8081, limits: try PublicReadRateLimits.validated(listenerRate: 0)
        ).test(.router) { client in
            _ = try await client.execute(uri: "/volumes/\(own.cid)", method: .get)
            let end = ContinuousClock.now + .milliseconds(1_500)
            let read = await withTaskGroup(of: (String, Int).self) { group in
                for file in [paid, own] {
                    for _ in 0..<20 {
                        group.addTask {
                            var count = 0
                            while ContinuousClock.now < end {
                                guard let answer = try? await client.execute(uri: "/volumes/\(file.cid)", method: .get),
                                      answer.status == .ok else { break }
                                if ContinuousClock.now < end { count += 1 }
                            }
                            return (file.cid, count)
                        }
                    }
                }
                var read: [String: Int] = [:]
                for await (cid, count) in group { read[cid, default: 0] += count }
                return read
            }
            let theirs = Double(read[paid.cid] ?? 0), ours = Double(read[own.cid] ?? 0)
            XCTAssertGreaterThan(theirs + ours, 40)
            XCTAssertEqual(ours / (theirs + ours), 0.75, accuracy: 0.12)
        }
    }

    /// A share the operator set is still set, with its count, after a restart.
    func testSharesSurviveARestart() async throws {
        let storage = temporaryDirectory(prefix: "lattice-node")
        let file = try volume(3, 20_000)
        do {
            let (runtime, _) = try await start(testNode(keyByte: 0x7a, reusing: storage))
            try await runtime.pinVolume(file.cid, entries: [file.cid: file.bytes])
            try await runtime.setServingShare(name: "app", weight: 2.5, volumes: [file.cid])
            try await runtime.setServingShare(name: "gone", weight: 1, volumes: [file.cid])
            try await runtime.setServingShare(name: "gone", weight: 0, volumes: [])
            try await makePublicReadApplication(
                service: runtime, host: "127.0.0.1", port: 8081, limits: try PublicReadRateLimits.validated(listenerRate: 0)
            ).test(.router) { client in
                let answer = try await client.execute(uri: "/volumes/\(file.cid)", method: .get)
                XCTAssertEqual(answer.status, .ok)
            }
            await runtime.stop()
        }
        let (runtime, _) = try await start(testNode(keyByte: 0x7a, reusing: storage))
        addTeardownBlock { await runtime.stop() }
        let shares = await runtime.servingShares()
        XCTAssertEqual(Array(shares.keys), ["app"])
        XCTAssertEqual(shares["app"]?.weight, 2.5)
        XCTAssertEqual(shares["app"]?.roots, [file.cid])
        XCTAssertGreaterThanOrEqual(shares["app"]?.servedBytes ?? 0, 20_000)
    }

    func testWebReadersAreServedByTheWeightOfWhatTheyRead() async throws {
        let (runtime, _) = try await start(testNode(
            keyByte: 0x77, serving: ContentServingLimits(bytesPerSecond: 3e6)))
        addTeardownBlock { await runtime.stop() }
        let paid = try volume(1, 50_000), free = try volume(2, 50_000)
        for file in [paid, free] { try await runtime.pinVolume(file.cid, entries: [file.cid: file.bytes]) }
        try await runtime.setServingShare(name: "app", weight: 0.003, volumes: [paid.cid])
        try await runtime.setServingShare(name: "other", weight: 0.001, volumes: [free.cid])
        try await makePublicReadApplication(
            service: runtime, host: "127.0.0.1", port: 8081, limits: try PublicReadRateLimits.validated(listenerRate: 0)
        ).test(.router) { client in
            // Until a first Volume is served the node does not know how large
            // one is, and so how many the rate allows at once.
            _ = try await client.execute(uri: "/volumes/\(free.cid)", method: .get)
            // Twenty readers of each keep asking for a second and a half.
            let end = ContinuousClock.now + .milliseconds(1_500)
            let read = await withTaskGroup(of: (String, Int).self) { group in
                for file in [paid, free] {
                    for _ in 0..<20 {
                        group.addTask {
                            var count = 0
                            while ContinuousClock.now < end {
                                guard let answer = try? await client.execute(uri: "/volumes/\(file.cid)", method: .get),
                                      answer.status == .ok else { break }
                                if ContinuousClock.now < end { count += 1 }
                            }
                            return (file.cid, count)
                        }
                    }
                }
                var read: [String: Int] = [:]
                for await (cid, count) in group { read[cid, default: 0] += count }
                return read
            }
            let theirs = Double(read[paid.cid] ?? 0), rest = Double(read[free.cid] ?? 0)
            XCTAssertGreaterThan(theirs + rest, 40)
            XCTAssertEqual(theirs / (theirs + rest), 0.75, accuracy: 0.08)
        }
    }

    func testTooManyWaitingReadersAreSentElsewhere() async throws {
        let (runtime, _) = try await start(testNode(
            keyByte: 0x78, serving: ContentServingLimits(maxConcurrent: 1, bytesPerSecond: 2_000)))
        addTeardownBlock { await runtime.stop() }
        let (cid, bytes) = try volume(3, 2_000)
        try await runtime.pinVolume(cid, entries: [cid: bytes])
        try await makePublicReadApplication(
            service: runtime, host: "127.0.0.1", port: 8081, limits: try PublicReadRateLimits.validated(listenerRate: 0),
            serving: WebServing(runtime: runtime, maximumWaiting: 2)
        ).test(.router) { client in
            // The first is served at once and uses up the next second.
            let first = try await client.execute(uri: "/volumes/\(cid)", method: .get)
            XCTAssertEqual(first.status, .ok)
            let statuses = await withTaskGroup(of: HTTPResponse.Status?.self) { group in
                for _ in 0..<5 {
                    group.addTask { try? await client.execute(uri: "/volumes/\(cid)", method: .get).status }
                }
                var statuses: [HTTPResponse.Status?] = []
                for await status in group { statuses.append(status) }
                return statuses
            }
            XCTAssertEqual(statuses.filter { $0 == .ok }.count, 2)
            XCTAssertEqual(statuses.filter { $0 == .serviceUnavailable }.count, 3)
        }
    }

    /// Two nodes: what one serves the other on the operator's request counts
    /// to its standing; what is only passed on to a web reader does not; and
    /// web readers do not use standing up.
    func testServingANodeEarnsStandingThatWebReadersDoNotUseUp() async throws {
        let (cid, bytes) = try volume(9, 500_000)
        let (peer, _) = try await start(testNode(keyByte: 0x75))
        addTeardownBlock { await peer.stop() }
        try await peer.pinVolume(cid, entries: [cid: bytes])
        let key = peer.configuration.processPublicKey
        let (node, _) = try await start(testNode(keyByte: 0x76, peers: [
            PeerEndpoint(publicKey: key, host: "127.0.0.1", port: peer.configuration.listenPort)
        ]))
        addTeardownBlock { await node.stop() }
        try await eventually("connected") { await node.ivy.connectedPeers.count == 1 }
        let none = try await node.servingLedger.standing(peer: key)
        XCTAssertEqual(none, 0)
        // Read for others, it earns nothing: a peer could ask for its own.
        let relayed = try await node.fetchVolume(cid, maximumArchiveBytes: .max, maximumEntries: .max)
        XCTAssertNotNil(relayed)
        let still = try await node.servingLedger.standing(peer: key)
        XCTAssertEqual(still, 0)
        let fetched = try await node.fetchVolume(cid)
        XCTAssertNotNil(fetched)
        let earned = try await node.servingLedger.standing(peer: key)
        XCTAssertGreaterThanOrEqual(earned, bytes.count)

        try await node.pinVolume(cid, entries: [cid: bytes])
        try await makePublicReadApplication(service: node, host: "127.0.0.1", port: 8081).test(.router) { client in
            let read = try await client.execute(uri: "/volumes/\(cid)", method: .get)
            XCTAssertEqual(read.status, .ok)
        }
        let after = try await node.servingLedger.standing(peer: key)
        XCTAssertEqual(after, earned)
    }
}
