import CID
import Foundation
import Hummingbird
import HummingbirdTesting
import Multihash
import XCTest
@testable import LatticeNode
@testable import LatticeNodeDaemon

/// The public read port's line, shared by weight while it is full.
final class ServingLineTests: XCTestCase {
    private actor Sent {
        var bytes: [String: Int] = [:]
        func add(_ name: String, _ count: Int) { bytes[name, default: 0] += count }
    }

    /// What `readers` of each Volume are sent in `seconds`.
    private func send(on line: ServingLine, _ readers: [String: Int], seconds: Double) async -> [String: Int] {
        let sent = Sent()
        let end = ContinuousClock.now + .seconds(seconds)
        await withTaskGroup(of: Void.self) { group in
            for (volume, count) in readers {
                for _ in 0..<count {
                    group.addTask {
                        while ContinuousClock.now < end {
                            guard (try? await line.turn(volume, bytes: ServingLine.turnBytes)) != nil else { return }
                            guard ContinuousClock.now < end else { return }
                            await sent.add(volume, ServingLine.turnBytes)
                        }
                    }
                }
            }
        }
        return await sent.bytes
    }

    func testAFullLineIsSharedByWeightHoweverManyAsk() async throws {
        let line = ServingLine(bytesPerSecond: 40e6)
        await line.set("a", .init(weight: 3, volumes: ["x"]))
        await line.set("b", .init(weight: 1, volumes: ["y"]))
        let sent = await send(on: line, ["x": 4, "y": 200], seconds: 1)
        let x = Double(sent["x"] ?? 0), y = Double(sent["y"] ?? 0)
        XCTAssertEqual(x / (x + y), 0.75, accuracy: 0.06)
        XCTAssertLessThan(x + y, 40e6 * 1.4)
        XCTAssertGreaterThan(x + y, 40e6 * 0.7)
    }

    func testWhatOneDoesNotUseTheOthersGetAndTheRestHasAWeightOfOne() async throws {
        let line = ServingLine(bytesPerSecond: 40e6)
        await line.set("a", .init(weight: 3, volumes: ["x"]))
        let alone = await send(on: line, ["other": 4], seconds: 0.5)
        XCTAssertGreaterThan(Double(alone["other"] ?? 0), 0.5 * 40e6 * 0.7)
        let sent = await send(on: line, ["x": 4, "other": 4], seconds: 1)
        let x = Double(sent["x"] ?? 0), other = Double(sent["other"] ?? 0)
        XCTAssertEqual(x / (x + other), 0.75, accuracy: 0.06)
    }

    func testAVolumeOfTwoSharesGetsThePartOfBoth() async throws {
        let line = ServingLine(bytesPerSecond: 40e6)
        await line.set("a", .init(weight: 1, volumes: ["x", "shared"]))
        await line.set("b", .init(weight: 2, volumes: ["shared"]))
        let sent = await send(on: line, ["shared": 8, "other": 8], seconds: 1)
        let shared = Double(sent["shared"] ?? 0), other = Double(sent["other"] ?? 0)
        XCTAssertEqual(shared / (shared + other), 0.75, accuracy: 0.08)
    }

    func testAReaderThatLeavesGivesUpItsTurn() async throws {
        let line = ServingLine(bytesPerSecond: 1_000)
        try await line.turn("x", bytes: 2_000)
        let leaving = Task { try await line.turn("x", bytes: 10_000) }
        try await Task.sleep(for: .milliseconds(50))
        leaving.cancel()
        let left = await leaving.result
        XCTAssertThrowsError(try left.get())
        // Two seconds for what was sent before, and not ten more for the one that left.
        let start = ContinuousClock.now
        try await line.turn("x", bytes: 1)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    func testTooManyWaitingAreRefusedAndNoLimitNeverWaits() async throws {
        let line = ServingLine(bytesPerSecond: 1_000)
        try await line.turn("x", bytes: 10_000_000)
        let waiting = (0..<ServingLine.maximumWaiting).map { _ in Task { try await line.begin("x") } }
        try await Task.sleep(for: .milliseconds(200))
        let refused = try await line.begin("x")
        XCTAssertFalse(refused)
        for reader in waiting { reader.cancel() }
        let open = ServingLine()
        for _ in 0..<1_000 { try await open.turn("x", bytes: 1 << 30) }
    }

    func testTheOperatorSetsSharesAndAPublicReadIsPaced() async throws {
        let (runtime, _) = try await start(testNode(keyByte: 0x74))
        addTeardownBlock { await runtime.stop() }
        let bytes = Data(repeating: 7, count: 600_000), cid = try CID(version: .v1, codec: .dag_cbor, multihash: Multihash(raw: bytes, hashedWith: .sha2_256)).toBaseEncodedString
        try await runtime.pinVolume(cid, entries: [cid: bytes])
        let line = ServingLine(bytesPerSecond: 1e6)
        try await makeApplication(service: runtime, host: "127.0.0.1", port: 8080, line: line).test(.router) { client in
            func put(_ name: String, _ weight: Double, _ volumes: [String]) async throws -> TestResponse {
                try await client.execute(
                    uri: "/serving-shares/\(name)", method: .put,
                    headers: [.authorization: testOperatorAuthorization, .contentType: "application/json"],
                    body: ByteBuffer(bytes: try JSONEncoder().encode(ServingShareRequest(weight: weight, volumes: volumes)))
                )
            }
            func shares(_ response: TestResponse) throws -> [ServingSharesResponse.Share] {
                try JSONDecoder().decode(ServingSharesResponse.self, from: Data(buffer: response.body)).shares
            }
            let set = try await put("app", 3, [cid])
            XCTAssertEqual(try shares(set), [.init(name: "app", weight: 3, volumes: 1)])
            let again = try await put("app", 2, [cid])
            XCTAssertEqual(try shares(again), [.init(name: "app", weight: 2, volumes: 1)], "set as a whole")
            let none = try await put("app", 0, [cid])
            XCTAssertEqual(none.status, .badRequest)
            let bad = try await put("app", 1, ["not a cid"])
            XCTAssertEqual(bad.status, .badRequest)
            let anonymous = try await client.execute(uri: "/serving-shares", method: .get)
            XCTAssertEqual(anonymous.status, .unauthorized)
            let gone = try await client.execute(
                uri: "/serving-shares/app", method: .delete, headers: [.authorization: testOperatorAuthorization]
            )
            XCTAssertEqual(try shares(gone), [])
        }
        try await makePublicReadApplication(service: runtime, host: "127.0.0.1", port: 8081, line: line).test(.router) { client in
            let start = ContinuousClock.now
            let read = try await client.execute(uri: "/volumes/\(cid)", method: .get)
            XCTAssertEqual(read.status, .ok)
            XCTAssertNotNil(Data(buffer: read.body).range(of: bytes))
            XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(350))
            let shares = try await client.execute(uri: "/serving-shares", method: .get)
            XCTAssertEqual(shares.status, .notFound, "not on the public port")
        }
    }
}
