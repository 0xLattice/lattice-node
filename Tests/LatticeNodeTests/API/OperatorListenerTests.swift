import CID
import Crypto
import Foundation
import Hummingbird
import HummingbirdTesting
import Lattice
import Multihash
import XCTest
@testable import LatticeNode
@testable import LatticeNodeDaemon
import LatticeNodeAPI

/// The remote operator listener (`--operator-listen`): bearer tokens with a
/// role or a route list, no cookie, no file paths, an origin allowlist; and
/// tokens made and revoked through the API.
final class OperatorListenerTests: XCTestCase {
    private static let token = "seller-token"
    private static let admin = "admin-token"
    private static let reader = "read-token"
    private static let miner = "miner-token"
    private static let fragment = "fragment-token"
    private static let keepsies = "keepsies-token"
    private static let shop = "shop-token"

    private struct Node {
        let app: Application<RouterResponder<BasicRequestContext>>
        let tokens: TokenStore
        let lifecycle: NodeLifecycle
        let log: NodeLog
    }

    private func node(remote: Bool = true, origins: Set<String> = [], root: HostLayout? = nil) async throws -> Node {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "lattice-operator-listener-\(UUID().uuidString)"
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let configuration = try NodeConfiguration(
            chainPath: ["Nexus"],
            storagePath: directory,
            privateKeyHex: String(repeating: "02", count: 32)
        )
        let storage = try await NodeStorage.openWhenFree(configuration: configuration)
        let service = try await startRuntime(storage, configuration)
        let tokens = TokenStore(try OperatorTokens([
            .init(name: "seller", sha256: OperatorTokens.hash(Self.token), routes: [
                "GET /hosted-chains", "put /config/fragments/{name}", "GET /api/state/account/{addr}", "POST /tokens",
            ]),
            .init(name: "ops", sha256: OperatorTokens.hash(Self.admin), role: "admin"),
            .init(name: "viewer", sha256: OperatorTokens.hash(Self.reader), role: "read"),
            .init(name: "keepsies", sha256: OperatorTokens.hash(Self.keepsies), role: "app", bytes: 100_000),
            .init(name: "shop", sha256: OperatorTokens.hash(Self.shop), role: "app"),
            .init(name: "miner", sha256: OperatorTokens.hash(Self.miner), routes: [
                "GET /status", "POST /mining/templates", "POST /mining/work",
            ]),
            .init(name: "hostmarket", sha256: OperatorTokens.hash(Self.fragment), routes: [
                "GET /config/fragments/hostmarket", "PUT /config/fragments/hostmarket",
            ]),
        ]), file: directory.appendingPathComponent("tokens.json"))
        let lifecycle = NodeLifecycle()
        let log = NodeLog()
        let config = try root.map {
            let merged = try MergedConfig.load(root: $0.root)
            return OperatorConfig(layout: $0, desired: merged, started: merged.topology, runtime: service)
        }
        let control = OperatorControl(
            config: config, tokens: tokens, lifecycle: lifecycle, storagePath: directory, log: log
        )
        let app = remote
            ? makeApplication(
                service: service, host: "10.0.0.5", port: 8090,
                auth: .remote(tokens, allowedOrigins: origins), control: control
            )
            : makeApplication(service: service, host: "127.0.0.1", port: 8080, control: control)
        return Node(app: app, tokens: tokens, lifecycle: lifecycle, log: log)
    }

    private static func bearer(_ token: String) -> HTTPFields { [.authorization: "Bearer \(token)"] }

    func testAListedRouteAnswersItsToken() async throws {
        let app = try await node().app
        try await app.test(.router) { client in
            try await client.execute(uri: "/hosted-chains", method: .get, headers: Self.bearer(Self.token)) {
                XCTAssertEqual($0.status, .ok, String(buffer: $0.body))
            }
            // A route with a parameter is listed as registered.
            try await client.execute(
                uri: "/api/state/account/\(String(repeating: "a", count: 40))", method: .get,
                headers: Self.bearer(Self.token)
            ) { XCTAssertNotEqual($0.status, .forbidden) }
            // A fragment route is listed as registered, its name in braces;
            // a node started with flags has no configuration to change (409).
            try await client.execute(
                uri: "/config/fragments/hostmarket", method: .put,
                headers: [.authorization: "Bearer \(Self.token)", .contentType: "application/json"],
                body: ByteBuffer(string: "{}")
            ) { XCTAssertEqual($0.status, .conflict, String(buffer: $0.body)) }
        }
    }

    /// A separate miner (`lattice mine run --node --token-file`) needs the
    /// template, work and status routes, and its token reaches nothing else.
    func testAMinerTokenReachesTheMiningRoutesAlone() async throws {
        let app = try await node().app
        try await app.test(.router) { client in
            try await client.execute(uri: "/status", method: .get, headers: Self.bearer(Self.miner)) {
                XCTAssertEqual($0.status, .ok, String(buffer: $0.body))
            }
            for uri in ["/mining/templates", "/mining/work"] {
                var headers = Self.bearer(Self.miner)
                headers[.contentType] = "application/json"
                try await client.execute(uri: uri, method: .post, headers: headers, body: ByteBuffer(string: "{}")) {
                    XCTAssertNotEqual($0.status, .forbidden, uri)
                    XCTAssertNotEqual($0.status, .unauthorized, uri)
                }
            }
            for (uri, method) in [
                ("/config", HTTPRequest.Method.patch), ("/hosted-chains", .get), ("/transactions", .post), ("/restart", .post),
                ("/stop", .post), ("/logs", .get),
            ] {
                try await client.execute(uri: uri, method: method, headers: Self.bearer(Self.miner)) {
                    XCTAssertEqual($0.status, .forbidden, uri)
                }
            }
        }
    }

    func testNoOrUnknownTokenIsUnauthorized() async throws {
        let app = try await node().app
        try await app.test(.router) { client in
            for headers: HTTPFields in [[:], [.authorization: "Bearer not-a-token"], [.authorization: "Token \(Self.token)"]] {
                try await client.execute(uri: "/hosted-chains", method: .get, headers: headers) {
                    XCTAssertEqual($0.status, .unauthorized)
                }
            }
            // Nothing is open without one, /health included.
            try await client.execute(uri: "/health", method: .get) { XCTAssertEqual($0.status, .unauthorized) }
        }
    }

    func testARouteOutsideTheTokensListIsForbidden() async throws {
        let app = try await node().app
        try await app.test(.router) { client in
            for (uri, method) in [
                ("/status", HTTPRequest.Method.get), ("/pins", .get), ("/health", .get), ("/no-such-route", .get),
                // Only admin manages tokens, whatever a list names.
                ("/tokens", .post),
            ] {
                try await client.execute(uri: uri, method: method, headers: Self.bearer(Self.token)) {
                    XCTAssertEqual($0.status, .forbidden, uri)
                }
            }
        }
    }

    /// `read` reaches every GET and nothing else; `admin` reaches all.
    private static func sending(_ token: String) -> HTTPFields {
        [.authorization: "Bearer \(token)", .contentType: "application/json"]
    }

    private func file(_ byte: UInt8, _ count: Int) throws -> (cid: String, pin: ByteBuffer) {
        let bytes = Data(repeating: byte, count: count)
        let cid = try CID(version: .v1, codec: .dag_cbor, multihash: Multihash(raw: bytes, hashedWith: .sha2_256))
            .toBaseEncodedString
        return (cid, ByteBuffer(bytes: try JSONEncoder().encode(PinRequest(cid: cid, entries: [cid: bytes]))))
    }

    private static func share(_ volumes: [String]) throws -> ByteBuffer {
        ByteBuffer(bytes: try JSONEncoder().encode(ServingShareRequest(weight: 1, volumes: volumes)))
    }

    /// An application's token pins and shares, and nothing else; what it
    /// set, another application neither sees nor changes.
    func testAnApplicationSeesAndChangesOnlyItsOwn() async throws {
        let app = try await node().app
        let file = try file(7, 1_000)
        try await app.test(.router) { client in
            for (uri, method) in [
                ("/status", HTTPRequest.Method.get), ("/serving-credit", .post), ("/tokens", .get), ("/config", .get),
                ("/stop", .post), ("/hosted-chains", .get),
            ] {
                try await client.execute(uri: uri, method: method, headers: Self.sending(Self.keepsies)) {
                    XCTAssertEqual($0.status, .forbidden, uri)
                }
            }
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.keepsies), body: file.pin) {
                XCTAssertEqual(try JSONDecoder().decode(PinsResponse.self, from: $0.body).pins, [file.cid])
            }
            try await client.execute(
                uri: "/serving-shares/release", method: .put, headers: Self.sending(Self.keepsies), body: try Self.share([file.cid])
            ) {
                XCTAssertEqual(try JSONDecoder().decode(ServingSharesResponse.self, from: $0.body).shares.map(\.name), ["release"])
            }
            // A share names only what the application brought to the node itself.
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.shop), body: file.pin) {
                XCTAssertEqual($0.status, .ok)
            }
            try await client.execute(
                uri: "/serving-shares/theirs", method: .put, headers: Self.sending(Self.shop), body: try Self.share([file.cid])
            ) { XCTAssertEqual($0.status, .conflict, String(buffer: $0.body)) }
            // The other application sees none of it, and its deletes change nothing.
            try await client.execute(uri: "/serving-shares", method: .get, headers: Self.sending(Self.shop)) {
                XCTAssertEqual(try JSONDecoder().decode(ServingSharesResponse.self, from: $0.body).shares, [])
            }
            for uri in ["/pins/\(file.cid)", "/serving-shares/release"] {
                try await client.execute(uri: uri, method: .delete, headers: Self.sending(Self.shop)) {
                    XCTAssertEqual($0.status, .ok, uri)
                }
            }
            try await client.execute(uri: "/serving-shares", method: .get, headers: Self.sending(Self.shop)) {
                XCTAssertEqual(try JSONDecoder().decode(ServingSharesResponse.self, from: $0.body).shares, [])
            }
            try await client.execute(uri: "/pins", method: .get, headers: Self.sending(Self.keepsies)) {
                XCTAssertEqual(try JSONDecoder().decode(PinsResponse.self, from: $0.body).pins, [file.cid])
            }
            // The operator sees whose each share is.
            try await client.execute(uri: "/serving-shares", method: .get, headers: Self.sending(Self.admin)) {
                XCTAssertEqual(
                    try JSONDecoder().decode(ServingSharesResponse.self, from: $0.body).shares.map(\.name), ["keepsies:release"])
            }
        }
    }

    /// An application's pins take no more disk than the operator granted
    /// it, whatever it says of their size.
    func testAnApplicationsPinsStayWithinItsDisk() async throws {
        let app = try await node().app
        let first = try file(1, 60_000), second = try file(2, 60_000)
        try await app.test(.router) { client in
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.keepsies), body: first.pin) {
                XCTAssertEqual($0.status, .ok)
            }
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.keepsies), body: second.pin) {
                XCTAssertEqual($0.status.code, 507, String(buffer: $0.body))
            }
            // The other application holds it; this one's pin of it still counts in full.
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.shop), body: second.pin) {
                XCTAssertEqual($0.status, .ok)
            }
            let unsized = ByteBuffer(bytes: try JSONEncoder().encode(PinRequest(cid: second.cid, entries: [:])))
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.keepsies), body: unsized) {
                XCTAssertEqual($0.status.code, 507)
            }
            try await client.execute(uri: "/pins/\(first.cid)", method: .delete, headers: Self.sending(Self.keepsies)) {
                XCTAssertEqual($0.status, .ok)
            }
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.keepsies), body: second.pin) {
                XCTAssertEqual(try JSONDecoder().decode(PinsResponse.self, from: $0.body).pins, [second.cid])
            }
        }
    }

    /// Revoking an application's token removes the application: what it
    /// pinned and shared goes with it.
    func testRevokingAnApplicationsTokenLetsGoOfWhatItSet() async throws {
        let app = try await node().app
        let file = try file(3, 1_000)
        try await app.test(.router) { client in
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(Self.keepsies), body: file.pin) {
                XCTAssertEqual($0.status, .ok)
            }
            try await client.execute(
                uri: "/serving-shares/release", method: .put, headers: Self.sending(Self.keepsies), body: try Self.share([file.cid])
            ) { XCTAssertEqual($0.status, .ok) }
            try await client.execute(uri: "/tokens/keepsies", method: .delete, headers: Self.sending(Self.admin)) {
                XCTAssertEqual($0.status, .ok, String(buffer: $0.body))
            }
            try await client.execute(uri: "/pins", method: .get, headers: Self.sending(Self.keepsies)) {
                XCTAssertEqual($0.status, .unauthorized)
            }
            try await client.execute(uri: "/serving-shares", method: .get, headers: Self.sending(Self.admin)) {
                XCTAssertEqual(try JSONDecoder().decode(ServingSharesResponse.self, from: $0.body).shares, [])
            }
            // Installed again under the same name, it starts with nothing.
            let made = try await client.execute(
                uri: "/tokens", method: .post, headers: Self.sending(Self.admin),
                body: ByteBuffer(bytes: try JSONEncoder().encode(CreateTokenRequest(name: "keepsies", role: "app", bytes: 10)))
            ) { try JSONDecoder().decode(CreateTokenResponse.self, from: $0.body).token }
            try await client.execute(uri: "/pins", method: .get, headers: Self.sending(made)) {
                XCTAssertEqual(try JSONDecoder().decode(PinsResponse.self, from: $0.body).pins, [])
            }
            try await client.execute(uri: "/pins", method: .post, headers: Self.sending(made), body: file.pin) {
                XCTAssertEqual($0.status.code, 507)
            }
        }
    }

    func testRolesScopeTheirTokens() async throws {
        let app = try await node().app
        try await app.test(.router) { client in
            for uri in ["/status", "/pins", "/hosted-chains", "/disk"] {
                try await client.execute(uri: uri, method: .get, headers: Self.bearer(Self.reader)) {
                    XCTAssertEqual($0.status, .ok, "\(uri): \(String(buffer: $0.body))")
                }
            }
            for (uri, method) in [
                ("/restart", HTTPRequest.Method.post), ("/stop", .post), ("/wipe", .post), ("/config", .patch), ("/tokens", .get),
            ] {
                try await client.execute(uri: uri, method: method, headers: Self.bearer(Self.reader)) {
                    XCTAssertEqual($0.status, .forbidden, uri)
                }
            }
            try await client.execute(uri: "/tokens", method: .get, headers: Self.bearer(Self.admin)) {
                XCTAssertEqual($0.status, .ok)
            }
            // Admin passes the token check to a route's own answer: 409, not
            // 403, for a configuration this node does not own.
            try await client.execute(uri: "/config", method: .get, headers: Self.bearer(Self.admin)) {
                XCTAssertEqual($0.status, .conflict)
            }
        }
    }

    func testTheCookieIsRefused() async throws {
        let app = try await node().app
        let basic = "Basic " + Data("__cookie__:test-cookie".utf8).base64EncodedString()
        try await app.test(.router) { client in
            for authorization in [testOperatorAuthorization, basic] {
                try await client.execute(uri: "/hosted-chains", method: .get, headers: [.authorization: authorization]) {
                    XCTAssertEqual($0.status, .unauthorized, authorization)
                }
            }
        }
    }

    /// Tokens made through the API work from the next request, the secret
    /// shown once and only its hash kept; a revoked one is refused.
    func testTokensAreMadeAndRevokedLive() async throws {
        let node = try await node()
        try await node.app.test(.router) { client in
            var made: CreateTokenResponse?
            try await client.execute(
                uri: "/tokens", method: .post,
                headers: [.authorization: "Bearer \(Self.admin)", .contentType: "application/json"],
                body: ByteBuffer(bytes: try JSONEncoder().encode(CreateTokenRequest(name: "dash", role: "read")))
            ) { response in
                XCTAssertEqual(response.status, .ok, String(buffer: response.body))
                made = try JSONDecoder().decode(CreateTokenResponse.self, from: Data(buffer: response.body))
            }
            let secret = try XCTUnwrap(made?.token)
            let file = try String(contentsOf: node.tokens.file, encoding: .utf8)
            XCTAssertFalse(file.contains(secret), "the file keeps only the hash")
            XCTAssertTrue(file.contains(OperatorTokens.hash(secret)))
            let mode = try FileManager.default.attributesOfItem(atPath: node.tokens.file.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)
            try await client.execute(uri: "/status", method: .get, headers: Self.bearer(secret)) {
                XCTAssertEqual($0.status, .ok)
            }
            // The same name twice, an unknown role, both role and routes: refused.
            for body in [
                CreateTokenRequest(name: "dash", role: "read"), CreateTokenRequest(name: "x", role: "root"),
                CreateTokenRequest(name: "y", role: "read", routes: ["GET /status"]),
                CreateTokenRequest(name: "a b", role: "read"), CreateTokenRequest(name: "%2e", role: "read"),
            ] {
                try await client.execute(
                    uri: "/tokens", method: .post,
                    headers: [.authorization: "Bearer \(Self.admin)", .contentType: "application/json"],
                    body: ByteBuffer(bytes: try JSONEncoder().encode(body))
                ) { XCTAssertTrue([.conflict, .badRequest].contains($0.status), "\(body.name): \($0.status)") }
            }
            try await client.execute(uri: "/tokens/dash", method: .delete, headers: Self.bearer(Self.admin)) {
                XCTAssertEqual($0.status, .ok)
            }
            try await client.execute(uri: "/status", method: .get, headers: Self.bearer(secret)) {
                XCTAssertEqual($0.status, .unauthorized)
            }
            try await client.execute(uri: "/tokens/dash", method: .delete, headers: Self.bearer(Self.admin)) {
                XCTAssertEqual($0.status, .notFound)
            }
        }
        // What the file says is what a restart reads.
        let reloaded = try TokenStore(file: node.tokens.file)
        XCTAssertEqual(reloaded.list().tokens.map(\.name), ["seller", "ops", "viewer", "keepsies", "shop", "miner", "hostmarket"])
    }

    /// The loopback cookie manages tokens too.
    func testTheCookieManagesTokensOnLoopback() async throws {
        let app = try await node(remote: false).app
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/tokens", method: .post,
                headers: [.authorization: testOperatorAuthorization, .contentType: "application/json"],
                body: ByteBuffer(bytes: try JSONEncoder().encode(CreateTokenRequest(name: "ops2", role: "admin")))
            ) { XCTAssertEqual($0.status, .ok, String(buffer: $0.body)) }
        }
    }

    /// Browsers: an unlisted origin is refused, a listed one gets CORS and
    /// still needs a token.
    func testBrowserOriginsAreAllowlisted() async throws {
        let app = try await node(origins: ["https://dash.example"]).app
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/status", method: .get, headers: [.authorization: "Bearer \(Self.reader)", .origin: "https://evil.example"]
            ) { XCTAssertEqual($0.status, .forbidden) }
            // A preflight from an unlisted origin gets no CORS answer.
            try await client.execute(uri: "/status", method: .options, headers: [.origin: "https://evil.example"]) {
                XCTAssertEqual($0.status, .forbidden)
                XCTAssertNil($0.headers[.accessControlAllowOrigin])
            }
            try await client.execute(uri: "/status", method: .options, headers: [.origin: "https://dash.example"]) {
                XCTAssertEqual($0.status, .noContent)
                XCTAssertEqual($0.headers[.accessControlAllowOrigin], "https://dash.example")
                // A fragment is written with PUT, If-Match its version.
                let methods = ($0.headers[.accessControlAllowMethods] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                XCTAssertTrue(methods.contains("PUT") && !methods.contains("PATCH"), "\(methods)")
                XCTAssertTrue($0.headers[.accessControlAllowHeaders]?.contains("If-Match") == true)
                XCTAssertTrue($0.headers[.accessControlAllowHeaders]?.contains("If-None-Match") == true)
            }
            try await client.execute(uri: "/status", method: .get, headers: [.origin: "https://dash.example"]) {
                XCTAssertEqual($0.status, .unauthorized)
                XCTAssertEqual($0.headers[.accessControlAllowOrigin], "https://dash.example")
            }
            try await client.execute(
                uri: "/status", method: .get, headers: [.authorization: "Bearer \(Self.reader)", .origin: "https://dash.example"]
            ) {
                XCTAssertEqual($0.status, .ok)
                XCTAssertEqual($0.headers[.accessControlExposeHeaders], "ETag", "a page reads a fragment's version")
            }
        }
    }

    /// A token may name one fragment: it reaches that one, no other.
    func testATokenNamingAFragmentReachesThatOneAlone() async throws {
        let app = try await node(root: try rootLayout()).app
        try await app.test(.router) { client in
            let headers: HTTPFields = [.authorization: "Bearer \(Self.fragment)", .contentType: "application/json"]
            try await client.execute(
                uri: "/config/fragments/hostmarket", method: .put, headers: headers, body: ByteBuffer(string: "{}")
            ) { XCTAssertEqual($0.status, .ok, String(buffer: $0.body)) }
            try await client.execute(
                uri: "/config/fragments/operator", method: .put, headers: headers, body: ByteBuffer(string: "{}")
            ) { XCTAssertEqual($0.status, .forbidden) }
            try await client.execute(uri: "/config/fragments/hostmarket", method: .delete, headers: headers) {
                XCTAssertEqual($0.status, .forbidden, "only the methods it names")
            }
        }
    }

    /// GET answers a fragment's version (ETag); a PUT or DELETE sent with
    /// another (If-Match) is refused, 412, and so is a PUT naming a version
    /// of a fragment that does not exist.
    func testAFragmentIsWrittenOnlyAsTheVersionRead() async throws {
        let app = try await node(root: try rootLayout()).app
        let json: HTTPFields = [.authorization: "Bearer \(Self.admin)", .contentType: "application/json"]
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/config/fragments/operator", method: .put, headers: json, body: ByteBuffer(string: #"{"minRelayFee":1}"#)
            ) { XCTAssertEqual($0.status, .ok, String(buffer: $0.body)) }
            let etag = try await client.execute(uri: "/config/fragments/operator", method: .get, headers: Self.bearer(Self.admin)) {
                XCTAssertEqual($0.status, .ok)
                return try XCTUnwrap($0.headers[.eTag])
            }
            var matching = json
            matching[.ifMatch] = etag
            try await client.execute(
                uri: "/config/fragments/operator", method: .put, headers: matching, body: ByteBuffer(string: #"{"minRelayFee":2}"#)
            ) { XCTAssertEqual($0.status, .ok, String(buffer: $0.body)) }
            try await client.execute(
                uri: "/config/fragments/operator", method: .put, headers: matching, body: ByteBuffer(string: #"{"minRelayFee":3}"#)
            ) { XCTAssertEqual($0.status, .preconditionFailed) }
            try await client.execute(uri: "/config/fragments/operator", method: .delete, headers: matching) {
                XCTAssertEqual($0.status, .preconditionFailed)
            }
            try await client.execute(
                uri: "/config/fragments/absent", method: .put, headers: matching, body: ByteBuffer(string: "{}")
            ) { XCTAssertEqual($0.status, .preconditionFailed, "If-Match on no fragment") }
        }
    }

    /// `POST /chains` creates a chain once: again the same is no change,
    /// another spec a conflict.
    func testAChainIsCreatedOnceThroughTheAPI() async throws {
        let app = try await node(root: try rootLayout()).app
        let spec = { (blockTime: UInt64) in
            ChainSpec(
                maxNumberOfTransactionsPerBlock: 100, maxStateGrowth: 100_000, premine: 0,
                targetBlockTime: blockTime, initialReward: 10, halvingInterval: 10_000, halfLife: 10
            )
        }
        let first = ByteBuffer(bytes: try JSONEncoder().encode(HostedChain(path: "Nexus/A", spec: spec(1_000))))
        let other = ByteBuffer(bytes: try JSONEncoder().encode(HostedChain(path: "Nexus/A", spec: spec(2_000))))
        let json: HTTPFields = [.authorization: "Bearer \(Self.admin)", .contentType: "application/json"]
        try await app.test(.router) { client in
            for created in [true, false] {
                try await client.execute(uri: "/chains", method: .post, headers: json, body: first) {
                    XCTAssertEqual($0.status, .ok, String(buffer: $0.body))
                    XCTAssertEqual(try JSONDecoder().decode(CreatedChainResponse.self, from: $0.body).created, created)
                }
            }
            try await client.execute(uri: "/chains", method: .post, headers: json, body: other) {
                XCTAssertEqual($0.status, .conflict)
            }
        }
    }

    private func rootLayout() throws -> HostLayout {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("listener-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"listen":4001,"rpc":4003,"peers":[]}"#.utf8).write(to: root.appendingPathComponent(Topology.fileName))
        return HostLayout(root: root.path)
    }

    /// Every credential may ask who it is, and learns its name, role and
    /// routes, never a secret.
    func testWhoamiNamesTheCallersCredential() async throws {
        let remote = try await node().app
        try await remote.test(.router) { client in
            func who(_ secret: String) async throws -> TokensResponse.Token {
                try await client.execute(uri: "/whoami", method: .get, headers: Self.bearer(secret)) {
                    XCTAssertEqual($0.status, .ok)
                    let body = String(buffer: $0.body)
                    XCTAssertFalse(body.contains(secret) || body.contains("sha256"), body)
                    return try JSONDecoder().decode(TokensResponse.Token.self, from: Data(buffer: $0.body))
                }
            }
            let admin = try await who(Self.admin)
            XCTAssertEqual(admin.name, "ops"); XCTAssertEqual(admin.role, "admin"); XCTAssertNil(admin.routes)
            let reader = try await who(Self.reader)
            XCTAssertEqual(reader.name, "viewer"); XCTAssertEqual(reader.role, "read")
            // A routes token need not list /whoami.
            let seller = try await who(Self.token)
            XCTAssertEqual(seller.name, "seller"); XCTAssertNil(seller.role)
            XCTAssertEqual(seller.routes?.contains("GET /hosted-chains"), true)
            try await client.execute(uri: "/whoami", method: .get) { XCTAssertEqual($0.status, .unauthorized) }
            try await client.execute(uri: "/whoami", method: .get, headers: Self.bearer("nobody")) {
                XCTAssertEqual($0.status, .unauthorized)
            }
            // Only GET is open to every token.
            try await client.execute(uri: "/whoami", method: .post, headers: Self.bearer(Self.reader)) {
                XCTAssertEqual($0.status, .forbidden)
            }
        }
        let loopback = try await node(remote: false).app
        try await loopback.test(.router) { client in
            try await client.execute(uri: "/whoami", method: .get, headers: [.authorization: testOperatorAuthorization]) {
                XCTAssertEqual($0.status, .ok)
                let me = try JSONDecoder().decode(TokensResponse.Token.self, from: Data(buffer: $0.body))
                XCTAssertEqual(me.name, "cookie"); XCTAssertEqual(me.role, "admin")
                XCTAssertFalse(String(buffer: $0.body).contains("test-cookie"))
            }
            try await client.execute(uri: "/whoami", method: .get) { XCTAssertEqual($0.status, .unauthorized) }
        }
    }

    func testTokenFileEntriesAreChecked() throws {
        let hash = String(repeating: "ab", count: 32)
        XCTAssertThrowsError(try OperatorTokens([.init(name: "a", sha256: "abc", routes: [])]))
        XCTAssertThrowsError(try OperatorTokens([.init(name: "a", sha256: hash, routes: ["hosted-chains"])]))
        XCTAssertThrowsError(try OperatorTokens([.init(name: "a", sha256: hash)]), "a role or routes")
        XCTAssertThrowsError(try OperatorTokens([.init(name: "a", sha256: hash, role: "owner")]))
        XCTAssertThrowsError(try OperatorTokens([
            .init(name: "a", sha256: hash, routes: []), .init(name: "b", sha256: hash.uppercased(), routes: []),
        ]))
        // The earlier file form, routes only, still reads.
        let entries = try JSONDecoder().decode(
            [OperatorTokens.Entry].self, from: Data(#"[{"name":"s","sha256":"\#(hash)","routes":["GET /status"]}]"#.utf8)
        )
        XCTAssertNoThrow(try OperatorTokens(entries))
    }

    /// The flag is held to the same rule as lattice.json: an address the
    /// listener binds as named, not a name.
    func testTheOperatorListenFlagTakesOnlyAnAddress() throws {
        let tokens = FileManager.default.temporaryDirectory.appendingPathComponent("tokens-\(UUID().uuidString).json")
        for (listen, accepted) in [("ops.example:8090", false), ("127.0.0.1:8090", true), ("[::1]:8090", true), ("localhost:8090", true)] {
            let command = try LatticeNodeCommand.parse(["--operator-listen", listen, "--operator-tokens", tokens.path])
            if accepted {
                XCTAssertNoThrow(try command.plan(), listen)
            } else {
                XCTAssertThrowsError(try command.plan(), listen)
            }
        }
    }

    /// `POST /stop` and `POST /restart` stop the node as SIGTERM does; what
    /// was asked decides its exit (0 or 75), and the first request stands.
    func testStopAndRestartAreAskedOfTheLifecycle() async throws {
        for (route, expected) in [("/stop", NodeLifecycle.Request.stop), ("/restart", .restart)] {
            let node = try await node()
            try await node.app.test(.router) { client in
                try await client.execute(uri: route, method: .post, headers: Self.bearer(Self.admin)) {
                    XCTAssertEqual($0.status, .accepted, String(buffer: $0.body))
                }
            }
            await node.lifecycle.waitForRequest()
            XCTAssertEqual(node.lifecycle.requested, expected, route)
            try await node.app.test(.router) { client in
                try await client.execute(uri: "/restart", method: .post, headers: Self.bearer(Self.admin)) {
                    XCTAssertEqual($0.status, .conflict, "a restart is refused once one is under way")
                }
            }
            XCTAssertFalse(node.lifecycle.ask(.restart))
            XCTAssertEqual(node.lifecycle.requested, expected, "the first request stands")
        }
    }

    /// A wipe runs at the next start, so none is taken once a stop is under
    /// way; before one, it is kept for that start and the node restarts.
    func testAWipeIsRefusedOnceAStopIsUnderWay() async throws {
        for stopFirst in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("wipe-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            try Data(#"{"listen":4001,"rpc":4003,"peers":[]}"#.utf8).write(to: root.appendingPathComponent(Topology.fileName))
            let layout = HostLayout(root: root.path)
            let node = try await node(root: layout)
            try await node.app.test(.router) { client in
                if stopFirst {
                    try await client.execute(uri: "/stop", method: .post, headers: Self.bearer(Self.admin)) {
                        XCTAssertEqual($0.status, .accepted)
                    }
                }
                try await client.execute(uri: "/wipe", method: .post, headers: Self.bearer(Self.admin)) {
                    XCTAssertEqual($0.status, stopFirst ? .conflict : .accepted, String(buffer: $0.body))
                }
            }
            XCTAssertEqual(FileManager.default.fileExists(atPath: layout.wipeRequest.path), !stopFirst)
            XCTAssertEqual(node.lifecycle.requested, stopFirst ? .stop : .restart)
        }
    }

    /// A stop and a wipe at once: whichever is recorded first, a refused
    /// wipe leaves no marker and an accepted one leaves it.
    func testARefusedWipeNeverLeavesAWipePending() async throws {
        for _ in 0..<20 {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("wipe-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            try Data(#"{"listen":4001,"rpc":4003,"peers":[]}"#.utf8).write(to: root.appendingPathComponent(Topology.fileName))
            let layout = HostLayout(root: root.path)
            let node = try await node(root: layout)
            let wipe = try await node.app.test(.router) { client in
                try await withThrowingTaskGroup(of: HTTPResponse.Status?.self) { group in
                    group.addTask {
                        try await client.execute(uri: "/stop", method: .post, headers: Self.bearer(Self.admin)) { _ in }
                        return nil
                    }
                    group.addTask {
                        try await client.execute(uri: "/wipe", method: .post, headers: Self.bearer(Self.admin)) { $0.status }
                    }
                    return try await group.compactMap { $0 }.first { _ in true }
                }
            }
            let marked = FileManager.default.fileExists(atPath: layout.wipeRequest.path)
            switch wipe {
            case .accepted?:
                XCTAssertTrue(marked)
                XCTAssertEqual(node.lifecycle.requested, .restart)
            case .conflict?:
                XCTAssertFalse(marked, "a 409 leaves no wipe pending")
                XCTAssertEqual(node.lifecycle.requested, .stop)
            default:
                XCTFail("wipe answered \(String(describing: wipe))")
            }
        }
    }

    /// `GET /logs` serves the node's own recent output from memory.
    func testLogsAreTheNodesRecentOutput() async throws {
        let node = try await node()
        node.log.append("one\ntwo\nthree")
        try await node.app.test(.router) { client in
            try await client.execute(uri: "/logs?tail=2", method: .get, headers: Self.bearer(Self.reader)) {
                XCTAssertEqual($0.status, .ok)
                XCTAssertEqual(String(buffer: $0.body), "two\nthree\n")
            }
            try await client.execute(uri: "/logs?file=node", method: .get, headers: Self.bearer(Self.reader)) {
                XCTAssertEqual(String(buffer: $0.body), "one\ntwo\nthree\n")
            }
            try await client.execute(uri: "/logs?file=mine", method: .get, headers: Self.bearer(Self.reader)) {
                XCTAssertEqual($0.status, .notFound, "a client's log is not the node's")
            }
        }
    }
}
