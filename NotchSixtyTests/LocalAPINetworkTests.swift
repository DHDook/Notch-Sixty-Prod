import CryptoKit
import Foundation
import Network
import Security
import XCTest
@testable import NotchSixty

/// E16 S5: the certificate, pairing, and the TLS listener for "Allow devices on this network".
@MainActor
final class LocalAPINetworkTests: XCTestCase {
    typealias FakeClock = LocalAPITests.FakeClock
    typealias RawClient = LocalAPITests.RawClient

    // MARK: Certificate

    private func certificateManager(
        store: LocalAPICertificateStore = InMemoryLocalAPICertificateStore(), clock: ControlClock = FakeClock()
    ) -> LocalAPICertificateManager {
        LocalAPICertificateManager(store: store, clock: clock)
    }

    func testCertificateParsesAsAValidSelfSignedP256Certificate() throws {
        let clock = FakeClock()
        clock.now = Date()
        let manager = certificateManager(clock: clock)
        guard case .success(let material) = manager.material() else { return XCTFail("no material") }
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, material.certificate as CFData))
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificate) as String?, LocalAPICertificateBuilder.commonName)

        let key = try P256.Signing.PrivateKey(x963Representation: material.privateKey)
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let exported = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        XCTAssertEqual(exported, key.publicKey.x963Representation, "the certificate carries the stored key")

        // The signature checks out: the certificate is its own trust anchor.
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        let anchored = try XCTUnwrap(trust)
        SecTrustSetAnchorCertificates(anchored, [certificate] as CFArray)
        SecTrustSetAnchorCertificatesOnly(anchored, true)
        var error: CFError?
        XCTAssertTrue(SecTrustEvaluateWithError(anchored, &error), "\(String(describing: error))")
    }

    func testFingerprintIsTheSHA256OfTheDERAndSurvivesRelaunch() {
        let store = InMemoryLocalAPICertificateStore()
        let first = certificateManager(store: store)
        guard case .success(let a) = first.material() else { return XCTFail() }
        XCTAssertEqual(a.fingerprint, SHA256.hash(data: a.certificate).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(a.fingerprint.count, 64)
        XCTAssertEqual(a.fingerprintDisplay.split(separator: ":").count, 32)

        // A new manager over the same store is a relaunch: same certificate, same fingerprint.
        let second = certificateManager(store: store)
        guard case .success(let b) = second.material() else { return XCTFail() }
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.fingerprint, b.fingerprint)

        // A different store makes a different certificate.
        guard case .success(let c) = certificateManager().material() else { return XCTFail() }
        XCTAssertNotEqual(a.fingerprint, c.fingerprint)
    }

    func testAnUnsavableCertificateIsReportedAndACorruptOneIsReplaced() {
        let store = InMemoryLocalAPICertificateStore()
        store.failSaves = true
        XCTAssertEqual(certificateManager(store: store).material().failureValue, .notSaved)
        store.failSaves = false
        _ = store.save(LocalAPICertificateMaterial(privateKey: Data([1, 2, 3]), certificate: Data([4, 5])))
        guard case .success(let fresh) = certificateManager(store: store).material() else { return XCTFail() }
        XCTAssertEqual(fresh.privateKey.count, 97)
        XCTAssertNotNil(SecCertificateCreateWithData(nil, fresh.certificate as CFData))
    }

    func testDERLengthsAndIntegers() {
        XCTAssertEqual(LocalAPIDER.length(5), [5])
        XCTAssertEqual(LocalAPIDER.length(127), [0x7F])
        XCTAssertEqual(LocalAPIDER.length(128), [0x81, 0x80])
        XCTAssertEqual(LocalAPIDER.length(300), [0x82, 0x01, 0x2C])
        XCTAssertEqual(LocalAPIDER.integer([0x80]), [0x02, 0x02, 0x00, 0x80])
        XCTAssertEqual(LocalAPIDER.integer([0x00, 0x00, 0x7F]), [0x02, 0x01, 0x7F])
        XCTAssertEqual(LocalAPIDER.integer([]), [0x02, 0x01, 0x00])
    }

    func testInfoPlistDeclaresLocalNetworkAndBonjour() {
        let bonjour = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
        XCTAssertEqual(bonjour, [LocalAPIServer.bonjourType])
        let usage = Bundle.main.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String
        XCTAssertFalse(usage?.isEmpty ?? true)
    }

    // MARK: Pairing

    private struct PairingRig {
        var clock: FakeClock
        var tokens: LocalAPITokenManager
        var pairing: LocalAPIPairing
    }

    private final class CodeSource: @unchecked Sendable {
        private var codes: [UInt32]
        init(_ codes: [UInt32]) { self.codes = codes }
        func next() -> UInt32 { codes.isEmpty ? 0 : codes.removeFirst() }
    }

    private func pairingRig(codes: [UInt32] = [123_456, 654_321, 111_111]) -> PairingRig {
        let clock = FakeClock()
        let tokens = LocalAPITokenManager(store: InMemoryLocalAPITokenStore(), clock: clock)
        let source = CodeSource(codes)
        let pairing = LocalAPIPairing(tokens: tokens, clock: clock, randomValue: { source.next() })
        return PairingRig(clock: clock, tokens: tokens, pairing: pairing)
    }

    func testCodeIsSixDigitsAndFreshOnEveryRequest() {
        let rig = pairingRig(codes: [42, 987_654_321])
        XCTAssertEqual(rig.pairing.newCode().code, "000042")
        XCTAssertEqual(rig.pairing.newCode().code, "654321")
    }

    func testCodeExpiresAfterTwoMinutes() {
        let rig = pairingRig()
        let offer = rig.pairing.newCode()
        XCTAssertEqual(offer.expiresAt.timeIntervalSince(rig.clock.now), 120)
        rig.clock.now = rig.clock.now.addingTimeInterval(119)
        XCTAssertNotNil(rig.pairing.activeOffer)
        rig.clock.now = rig.clock.now.addingTimeInterval(1)
        XCTAssertNil(rig.pairing.activeOffer)
        XCTAssertEqual(rig.pairing.redeem(code: offer.code, name: "Phone").failureValue, .expired)
        XCTAssertTrue(rig.tokens.records.isEmpty)
        XCTAssertEqual(rig.pairing.redeem(code: offer.code, name: "Phone").failureValue, .noCode)
    }

    func testFiveWrongTriesLockTheCodeEvenForTheRightOne() {
        let rig = pairingRig()
        let offer = rig.pairing.newCode()
        for left in [4, 3, 2, 1] {
            XCTAssertEqual(rig.pairing.redeem(code: "000000", name: "x").failureValue, .wrongCode(triesLeft: left))
        }
        XCTAssertEqual(rig.pairing.redeem(code: "000000", name: "x").failureValue, .locked)
        XCTAssertEqual(rig.pairing.redeem(code: offer.code, name: "x").failureValue, .noCode, "the right code no longer works")
        XCTAssertTrue(rig.tokens.records.isEmpty)
        // A new code starts fresh.
        let next = rig.pairing.newCode()
        XCTAssertNotNil(rig.pairing.redeem(code: next.code, name: "Phone").successValue)
    }

    func testTheTokenIsIssuedOncePerCode() throws {
        let rig = pairingRig()
        var paired = 0
        rig.pairing.onPaired = { paired += 1 }
        let offer = rig.pairing.newCode()
        let made = try XCTUnwrap(rig.pairing.redeem(code: offer.code, name: "Phone").successValue)
        XCTAssertEqual(made.record.name, "Phone")
        XCTAssertNotNil(rig.tokens.record(for: made.token))
        XCTAssertEqual(paired, 1)
        XCTAssertNil(rig.pairing.offer)
        XCTAssertEqual(rig.pairing.redeem(code: offer.code, name: "Again").failureValue, .noCode)
        XCTAssertEqual(rig.tokens.records.count, 1)
    }

    // MARK: Router

    private func routerRig() -> (router: LocalAPIRouter, pairing: LocalAPIPairing, tokens: LocalAPITokenManager) {
        let clock = FakeClock()
        let service = ControlService(host: ControlServiceTests.FakeHost(), isEnabled: { true })
        let tokens = LocalAPITokenManager(store: InMemoryLocalAPITokenStore(), clock: clock)
        let router = LocalAPIRouter(service: service, tokens: tokens, limiter: LocalAPIRateLimiter(clock: clock))
        let pairing = LocalAPIPairing(tokens: tokens, clock: clock, randomValue: { 123_456 })
        router.pairing = pairing
        return (router, pairing, tokens)
    }

    private func pairRequest(_ code: String, name: String = "Phone") -> LocalAPIRequest {
        LocalAPIRequest(
            method: "POST", path: "/v1/pair", query: nil, headers: [:],
            body: Data("{\"code\":\"\(code)\",\"name\":\"\(name)\"}".utf8))
    }

    private func response(_ outcome: LocalAPIRouter.Outcome) -> LocalAPIResponse? {
        if case .response(let response) = outcome { return response }
        return nil
    }

    func testPairEndpointExistsOnlyOnTheTLSListenerWhilePairing() async throws {
        let rig = routerRig()
        let offer = rig.pairing.newCode()
        // Plain listener (loopback): no such path, it needs a token like everything else.
        let plainOut = await rig.router.handle(pairRequest(offer.code), secure: false); let plain = try XCTUnwrap(response(plainOut))
        XCTAssertEqual(plain.status, 401)
        // TLS listener with the right code: a token comes back and works.
        let secureOut = await rig.router.handle(pairRequest(offer.code), secure: true); let secure = try XCTUnwrap(response(secureOut))
        XCTAssertEqual(secure.status, 200)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: secure.body) as? [String: Any])
        let token = try XCTUnwrap(body["token"] as? String)
        XCTAssertNotNil(rig.tokens.record(for: token))
        // The code is spent.
        let againOut = await rig.router.handle(pairRequest(offer.code), secure: true); let again = try XCTUnwrap(response(againOut))
        XCTAssertEqual(again.status, 403)
        // With pairing switched off the path is just an unauthenticated request.
        rig.router.pairing = nil
        let offOut = await rig.router.handle(pairRequest(offer.code), secure: true); let off = try XCTUnwrap(response(offOut))
        XCTAssertEqual(off.status, 401)
    }

    func testPairRefusalsCarryTheirStatus() async throws {
        let rig = routerRig()
        rig.pairing.newCode()
        for _ in 0..<4 {
            let wrongOut = await rig.router.handle(pairRequest("000000"), secure: true); let wrong = try XCTUnwrap(response(wrongOut))
            XCTAssertEqual(wrong.status, 403)
        }
        let lockedOut = await rig.router.handle(pairRequest("000000"), secure: true); let locked = try XCTUnwrap(response(lockedOut))
        XCTAssertEqual(locked.status, 429)
        XCTAssertTrue(rig.tokens.records.isEmpty)
        let get = LocalAPIRequest(method: "GET", path: "/v1/pair", query: nil, headers: [:], body: Data())
        let o405 = await rig.router.handle(get, secure: true); XCTAssertEqual(response(o405)?.status, 405)
        let bad = LocalAPIRequest(method: "POST", path: "/v1/pair", query: nil, headers: [:], body: Data("nope".utf8))
        let o400 = await rig.router.handle(bad, secure: true); XCTAssertEqual(response(o400)?.status, 400)
    }

    func testPairRefusesBrowserOrigins() async throws {
        let rig = routerRig()
        let offer = rig.pairing.newCode()
        var request = pairRequest(offer.code)
        request.headers["origin"] = "https://example.com"
        let o403 = await rig.router.handle(request, secure: true); XCTAssertEqual(response(o403)?.status, 403)
        XCTAssertNotNil(rig.pairing.offer, "a refused request does not spend the code")
    }

    // MARK: TLS sockets

    private struct LANRig {
        var server: LocalAPIServer
        var router: LocalAPIRouter
        var pairing: LocalAPIPairing
        var tokens: LocalAPITokenManager
        var material: LocalAPICertificateMaterial
        var identity: sec_identity_t
    }

    private func lanServer() throws -> LANRig {
        let clock = FakeClock()
        let service = ControlService(host: ControlServiceTests.FakeHost(), isEnabled: { true })
        let tokens = LocalAPITokenManager(store: InMemoryLocalAPITokenStore(), clock: clock)
        let router = LocalAPIRouter(service: service, tokens: tokens, limiter: LocalAPIRateLimiter(clock: clock))
        let pairing = LocalAPIPairing(tokens: tokens, clock: clock, randomValue: { 123_456 })
        router.pairing = pairing
        let snapshots = ControlSnapshotPublisher(service: service, clock: clock)
        let server = LocalAPIServer(
            router: router, snapshots: snapshots, snapshot: { service.snapshot }, clock: clock,
            configuration: .init(port: 0, lanPort: 0, advertiseBonjour: false))
        let manager = certificateManager(clock: clock)
        guard case .success(let material) = manager.material() else { throw XCTSkip("no certificate") }
        guard case .success(let identity) = manager.identity(for: material) else {
            XCTFail("no TLS identity could be made: \(manager.identity(for: material))"); throw CancellationError()
        }
        return LANRig(
            server: server, router: router, pairing: pairing, tokens: tokens, material: material, identity: identity)
    }

    private nonisolated static func tlsParameters(pinning fingerprint: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let ref = sec_trust_copy_ref(trust).takeRetainedValue()
            let chain = SecTrustCopyCertificateChain(ref) as? [SecCertificate]
            guard let leaf = chain?.first else { return complete(false) }
            let data = SecCertificateCopyData(leaf) as Data
            complete(LocalAPICertificateMaterial.fingerprint(of: data) == fingerprint)
        }, .main)
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }

    func testPlainHTTPIsRefusedOnTheLANListener() async throws {
        let rig = try lanServer()
        try await rig.server.start()
        try await rig.server.startLAN(identity: rig.identity)
        defer { rig.server.stop() }
        let lan = try XCTUnwrap(rig.server.lanPort)
        let made = try XCTUnwrap(rig.tokens.create(name: "t").successValue)

        let client = RawClient(port: lan)
        _ = await client.connect()
        client.startReading()
        client.send("GET /v1/status HTTP/1.1\r\nAuthorization: Bearer \(made.token)\r\n\r\n")
        let closed = await client.waitFor { client.closed }
        XCTAssertTrue(closed, "the TLS handshake fails and the socket closes")
        XCTAssertFalse(client.text.contains("HTTP/1.1"), "no HTTP answer in the clear: \(client.text)")
        client.cancel()
    }

    func testPinnedTLSClientPairsAndThenUsesItsToken() async throws {
        let rig = try lanServer()
        try await rig.server.start()
        try await rig.server.startLAN(identity: rig.identity)
        defer { rig.server.stop() }
        let lan = try XCTUnwrap(rig.server.lanPort)
        XCTAssertNotEqual(lan, rig.server.port)
        let offer = rig.pairing.newCode()

        let client = RawClient(port: lan, parameters: Self.tlsParameters(pinning: rig.material.fingerprint))
        let connected = await client.connect()
        XCTAssertTrue(connected, "the pinned fingerprint matches")
        client.startReading()
        let body = "{\"code\":\"\(offer.code)\",\"name\":\"Tablet\"}"
        client.send("POST /v1/pair HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let paired = await client.waitFor { client.text.contains("\"token\"") }
        XCTAssertTrue(paired, client.text)
        XCTAssertTrue(client.text.hasPrefix("HTTP/1.1 200"))
        XCTAssertEqual(rig.tokens.records.map(\.name), ["Tablet"])
        client.cancel()
    }

    func testAWrongFingerprintIsNotTrusted() async throws {
        let rig = try lanServer()
        try await rig.server.start()
        try await rig.server.startLAN(identity: rig.identity)
        defer { rig.server.stop() }
        let client = RawClient(
            port: try XCTUnwrap(rig.server.lanPort),
            parameters: Self.tlsParameters(pinning: String(repeating: "0", count: 64)))
        let connected = await client.connect()
        XCTAssertFalse(connected)
        client.cancel()
    }

    func testTurningTheLANOffDropsLANClientsAndKeepsLoopback() async throws {
        let rig = try lanServer()
        try await rig.server.start()
        try await rig.server.startLAN(identity: rig.identity)
        defer { rig.server.stop() }
        let lan = try XCTUnwrap(rig.server.lanPort)
        let loopbackPort = try XCTUnwrap(rig.server.port)

        let remote = RawClient(port: lan, parameters: Self.tlsParameters(pinning: rig.material.fingerprint))
        _ = await remote.connect()
        remote.startReading()
        let counted = await remote.waitFor { rig.server.lanConnectionCount == 1 }
        XCTAssertTrue(counted)
        remote.send("GET /v1/status HTTP/1.1\r\n\r\n")
        let handshaken = await remote.waitFor { remote.text.hasPrefix("HTTP/1.1 401") }
        XCTAssertTrue(handshaken, "the TLS session is up before it is dropped: \(remote.text)")
        let local = RawClient(port: loopbackPort)
        _ = await local.connect()
        local.startReading()

        rig.server.stopLAN()
        XCTAssertFalse(rig.server.isLANRunning)
        XCTAssertNil(rig.server.lanPort)
        let dropped = await remote.waitFor { remote.closed }
        XCTAssertTrue(dropped, "the LAN client is dropped")
        XCTAssertEqual(rig.server.lanConnectionCount, 0)
        XCTAssertTrue(rig.server.isRunning)
        XCTAssertFalse(local.closed, "the loopback client stays")
        local.send("GET /v1/status HTTP/1.1\r\n\r\n")
        let answered = await local.waitFor { local.text.hasPrefix("HTTP/1.1 401") }
        XCTAssertTrue(answered, local.text)
        remote.cancel()
        local.cancel()
    }

    func testLANCannotStartBeforeTheLoopbackListener() async throws {
        let rig = try lanServer()
        try await rig.server.startLAN(identity: rig.identity)
        XCTAssertFalse(rig.server.isLANRunning)
    }

    // MARK: Controller

    private static let quitName = Notification.Name("LocalAPINetworkTests.quit")

    private func controller(
        lan: Bool = false, api: Bool = true, store: InMemoryLocalAPICertificateStore = InMemoryLocalAPICertificateStore()
    ) -> LocalAPIController {
        let defaults = UserDefaults(suiteName: testSuiteName("LocalAPINetworkTests-\(UUID().uuidString)"))!
        defaults.set(api, forKey: LocalAPIController.enabledKey)
        defaults.set(lan, forKey: LocalAPIController.lanEnabledKey)
        let flagSet = FeatureFlags(
            defaults: UserDefaults(suiteName: testSuiteName("LocalAPINetworkTests-\(UUID().uuidString)"))!, policy: .launchArgumentOnly,
            arguments: ["-NotchSixtyFeatures", "e16.local-api"], environment: [:])
        let service = ControlService(host: ControlServiceTests.FakeHost(), isEnabled: { true })
        return LocalAPIController(
            service: service, store: InMemoryLocalAPITokenStore(), defaults: defaults, flags: { flagSet },
            configuration: .init(port: 0, lanPort: 0, advertiseBonjour: false), clock: FakeClock(),
            certificateStore: store, hostName: "test-mac.local", terminationName: Self.quitName)
    }

    /// E40 S3: a quit notice stops the listener whichever thread posts it (at once from the main thread).
    func testAQuitNoticeFromAnyThreadStopsTheListener() async throws {
        for background in [false, true] {
            let api = controller()
            api.startIfEnabled()
            await api.waitUntilSettled()
            XCTAssertNotNil(api.boundPort)
            if background {
                let name = Self.quitName
                await Task.detached { NotificationCenter.default.post(name: name, object: nil) }.value
                for _ in 0..<500 where api.boundPort != nil { try await Task.sleep(for: .milliseconds(5)) }
            } else {
                NotificationCenter.default.post(name: Self.quitName, object: nil)
            }
            XCTAssertNil(api.boundPort)
        }
    }

    func testTheLANSwitchIsOffByDefaultAndNeedsTheLocalAPI() async {
        let api = controller(lan: false)
        api.startIfEnabled()
        await api.waitUntilSettled()
        XCTAssertFalse(api.isLANEnabled)
        XCTAssertEqual(api.lanStatus, .off)
        XCTAssertNil(api.lanPort)
        api.shutdown()

        let waiting = controller(lan: true, api: false)
        waiting.startIfEnabled()
        XCTAssertEqual(waiting.lanStatus, .off, "nothing runs while the local API is off")
        waiting.setLANEnabled(true)
        XCTAssertEqual(waiting.lanStatus, .waitingForLocalAPI)
        XCTAssertNil(waiting.lanPort)
    }

    func testControllerRunsPairsAndStopsTheLANListener() async throws {
        let store = InMemoryLocalAPICertificateStore()
        let api = controller(lan: true, store: store)
        api.startIfEnabled()
        await api.waitUntilSettled()
        await api.waitUntilLANSettled()
        guard case .running(let lanPort) = api.lanStatus else {
            if case .failed(let reason) = api.lanStatus { XCTFail("LAN failed: \(reason)"); return }
            return XCTFail("\(api.lanStatus)")
        }
        let material = try XCTUnwrap(store.material)
        XCTAssertEqual(api.fingerprint, material.fingerprintDisplay)
        XCTAssertNil(api.pairingOffer)
        XCTAssertNil(api.pairingLinkText)

        api.showPairingCode()
        let offer = try XCTUnwrap(api.pairingOffer)
        let link = try XCTUnwrap(api.pairingLinkText)
        XCTAssertEqual(
            link, "notchsixty-pair://test-mac.local:\(lanPort)/?code=\(offer.code)&fp=\(material.fingerprint)")
        XCTAssertNotNil(LocalAPISettingsContent.qrImage(link))

        let client = RawClient(port: lanPort, parameters: Self.tlsParameters(pinning: material.fingerprint))
        let connected = await client.connect()
        XCTAssertTrue(connected)
        client.startReading()
        let body = "{\"code\":\"\(offer.code)\",\"name\":\"Phone\"}"
        client.send("POST /v1/pair HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let paired = await client.waitFor { api.tokens.count == 1 }
        XCTAssertTrue(paired, client.text)
        XCTAssertNil(api.pairingOffer, "the code is gone once used")

        api.setLANEnabled(false)
        XCTAssertEqual(api.lanStatus, .off)
        XCTAssertNil(api.lanPort)
        guard case .running = api.status else { return XCTFail("loopback keeps running") }
        let dropped = await client.waitFor { client.closed }
        XCTAssertTrue(dropped)
        client.cancel()

        api.shutdown()
        XCTAssertEqual(api.status, .off)
    }
}

extension Result {
    fileprivate var failureValue: Failure? { if case .failure(let error) = self { return error } else { return nil } }
    fileprivate var successValue: Success? { if case .success(let value) = self { return value } else { return nil } }
}
