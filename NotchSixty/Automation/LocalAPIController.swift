import AppKit
import Combine
import Foundation

// E16 S4 (behind `e16.local-api`): owns the local API for the app. The switch is off by default and is the only thing
// that starts the listener; it also needs `e16.local-api` (and the commands need `e16.automation`, which
// `ControlService` checks). The listener stops when the switch goes off, when the flag goes off and on quit.
// Tokens are made and revoked here; the readable token is held only until the user dismisses it.

@MainActor
final class LocalAPIController: ObservableObject {
    enum Status: Equatable {
        case off
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    static let enabledKey = PreferenceKeys.Automation.localAPIEnabled
    static let lanEnabledKey = PreferenceKeys.Automation.localAPILANEnabled

    enum LANStatus: Equatable {
        case off
        case waitingForLocalAPI
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var tokens: [LocalAPITokenRecord]
    /// The token text, shown once after it is made.
    @Published private(set) var newToken: (name: String, text: String)?
    @Published private(set) var message: String?
    @Published private(set) var isEnabled: Bool
    /// "Allow devices on this network" (E16 S5): off by default, and only effective while the local API itself is on.
    @Published private(set) var isLANEnabled: Bool
    @Published private(set) var lanStatus: LANStatus = .off
    @Published private(set) var pairingOffer: LocalAPIPairing.Offer?
    /// `AB:CD:...` SHA-256 of the certificate, shown so a client can pin it.
    @Published private(set) var fingerprint: String?

    private let service: ControlService
    private let tokenManager: LocalAPITokenManager
    private let defaults: UserDefaults
    private let flags: @MainActor () -> FeatureFlags
    private let configuration: LocalAPIServer.Configuration
    private let clock: ControlClock
    private let terminationName: Notification.Name
    private let certificates: LocalAPICertificateManager
    private let hostName: String
    private var server: LocalAPIServer?
    private var router: LocalAPIRouter?
    private var pairing: LocalAPIPairing?
    private var lanTask: Task<Void, Never>?
    private var material: LocalAPICertificateMaterial?
    private var startTask: Task<Void, Never>?
    private var terminateObserver: AnyCancellable?
    private var restoreObserver: AnyCancellable?

    init(
        service: ControlService,
        store: LocalAPITokenStore = KeychainLocalAPITokenStore(),
        defaults: UserDefaults = .standard,
        flags: @escaping @MainActor () -> FeatureFlags = { FeatureFlags() },
        configuration: LocalAPIServer.Configuration = .init(),
        clock: ControlClock = SystemControlClock(),
        certificateStore: LocalAPICertificateStore = KeychainLocalAPICertificateStore(),
        hostName: String = ProcessInfo.processInfo.hostName,
        terminationName: Notification.Name = NSApplication.willTerminateNotification
    ) {
        self.terminationName = terminationName
        self.service = service
        self.defaults = defaults
        self.flags = flags
        self.configuration = configuration
        self.clock = clock
        self.tokenManager = LocalAPITokenManager(store: store, clock: clock)
        self.tokens = tokenManager.records
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.isLANEnabled = defaults.bool(forKey: Self.lanEnabledKey)
        self.certificates = LocalAPICertificateManager(store: certificateStore, clock: clock)
        self.hostName = hostName
        restoreObserver = NotificationCenter.default.publisher(for: .automationPreferencesDidChange)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.reloadFromDefaults() } }
    }

    /// E16 S6 (G10, G13): a backup restore or "Restore default settings" changed the stored switches; follow them. A
    /// listener that is running stops when its switch is now off; one that is off starts only if its switch is on.
    func reloadFromDefaults() {
        let api = defaults.bool(forKey: Self.enabledKey)
        let lan = defaults.bool(forKey: Self.lanEnabledKey)
        let apiChanged = api != isEnabled
        let lanChanged = lan != isLANEnabled
        isEnabled = api
        isLANEnabled = lan
        if apiChanged { applySwitch() }
        if lanChanged || apiChanged { applyLAN() }
    }

    var isAvailable: Bool { flags().isEnabled(.localAPI) }
    var boundPort: UInt16? { server?.port }
    var webSocketCount: Int { server?.webSocketCount ?? 0 }
    var lanPort: UInt16? { server?.lanPort }
    var lanConnectionCount: Int { server?.lanConnectionCount ?? 0 }

    /// The text the QR code carries, or nil when no code is showing or the LAN listener is not up.
    var pairingLinkText: String? {
        guard let offer = pairingOffer, let port = lanPort, let material else { return nil }
        return LocalAPIPairingLink.text(host: hostName, port: port, code: offer.code, fingerprint: material.fingerprint)
    }

    /// At launch: start the listener only if the user switched it on and the flag is on.
    func startIfEnabled() {
        terminateObserver = NotificationCenter.default.publisher(for: terminationName)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.shutdown() } }
        if isEnabled { applySwitch() }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
        applySwitch()
    }

    func setLANEnabled(_ enabled: Bool) {
        isLANEnabled = enabled
        defaults.set(enabled, forKey: Self.lanEnabledKey)
        applyLAN()
    }

    /// Shows a new pairing code (2 minutes, five tries). Only while the LAN listener is up.
    func showPairingCode() {
        guard let pairing, lanPort != nil else { return }
        pairing.newCode()
    }

    func cancelPairing() { pairing?.cancel() }

    /// Waits for the LAN listener to settle (tests).
    func waitUntilLANSettled() async { await lanTask?.value }

    /// Waits for a start in progress (tests).
    func waitUntilSettled() async { await startTask?.value }

    private func applySwitch() {
        startTask?.cancel()
        message = nil
        guard isEnabled, isAvailable else {
            teardown()
            status = .off
            return
        }
        guard server == nil else { return }
        status = .starting
        let limiter = LocalAPIRateLimiter(clock: clock)
        let router = LocalAPIRouter(service: service, tokens: tokenManager, limiter: limiter)
        self.router = router
        let snapshots = ControlSnapshotPublisher(service: service, clock: clock)
        let server = LocalAPIServer(
            router: router, snapshots: snapshots, snapshot: { [service] in service.snapshot },
            clock: clock, configuration: configuration)
        self.server = server
        startTask = Task { [weak self] in
            do {
                try await server.start()
                guard let self, self.server === server else { server.stop(); return }
                self.status = .running(port: server.port ?? 0)
                self.applyLAN()
            } catch {
                guard let self, self.server === server else { return }
                self.server = nil
                self.router = nil
                self.status = .failed((error as? LocalAPIServer.StartError)?.message ?? error.localizedDescription)
            }
        }
    }

    /// Brings the TLS listener in line with its switch. It runs only while the loopback listener runs.
    private func applyLAN() {
        lanTask?.cancel()
        lanTask = nil
        guard isLANEnabled, isAvailable else {
            stopLAN()
            lanStatus = .off
            return
        }
        guard let server, let router, server.isRunning else {
            lanStatus = isLANEnabled ? .waitingForLocalAPI : .off
            return
        }
        guard !server.isLANRunning else { return }
        lanStatus = .starting
        let material: LocalAPICertificateMaterial
        let identity: sec_identity_t
        switch certificates.material() {
        case .failure(let failure):
            lanStatus = .failed(failure.message)
            return
        case .success(let made):
            material = made
            switch certificates.identity(for: made) {
            case .failure(let failure):
                lanStatus = .failed(failure.message)
                return
            case .success(let made): identity = made
            }
        }
        let pairing = LocalAPIPairing(tokens: tokenManager, clock: clock)
        pairing.onPaired = { [weak self] in self?.tokens = self?.tokenManager.records ?? [] }
        pairing.onChange = { [weak self] in self?.pairingOffer = self?.pairing?.offer }
        lanTask = Task { [weak self] in
            do {
                try await server.startLAN(identity: identity)
                guard let self, self.server === server, self.isLANEnabled else { server.stopLAN(); return }
                self.material = material
                self.fingerprint = material.fingerprintDisplay
                self.pairing = pairing
                router.pairing = pairing
                self.lanStatus = .running(port: server.lanPort ?? 0)
            } catch {
                guard let self, self.server === server else { return }
                self.lanStatus = .failed((error as? LocalAPIServer.StartError)?.message ?? error.localizedDescription)
            }
        }
    }

    private func stopLAN() {
        router?.pairing = nil
        pairing?.cancel()
        pairing = nil
        pairingOffer = nil
        server?.stopLAN()
    }

    private func teardown() {
        lanTask?.cancel()
        lanTask = nil
        router?.pairing = nil
        pairing?.cancel()
        pairing = nil
        pairingOffer = nil
        server?.stop()
        server = nil
        router = nil
        if isLANEnabled { lanStatus = .waitingForLocalAPI } else { lanStatus = .off }
    }

    /// Quit: stop listening and close every socket.
    func shutdown() {
        startTask?.cancel()
        teardown()
        status = .off
    }

    // MARK: Tokens

    func createToken(name: String) {
        message = nil
        switch tokenManager.create(name: name) {
        case .success(let made):
            tokens = tokenManager.records
            newToken = (made.record.name, made.token)
        case .failure(let error):
            message = error.message
        }
    }

    func revoke(_ id: UUID) {
        guard tokenManager.revoke(id) else {
            message = "The token could not be revoked."
            return
        }
        tokens = tokenManager.records
        server?.disconnect(tokenID: id)
    }

    func dismissNewToken() { newToken = nil }

    func copyNewToken() {
        guard let newToken else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(newToken.text, forType: .string)
    }
}
