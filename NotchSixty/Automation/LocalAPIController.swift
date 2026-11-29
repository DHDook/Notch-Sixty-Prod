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

    static let enabledKey = "localAPIEnabled"

    @Published private(set) var status: Status = .off
    @Published private(set) var tokens: [LocalAPITokenRecord]
    /// The token text, shown once after it is made.
    @Published private(set) var newToken: (name: String, text: String)?
    @Published private(set) var message: String?
    @Published private(set) var isEnabled: Bool

    private let service: ControlService
    private let tokenManager: LocalAPITokenManager
    private let defaults: UserDefaults
    private let flags: @MainActor () -> FeatureFlags
    private let configuration: LocalAPIServer.Configuration
    private let clock: ControlClock
    private let terminationName: Notification.Name
    private var server: LocalAPIServer?
    private var startTask: Task<Void, Never>?
    private var terminateObserver: AnyCancellable?

    init(
        service: ControlService,
        store: LocalAPITokenStore = KeychainLocalAPITokenStore(),
        defaults: UserDefaults = .standard,
        flags: @escaping @MainActor () -> FeatureFlags = { FeatureFlags() },
        configuration: LocalAPIServer.Configuration = .init(),
        clock: ControlClock = SystemControlClock(),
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
    }

    var isAvailable: Bool { flags().isEnabled(.localAPI) }
    var boundPort: UInt16? { server?.port }
    var webSocketCount: Int { server?.webSocketCount ?? 0 }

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
            } catch {
                guard let self, self.server === server else { return }
                self.server = nil
                self.status = .failed((error as? LocalAPIServer.StartError)?.message ?? error.localizedDescription)
            }
        }
    }

    private func teardown() {
        server?.stop()
        server = nil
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
