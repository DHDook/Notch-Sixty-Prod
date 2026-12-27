import AppKit
import Foundation
import Network
import XCTest
@testable import NotchSixty

/// E16 S4: the local API. Parser and framing tables, tokens, the router against a fake host, then real loopback sockets.
@MainActor
final class LocalAPITests: XCTestCase {
    final class FakeClock: ControlClock {
        var now = Date(timeIntervalSince1970: 1_000)
    }

    typealias FakeHost = ControlServiceTests.FakeHost

    private func request(_ text: String) -> LocalAPIHTTPParser.Result {
        LocalAPIHTTPParser.parse(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8))
    }

    // MARK: Connections

    /// Adding the same object again models a new connection at a freed connection's address.
    func testALateCallbackForAnOldConnectionDoesNotRemoveANewerOne() {
        final class Member {}
        let member = Member()
        var registry = LocalAPIConnectionRegistry<Member>()
        let old = registry.add(member)
        registry.remove(old)  // close()
        let newer = registry.add(member)
        registry.remove(old)  // the old connection's .cancelled, arriving late
        XCTAssertNotEqual(old, newer)
        XCTAssertNotNil(registry.members[newer])
        XCTAssertEqual(registry.members.count, 1)
    }

    // MARK: Parser

    func testParserTable() {
        guard case .request(let get, let used) = request("GET /v1/status?x=1 HTTP/1.1\nHost: a\nAuthorization: Bearer abc\n\n") else {
            return XCTFail("valid GET")
        }
        XCTAssertEqual(get.path, "/v1/status")
        XCTAssertEqual(get.query, "x=1")
        XCTAssertEqual(get.bearerToken, "abc")
        XCTAssertGreaterThan(used, 0)

        guard case .request(let post, _) = request("POST /v1/mute HTTP/1.1\nContent-Length: 14\n\n{\"muted\":true}") else {
            return XCTFail("valid POST")
        }
        XCTAssertEqual(String(data: post.body, encoding: .utf8), "{\"muted\":true}")

        XCTAssertEqual(request("POST /v1/mute HTTP/1.1\nContent-Length: 14\n\n{\"mu"), .needMore)
        XCTAssertEqual(request("GET /v1/status HTTP/1.1\nHost: a\n"), .needMore)
        XCTAssertEqual(failure(request("PUT /v1/status HTTP/1.1\n\n")), 405)
        XCTAssertEqual(failure(request("DELETE /v1/status HTTP/1.1\n\n")), 405)
        XCTAssertEqual(failure(request("GET /v1/status HTTP/1.0\n\n")), 400)
        XCTAssertEqual(failure(request("GET v1/status HTTP/1.1\n\n")), 400)
        XCTAssertEqual(failure(request("POST /v1/mute HTTP/1.1\nTransfer-Encoding: chunked\n\n")), 501)
        XCTAssertEqual(failure(request("POST /v1/mute HTTP/1.1\nContent-Length: 20000\n\n")), 413)
        XCTAssertEqual(failure(request("POST /v1/mute HTTP/1.1\nContent-Length: x\n\n")), 400)
        XCTAssertEqual(failure(request("POST /v1/mute HTTP/1.1\nContent-Length: 1\nContent-Length: 1\n\nx")), 400)
        XCTAssertEqual(failure(request("GET /v1/status HTTP/1.1\nContent-Length: 4\n\nabcd")), 400)
        XCTAssertEqual(failure(request("GET /v1/status HTTP/1.1\nbad header\n\n")), 400)
    }

    func testParserLimitsHeaderCountLineLengthAndSize() {
        let many = (0..<45).map { "X-\($0): v" }.joined(separator: "\n")
        XCTAssertEqual(failure(request("GET /v1/status HTTP/1.1\n\(many)\n\n")), 431)
        let long = String(repeating: "a", count: 5000)
        XCTAssertEqual(failure(request("GET /v1/status HTTP/1.1\nX: \(long)\n\n")), 431)
        let huge = Data(repeating: 0x61, count: LocalAPIHTTPParser.maxRequestBytes + 10)
        XCTAssertEqual(failure(LocalAPIHTTPParser.parse(huge)), 431)
    }

    func testParserKeepsPipelinedBytesForTheNextRequest() {
        let two = "GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\n"
        guard case .request(let first, let consumed) = LocalAPIHTTPParser.parse(Data(two.utf8)) else { return XCTFail() }
        XCTAssertEqual(first.path, "/a")
        XCTAssertEqual(consumed, "GET /a HTTP/1.1\r\n\r\n".utf8.count)
    }

    private func failure(_ result: LocalAPIHTTPParser.Result) -> Int? {
        if case .failure(let error) = result { return error.status }
        return nil
    }

    // MARK: Websocket framing

    func testAcceptKeyMatchesTheRFCExample() {
        XCTAssertEqual(LocalAPIWebSocket.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testFramesRoundTripAndClientRulesAreEnforced() {
        let masked = Self.clientFrame(.text, Data("hi".utf8))
        guard case .frame(let frame, let used) = LocalAPIWebSocket.decode(masked) else { return XCTFail() }
        XCTAssertEqual(frame.opcode, .text)
        XCTAssertEqual(String(data: frame.payload, encoding: .utf8), "hi")
        XCTAssertEqual(used, masked.count)
        XCTAssertEqual(LocalAPIWebSocket.decode(masked.prefix(3)), .needMore)
        // Unmasked client frame, oversize frame, fragmented data frame.
        XCTAssertEqual(LocalAPIWebSocket.decode(Data([0x81, 0x02, 0x68, 0x69])), .violation(1002))
        XCTAssertEqual(LocalAPIWebSocket.decode(Data([0x81, 0xFF, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0])), .violation(1009))
        XCTAssertEqual(LocalAPIWebSocket.decode(Data([0x01, 0x80, 0, 0, 0, 0])), .violation(1003))
        // Server frames are unmasked with the right length forms.
        XCTAssertEqual(LocalAPIWebSocket.encode(.text, Data("hi".utf8)), Data([0x81, 0x02, 0x68, 0x69]))
        XCTAssertEqual(LocalAPIWebSocket.encode(.text, Data(repeating: 1, count: 200)).prefix(4), Data([0x81, 126, 0, 200]))
    }

    static func clientFrame(_ opcode: LocalAPIWebSocket.Opcode, _ payload: Data) -> Data {
        let mask: [UInt8] = [1, 2, 3, 4]
        var out = Data([0x80 | opcode.rawValue, 0x80 | UInt8(payload.count)])
        out.append(contentsOf: mask)
        for (index, byte) in payload.enumerated() { out.append(byte ^ mask[index % 4]) }
        return out
    }

    // MARK: Tokens

    func testTokensAreStoredAsHashesAndCanBeRevoked() throws {
        let store = InMemoryLocalAPITokenStore()
        let manager = LocalAPITokenManager(store: store, randomBytes: { [UInt8](repeating: 7, count: 32) })
        guard case .success(let made) = manager.create(name: "  Script ") else { return XCTFail() }
        XCTAssertTrue(made.token.hasPrefix(LocalAPITokenManager.prefix))
        XCTAssertEqual(made.record.name, "Script")
        XCTAssertEqual(store.records.count, 1)
        XCTAssertFalse(store.records[0].hash.contains(made.token))
        XCTAssertEqual(store.records[0].hash, LocalAPITokenManager.hash(made.token))
        XCTAssertEqual(manager.record(for: made.token)?.id, made.record.id)
        XCTAssertNil(manager.record(for: made.token + "x"))
        // A fresh manager reads the same store.
        XCTAssertNotNil(LocalAPITokenManager(store: store).record(for: made.token))
        XCTAssertTrue(manager.revoke(made.record.id))
        XCTAssertNil(manager.record(for: made.token))
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertFalse(manager.revoke(UUID()))
    }

    func testTokenCreationRefusals() {
        let store = InMemoryLocalAPITokenStore()
        let manager = LocalAPITokenManager(store: store)
        XCTAssertEqual(failureOf(manager.create(name: "  ")), .emptyName)
        store.failSaves = true
        XCTAssertEqual(failureOf(manager.create(name: "a")), .storeFailed)
        XCTAssertTrue(manager.records.isEmpty)
        store.failSaves = false
        for index in 0..<LocalAPITokenManager.maxTokens { _ = manager.create(name: "t\(index)") }
        XCTAssertEqual(failureOf(manager.create(name: "one more")), .tooMany)
        let weak = LocalAPITokenManager(store: InMemoryLocalAPITokenStore(), randomBytes: { [] })
        XCTAssertEqual(failureOf(weak.create(name: "a")), .randomnessUnavailable)
    }

    func testTwoTokensDiffer() {
        let manager = LocalAPITokenManager(store: InMemoryLocalAPITokenStore())
        guard case .success(let a) = manager.create(name: "a"), case .success(let b) = manager.create(name: "b") else {
            return XCTFail()
        }
        XCTAssertNotEqual(a.token, b.token)
        XCTAssertEqual(a.token.count, LocalAPITokenManager.prefix.count + 43)  // 256 bits, base64url, no padding
    }

    private func failureOf<T>(_ result: Result<T, LocalAPITokenManager.CreateError>) -> LocalAPITokenManager.CreateError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    // MARK: Router

    private struct Rig {
        var host: FakeHost
        var clock: FakeClock
        var service: ControlService
        var manager: LocalAPITokenManager
        var router: LocalAPIRouter
        var token: String
        var tokenID: UUID
    }

    private func rig(enabled: Bool = true) -> Rig {
        let host = FakeHost()
        let clock = FakeClock()
        let service = ControlService(host: host, isEnabled: { enabled })
        let manager = LocalAPITokenManager(store: InMemoryLocalAPITokenStore(), clock: clock)
        guard case .success(let made) = manager.create(name: "test") else { fatalError("token") }
        let router = LocalAPIRouter(service: service, tokens: manager, limiter: LocalAPIRateLimiter(clock: clock))
        return Rig(host: host, clock: clock, service: service, manager: manager, router: router, token: made.token, tokenID: made.record.id)
    }

    private func call(
        _ rig: Rig, _ method: String, _ path: String, body: String = "", token: String? = nil,
        headers: [String: String] = [:]
    ) async -> LocalAPIResponse {
        var all = headers
        if let token = token ?? Optional(rig.token) { all["authorization"] = "Bearer \(token)" }
        let outcome = await rig.router.handle(
            LocalAPIRequest(method: method, path: path, query: nil, headers: all, body: Data(body.utf8)))
        guard case .response(let response) = outcome else { fatalError("expected a response") }
        return response
    }

    private func json(_ response: LocalAPIResponse) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
    }

    func testUnauthenticatedAndRevokedRequestsGet401() async {
        let rig = rig()
        let none = await rig.router.handle(
            LocalAPIRequest(method: "GET", path: "/v1/status", query: nil, headers: [:], body: Data()))
        guard case .response(let missing) = none else { return XCTFail() }
        XCTAssertEqual(missing.status, 401)
        XCTAssertEqual(missing.headers["WWW-Authenticate"], "Bearer")
        let wrong = await call(rig, "GET", "/v1/status", token: "n60_wrong")
        XCTAssertEqual(wrong.status, 401)
        let ok = await call(rig, "GET", "/v1/status")
        XCTAssertEqual(ok.status, 200)
        rig.manager.revoke(rig.tokenID)
        let revoked = await call(rig, "GET", "/v1/status")
        XCTAssertEqual(revoked.status, 401)
        XCTAssertTrue(rig.host.calls.isEmpty)
    }

    func testBrowserOriginIsRefusedEvenWithAToken() async {
        let rig = rig()
        let response = await call(rig, "GET", "/v1/status", headers: ["origin": "https://example.com"])
        XCTAssertEqual(response.status, 403)
    }

    func testRateLimitIs20PerSecondPerTokenAndRecovers() async {
        let rig = rig()
        for _ in 0..<20 {
            let response = await call(rig, "GET", "/v1/status")
            XCTAssertEqual(response.status, 200)
        }
        let limited = await call(rig, "GET", "/v1/status")
        XCTAssertEqual(limited.status, 429)
        XCTAssertNotNil(limited.headers["Retry-After"])
        // Another token has its own budget.
        guard case .success(let other) = rig.manager.create(name: "other") else { return XCTFail() }
        let second = await call(rig, "GET", "/v1/status", token: other.token)
        XCTAssertEqual(second.status, 200)
        rig.clock.now.addTimeInterval(1.1)
        let after = await call(rig, "GET", "/v1/status")
        XCTAssertEqual(after.status, 200)
    }

    func testUnknownVersionAndPathAre404AndEveryResponseCarriesTheVersion() async {
        let rig = rig()
        let v2 = await call(rig, "GET", "/v2/status")
        XCTAssertEqual(v2.status, 404)
        XCTAssertEqual((json(v2)["error"] as? [String: Any])?["code"] as? String, "unknown_version")
        let nope = await call(rig, "GET", "/v1/nothing")
        XCTAssertEqual(nope.status, 404)
        let bare = await call(rig, "GET", "/status")
        XCTAssertEqual(bare.status, 404)
        for response in [v2, nope, bare, await call(rig, "GET", "/v1/status")] {
            XCTAssertEqual(json(response)["api"] as? String, "v1")
            XCTAssertTrue(response.serialized(keepAlive: true).starts(with: Data("HTTP/1.1 \(response.status)".utf8)))
            XCTAssertEqual(
                String(data: response.serialized(keepAlive: true), encoding: .utf8)?.contains("X-NotchSixty-API: v1"), true)
        }
    }

    func testStatusSystemsAndPresetsAreReadOnly() async {
        let rig = rig()
        let system = UUID(), preset = UUID()
        rig.host.systems = [ControlSystemInfo(id: system, name: "Desk", outputUID: "desk")]
        rig.host.presets = [ControlPresetInfo(id: preset, name: "Film")]
        rig.host.selectedSystemID = system
        let status = await call(rig, "GET", "/v1/status")
        let state = json(status)["state"] as? [String: Any]
        XCTAssertEqual(state?["volumeLevel"] as? Double, 0.5)
        XCTAssertEqual((state?["system"] as? [String: Any])?["name"] as? String, "Desk")
        let systems = await call(rig, "GET", "/v1/systems")
        XCTAssertEqual(((json(systems)["systems"] as? [[String: Any]])?.first)?["outputUID"] as? String, "desk")
        XCTAssertEqual(json(systems)["selected"] as? String, system.uuidString)
        let presets = await call(rig, "GET", "/v1/presets")
        XCTAssertEqual(((json(presets)["presets"] as? [[String: Any]])?.first)?["name"] as? String, "Film")
        XCTAssertTrue(json(presets)["selected"] is NSNull)
        let wrongMethod = await call(rig, "POST", "/v1/status")
        XCTAssertEqual(wrongMethod.status, 405)
        XCTAssertEqual(wrongMethod.headers["Allow"], "GET")
        XCTAssertTrue(rig.host.calls.isEmpty)
    }

    func testCommandEndpointsMapToControlServiceCommands() async {
        let rig = rig()
        let system = UUID(), preset = UUID()
        rig.host.systems = [ControlSystemInfo(id: system, name: "Desk", outputUID: "desk")]
        rig.host.presets = [ControlPresetInfo(id: preset, name: "Film")]
        rig.host.lifecycleState = .running
        let steps: [(String, String)] = [
            ("/v1/volume", "{\"level\":0.25}"), ("/v1/volume", "{\"step\":0.05}"), ("/v1/mute", "{\"muted\":true}"),
            ("/v1/mute", "{\"toggle\":true}"), ("/v1/bypass", "{\"on\":true}"), ("/v1/room-correction", "{\"on\":true}"),
            ("/v1/preset", "{\"id\":\"\(preset.uuidString)\"}"), ("/v1/system", "{\"id\":\"\(system.uuidString)\"}"),
            ("/v1/processing", "{\"on\":false}")
        ]
        for (path, body) in steps {
            let response = await call(rig, "POST", path, body: body)
            XCTAssertEqual(response.status, 200, path)
            XCTAssertEqual(json(response)["ok"] as? Bool, true)
        }
        XCTAssertEqual(
            rig.host.calls,
            ["volume 0.25", "volume 0.3", "mute true", "mute false", "bypass true", "rc true", "preset", "system", "stop"])
    }

    /// E38 S31 (G132): a superseded select is a success that says so; a refusal stays 409.
    func testSupersededSystemSelectAnswers200WithTheFlagAndARefusalStays409() async {
        let rig = rig()
        let system = UUID()
        rig.host.systems = [ControlSystemInfo(id: system, name: "Desk", outputUID: "desk")]
        rig.host.lifecycleState = .running
        rig.host.systemOutcome = .superseded
        let body = "{\"id\":\"\(system.uuidString)\"}"
        let superseded = await call(rig, "POST", "/v1/system", body: body)
        XCTAssertEqual(superseded.status, 200)
        XCTAssertEqual(json(superseded)["ok"] as? Bool, true)
        XCTAssertEqual(json(superseded)["superseded"] as? Bool, true)
        XCTAssertNotNil(json(superseded)["state"])
        rig.host.systemOutcome = .refused("Nope.")
        let refused = await call(rig, "POST", "/v1/system", body: body)
        XCTAssertEqual(refused.status, 409)
        XCTAssertNil(json(refused)["superseded"])
    }

    func testRefusalsAndBadBodiesAreReturnedNotApplied() async {
        let rig = rig()
        rig.host.lifecycleState = .running
        rig.host.systems = [ControlSystemInfo(id: UUID(), name: "Lounge", outputUID: "lounge")]
        let other = await call(rig, "POST", "/v1/system", body: "{\"id\":\"\(rig.host.systems[0].id.uuidString)\"}")
        XCTAssertEqual(other.status, 409)
        XCTAssertEqual(
            (json(other)["error"] as? [String: Any])?["message"] as? String, ControlRefusal.otherOutput("Lounge DAC"))
        let range = await call(rig, "POST", "/v1/volume", body: "{\"level\":7}")
        XCTAssertEqual(range.status, 409)
        for (path, body) in [("/v1/bypass", "{\"on\":1}"), ("/v1/bypass", "[]"), ("/v1/bypass", "{}"), ("/v1/volume", "{\"level\":true}"),
                             ("/v1/system", "{\"id\":\"nope\"}"), ("/v1/mute", "{\"toggle\":false}"), ("/v1/mute", "not json")] {
            let response = await call(rig, "POST", path, body: body)
            XCTAssertEqual(response.status, 400, "\(path) \(body)")
        }
        XCTAssertTrue(rig.host.calls.isEmpty)
        rig.host.safeLaunchActive = true
        let safe = await call(rig, "POST", "/v1/bypass", body: "{\"on\":true}")
        XCTAssertEqual(safe.status, 409)
    }

    func testFlagOffAnswers503AndTouchesNothing() async {
        let rig = rig(enabled: false)
        let response = await call(rig, "POST", "/v1/bypass", body: "{\"on\":true}")
        XCTAssertEqual(response.status, 503)
        XCTAssertTrue(rig.host.calls.isEmpty)
    }

    func testNoRouteExistsForQuietZoneMIMOOrOutput() async {
        let rig = rig()
        for path in ["/v1/arm", "/v1/quiet-zone", "/v1/mimo", "/v1/output", "/v1/quietzone/arm"] {
            let response = await call(rig, "POST", path, body: "{\"on\":true}")
            XCTAssertEqual(response.status, 404, path)
        }
        XCTAssertTrue(rig.host.calls.isEmpty)
    }

    // MARK: Loopback sockets

    final class OnceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        /// True the first time only.
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    final class RawClient: @unchecked Sendable {
        private(set) var connection: NWConnection
        private let port: UInt16
        private let host: String
        private let parameters: NWParameters
        private(set) var received = Data()
        private(set) var closed = false

        init(port: UInt16, host: String = "127.0.0.1", parameters: NWParameters = .tcp) {
            self.port = port
            self.host = host
            self.parameters = parameters
            connection = Self.makeConnection(host: host, port: port, parameters: parameters)
        }

        private static func makeConnection(host: String, port: UInt16, parameters: NWParameters) -> NWConnection {
            NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        }

        /// Connects once. Under parallel XCTest workers Network.framework can report `.waiting` or `.failed` for a
        /// loopback path that is still being evaluated, so a `.waiting` state is given `waitingGrace` to turn `.ready`
        /// before the attempt counts as failed.
        private func connectOnce(waitingGrace: TimeInterval) async -> Bool {
            await withCheckedContinuation { continuation in
                let once = OnceBox()
                connection.stateUpdateHandler = { [connection] state in
                    switch state {
                    case .ready: if once.claim() { continuation.resume(returning: true) }
                    case .failed, .cancelled: if once.claim() { continuation.resume(returning: false) }
                    case .waiting:
                        DispatchQueue.global().asyncAfter(deadline: .now() + waitingGrace) {
                            if once.claim() { connection.cancel(); continuation.resume(returning: false) }
                        }
                    default: break
                    }
                }
                connection.start(queue: .global())
            }
        }

        /// Connects (defaults: one attempt, `.waiting` counts as failure, as the refusal tests need), retrying with a fresh connection when an attempt fails (an `NWConnection` cannot be restarted).
        func connect(attempts: Int = 1, waitingGrace: TimeInterval = 0) async -> Bool {
            for attempt in 0..<attempts {
                if attempt > 0 {
                    connection.cancel()
                    connection = Self.makeConnection(host: host, port: port, parameters: parameters)
                    try? await Task.sleep(for: .milliseconds(50 * attempt))
                }
                if await connectOnce(waitingGrace: waitingGrace) { return true }
            }
            return false
        }

        func startReading() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data { DispatchQueue.main.async { self.received.append(data) } }
                if complete || error != nil {
                    DispatchQueue.main.async { self.closed = true }
                } else {
                    self.startReading()
                }
            }
        }

        func send(_ text: String) { send(Data(text.utf8)) }
        func send(_ data: Data) { connection.send(content: data, completion: .contentProcessed { _ in }) }

        @MainActor func waitFor(_ predicate: @escaping () -> Bool, timeout: TimeInterval = 5) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return predicate()
        }

        var text: String { String(decoding: received, as: UTF8.self) }
        func cancel() { connection.cancel() }
    }

    private func makeServer(
        _ rig: Rig, configuration: LocalAPIServer.Configuration = .init(port: 0)
    ) -> LocalAPIServer {
        let snapshots = ControlSnapshotPublisher(service: rig.service, clock: rig.clock)
        return LocalAPIServer(
            router: rig.router, snapshots: snapshots, snapshot: { rig.service.snapshot },
            clock: rig.clock, configuration: configuration)
    }

    private func httpGet(_ path: String, token: String?) -> String {
        "GET \(path) HTTP/1.1\r\nHost: localhost\r\n" + (token.map { "Authorization: Bearer \($0)\r\n" } ?? "") + "\r\n"
    }

    func testLoopbackRoundTripThroughRealSockets() async throws {
        let rig = rig()
        let server = makeServer(rig)
        try await server.start()
        defer { server.stop() }
        let port = try XCTUnwrap(server.port)

        let client = RawClient(port: port)
        let connected = await client.connect(attempts: 5, waitingGrace: 2)
        XCTAssertTrue(connected)
        client.startReading()
        client.send(httpGet("/v1/status", token: rig.token))
        let gotStatus = await client.waitFor { client.text.contains("\"volumeLevel\"") }
        XCTAssertTrue(gotStatus, client.text)
        XCTAssertTrue(client.text.hasPrefix("HTTP/1.1 200 OK"))

        // The same connection serves a second request (keep-alive) and a command.
        let body = "{\"muted\":true}"
        client.send("POST /v1/mute HTTP/1.1\r\nAuthorization: Bearer \(rig.token)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let muted = await client.waitFor { rig.host.isMuted }
        XCTAssertTrue(muted)
        client.cancel()

        let bad = RawClient(port: port)
        let badConnected = await bad.connect(attempts: 5, waitingGrace: 2)
        XCTAssertTrue(badConnected)
        bad.startReading()
        bad.send("GET /v1/status HTTP/1.1\r\n\r\n")
        let unauthorised = await bad.waitFor { bad.text.hasPrefix("HTTP/1.1 401") }
        XCTAssertTrue(unauthorised, bad.text)
        bad.cancel()

        let chunked = RawClient(port: port)
        let chunkedConnected = await chunked.connect(attempts: 5, waitingGrace: 2)
        XCTAssertTrue(chunkedConnected)
        chunked.startReading()
        chunked.send("POST /v1/mute HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")
        let refused = await chunked.waitFor { chunked.text.hasPrefix("HTTP/1.1 501") }
        XCTAssertTrue(refused, chunked.text)
        let closed = await chunked.waitFor { chunked.closed }
        XCTAssertTrue(closed, "a bad request closes the socket")
        chunked.cancel()
    }

    func testListenersBindLoopbackOnly() async throws {
        for family in [LocalAPIServer.Family.ipv4, .ipv6] {
            let parameters = LocalAPIServer.listenerParameters(family)
            guard case .hostPort(let host, _) = parameters.requiredLocalEndpoint else { return XCTFail("no local endpoint") }
            switch host {
            case .ipv4(let address): XCTAssertTrue(address.isLoopback)
            case .ipv6(let address): XCTAssertTrue(address.isLoopback)
            default: XCTFail("wildcard or name host")
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .loopback)
        }
        XCTAssertTrue(LocalAPIServer.isLoopback(.hostPort(host: .ipv4(.loopback), port: 80)))
        XCTAssertTrue(LocalAPIServer.isLoopback(.hostPort(host: .ipv6(.loopback), port: 80)))
        XCTAssertFalse(LocalAPIServer.isLoopback(.hostPort(host: "192.168.1.5", port: 80)))
        XCTAssertFalse(LocalAPIServer.isLoopback(.hostPort(host: .ipv4(.any), port: 80)))
        XCTAssertFalse(LocalAPIServer.isLoopback(.hostPort(host: "example.com", port: 80)))
        XCTAssertFalse(LocalAPIServer.isLoopback(.service(name: "x", type: "_a._tcp", domain: "", interface: nil)))
    }

    func testWebSocketGetsTheFirstStateThenOneEventPerCoalescedChange() async throws {
        let rig = rig()
        let server = makeServer(rig)
        try await server.start()
        defer { server.stop() }
        server.tick()  // primes the publisher so the connect-time state is the only event so far
        rig.clock.now.addTimeInterval(0.2)
        let client = RawClient(port: try XCTUnwrap(server.port))
        _ = await client.connect()
        client.startReading()
        client.send(
            "GET /v1/events HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(rig.token)\r\n\r\n")
        let upgraded = await client.waitFor { client.text.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") && client.text.contains("\"event\":\"state\"") }
        XCTAssertTrue(upgraded, client.text)
        XCTAssertTrue(client.text.hasPrefix("HTTP/1.1 101"))
        XCTAssertEqual(server.webSocketCount, 1)
        let afterHandshake = client.text.components(separatedBy: "\"event\":\"state\"").count - 1
        XCTAssertEqual(afterHandshake, 1)

        // No change, no event. One change, one event; two changes inside the 100 ms window, one held event.
        server.tick()
        server.tick()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(client.text.components(separatedBy: "\"event\":\"state\"").count - 1, 1)
        rig.host.isBypassed = true
        server.tick()
        let first = await client.waitFor { client.text.components(separatedBy: "\"event\":\"state\"").count - 1 == 2 }
        XCTAssertTrue(first)
        rig.host.isMuted = true
        rig.host.volumeLevel = 0.8
        server.tick()
        server.tick()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(client.text.components(separatedBy: "\"event\":\"state\"").count - 1, 2, "held inside the window")
        rig.clock.now.addTimeInterval(0.2)
        server.tick()
        let second = await client.waitFor { client.text.components(separatedBy: "\"event\":\"state\"").count - 1 == 3 }
        XCTAssertTrue(second)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(client.text.components(separatedBy: "\"event\":\"state\"").count - 1, 3)
        XCTAssertTrue(client.text.contains("\"bypassed\":true"))
        client.cancel()
    }

    func testPingIsAnsweredAndFifthEventClientIsRefused() async throws {
        let rig = rig()
        let server = makeServer(rig, configuration: .init(port: 0, maxWebSocketClients: 2))
        try await server.start()
        defer { server.stop() }
        let port = try XCTUnwrap(server.port)
        let upgrade = "GET /v1/events HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc=\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(rig.token)\r\n\r\n"
        var clients: [RawClient] = []
        for _ in 0..<2 {
            let client = RawClient(port: port)
            _ = await client.connect()
            client.startReading()
            client.send(upgrade)
            let up = await client.waitFor { client.text.contains("\"event\":\"state\"") }
            XCTAssertTrue(up)
            clients.append(client)
        }
        let third = RawClient(port: port)
        _ = await third.connect()
        third.startReading()
        third.send(upgrade)
        let refused = await third.waitFor { third.text.hasPrefix("HTTP/1.1 503") }
        XCTAssertTrue(refused, third.text)

        let before = clients[0].received.count
        clients[0].send(Self.clientFrame(.ping, Data("x".utf8)))
        let ponged = await clients[0].waitFor { clients[0].received.count > before && clients[0].received.suffix(3) == Data([0x8A, 0x01, 0x78]) }
        XCTAssertTrue(ponged)
        (clients + [third]).forEach { $0.cancel() }
    }

    func testRevokingATokenClosesItsEventStream() async throws {
        let rig = rig()
        let server = makeServer(rig)
        try await server.start()
        defer { server.stop() }
        let client = RawClient(port: try XCTUnwrap(server.port))
        _ = await client.connect()
        client.startReading()
        client.send("GET /v1/events HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc=\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(rig.token)\r\n\r\n")
        let up = await client.waitFor { server.webSocketCount == 1 }
        XCTAssertTrue(up)
        server.disconnect(tokenID: rig.tokenID)
        let closed = await client.waitFor { client.closed }
        XCTAssertTrue(closed)
        XCTAssertEqual(server.webSocketCount, 0)
        client.cancel()
    }

    func testIdleSocketsAreClosedAfterTheTimeout() async throws {
        let rig = rig()
        let server = makeServer(rig, configuration: .init(port: 0, idleTimeout: 300))
        try await server.start()
        defer { server.stop() }
        let client = RawClient(port: try XCTUnwrap(server.port))
        _ = await client.connect()
        client.startReading()
        let counted = await client.waitFor { server.connectionCount == 1 }
        XCTAssertTrue(counted)
        rig.clock.now.addTimeInterval(299)
        server.sweepIdle()
        XCTAssertEqual(server.connectionCount, 1)
        rig.clock.now.addTimeInterval(2)
        server.sweepIdle()
        XCTAssertEqual(server.connectionCount, 0)
        let closed = await client.waitFor { client.closed }
        XCTAssertTrue(closed)
        client.cancel()
    }

    func testStopClosesSocketsAndStopsListening() async throws {
        let rig = rig()
        let server = makeServer(rig)
        try await server.start()
        let port = try XCTUnwrap(server.port)
        let client = RawClient(port: port)
        _ = await client.connect()
        client.startReading()
        _ = await client.waitFor { server.connectionCount == 1 }
        server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertNil(server.port)
        let closed = await client.waitFor { client.closed }
        XCTAssertTrue(closed)
        let stopped = await refusesConnections(port)
        XCTAssertTrue(stopped, "nothing listens after stop")
        client.cancel()
    }

    /// True once a new connection to the port is refused (a cancelled listener closes a moment later).
    private func refusesConnections(_ port: UInt16) async -> Bool {
        for _ in 0..<40 {
            let probe = RawClient(port: port)
            let reachable = await probe.connect()
            probe.cancel()
            if !reachable { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    // MARK: Controller

    private func flags(localAPI: Bool) -> FeatureFlags {
        FeatureFlags(
            defaults: UserDefaults(suiteName: testSuiteName("LocalAPITests-\(UUID().uuidString)"))!, policy: .launchArgumentOnly,
            arguments: ["-NotchSixtyFeatures", localAPI ? "e16.local-api" : "-e16.local-api"], environment: [:])
    }

    private static let quitName = Notification.Name("LocalAPITests.quit")

    private func controller(_ rig: Rig, localAPI: Bool = true, enabled: Bool = false) -> LocalAPIController {
        let defaults = UserDefaults(suiteName: testSuiteName("LocalAPITests-\(UUID().uuidString)"))!
        defaults.set(enabled, forKey: LocalAPIController.enabledKey)
        let flagSet = flags(localAPI: localAPI)
        return LocalAPIController(
            service: rig.service, store: InMemoryLocalAPITokenStore(), defaults: defaults, flags: { flagSet },
            configuration: .init(port: 0), clock: rig.clock, terminationName: Self.quitName)
    }

    func testTheListenerIsOffByDefaultAndFollowsTheSwitch() async {
        let rig = rig()
        let api = controller(rig)
        api.startIfEnabled()
        await api.waitUntilSettled()
        XCTAssertEqual(api.status, .off)
        XCTAssertNil(api.boundPort)

        api.setEnabled(true)
        await api.waitUntilSettled()
        guard case .running(let port) = api.status else { return XCTFail("\(api.status)") }
        let client = RawClient(port: port)
        let reachable = await client.connect()
        XCTAssertTrue(reachable)
        client.cancel()

        api.setEnabled(false)
        XCTAssertEqual(api.status, .off)
        let stopped = await refusesConnections(port)
        XCTAssertTrue(stopped, "nothing listens after stop")
    }

    func testTheFlagOffKeepsTheListenerDownEvenWhenSwitchedOn() async {
        let rig = rig()
        let api = controller(rig, localAPI: false, enabled: true)
        api.startIfEnabled()
        await api.waitUntilSettled()
        XCTAssertEqual(api.status, .off)
        XCTAssertNil(api.boundPort)
    }

    func testQuitStopsTheListenerAndASavedSwitchRestartsIt() async {
        let rig = rig()
        let api = controller(rig, enabled: true)
        api.startIfEnabled()
        await api.waitUntilSettled()
        guard case .running(let port) = api.status else { return XCTFail("\(api.status)") }
        NotificationCenter.default.post(name: Self.quitName, object: nil)
        XCTAssertEqual(api.status, .off)
        let stopped = await refusesConnections(port)
        XCTAssertTrue(stopped, "nothing listens after stop")
    }

    func testTokensMadeInTheControllerWorkAndRevokeStopsThem() async throws {
        let rig = rig()
        let api = controller(rig, enabled: true)
        api.startIfEnabled()
        await api.waitUntilSettled()
        api.createToken(name: "Phone")
        let made = try XCTUnwrap(api.newToken)
        XCTAssertEqual(api.tokens.map(\.name), ["Phone"])
        guard case .running(let port) = api.status else { return XCTFail() }

        let client = RawClient(port: port)
        _ = await client.connect()
        client.startReading()
        client.send(httpGet("/v1/status", token: made.text))
        let ok = await client.waitFor { client.text.hasPrefix("HTTP/1.1 200") }
        XCTAssertTrue(ok, client.text)
        api.dismissNewToken()
        XCTAssertNil(api.newToken)

        api.revoke(api.tokens[0].id)
        XCTAssertTrue(api.tokens.isEmpty)
        let again = RawClient(port: port)
        _ = await again.connect()
        again.startReading()
        again.send(httpGet("/v1/status", token: made.text))
        let denied = await again.waitFor { again.text.hasPrefix("HTTP/1.1 401") }
        XCTAssertTrue(denied, again.text)
        client.cancel()
        again.cancel()
        api.shutdown()
    }

    func testAPortInUseIsReportedNotHidden() async throws {
        let rig = rig()
        let first = makeServer(rig)
        try await first.start()
        defer { first.stop() }
        let port = try XCTUnwrap(first.port)
        let second = makeServer(rig, configuration: .init(port: port))
        do {
            try await second.start()
            second.stop()
            XCTFail("the port was already taken")
        } catch {
            XCTAssertTrue(error is LocalAPIServer.StartError)
            XCTAssertFalse(second.isRunning)
        }
    }

    func testTheStatusLinesAreDistinct() {
        let lines = [
            LocalAPISettingsContent.statusText(.off), LocalAPISettingsContent.statusText(.starting),
            LocalAPISettingsContent.statusText(.running(port: 47_600)), LocalAPISettingsContent.statusText(.failed("x"))
        ]
        XCTAssertEqual(Set(lines).count, 4)
        XCTAssertTrue(lines[2].contains("47600"))
    }
}
