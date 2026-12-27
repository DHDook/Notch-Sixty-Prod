import Combine
import Foundation
import Network

// E16 S4 (behind `e16.local-api`): the socket layer of the local API. Network.framework only, no dependency. Two
// listeners (127.0.0.1 and ::1), loopback only; every accepted connection is also checked to come from a loopback
// address. HTTP requests go through `LocalAPIRouter`; `GET /v1/events` upgrades to a websocket that carries one state
// event per coalesced change (at most 10 a second). The websocket framing is in-house (`LocalAPIWebSocket`) because
// Network.framework's websocket protocol cannot share a listener with plain HTTP. Everything runs on the main queue;
// nothing here touches the audio path.

/// The open connections by an identifier that is never reused. An identifier taken from the object's address could be
/// handed to a newer connection, which the older one's late `.cancelled` callback would then remove.
nonisolated struct LocalAPIConnectionRegistry<Member> {
    private(set) var members: [UInt64: Member] = [:]
    private var issued: UInt64 = 0

    mutating func add(_ member: Member) -> UInt64 {
        issued += 1
        members[issued] = member
        return issued
    }

    mutating func remove(_ id: UInt64) { members[id] = nil }
    mutating func removeAll() { members.removeAll() }
}

@MainActor
final class LocalAPIServer {
    nonisolated struct Configuration: Equatable {
        /// 0 picks a free port (tests); the app uses `defaultPort`.
        var port: UInt16 = LocalAPIServer.defaultPort
        var maxWebSocketClients = 4
        var maxConnections = 32
        /// A socket with no bytes from the client for this long is closed.
        var idleTimeout: TimeInterval = 300
        /// The TLS listener for "Allow devices on this network" (E16 S5). 0 picks a free port (tests).
        var lanPort: UInt16 = LocalAPIServer.defaultLANPort
        /// Off in tests so they do not advertise on the network.
        var advertiseBonjour = true
    }

    nonisolated static let defaultPort: UInt16 = 47_600
    nonisolated static let defaultLANPort: UInt16 = 47_601
    nonisolated static let bonjourType = "_notchsixty._tcp"

    enum StartError: Error, Equatable {
        case listenerFailed(String)
        var message: String {
            switch self {
            case .listenerFailed(let reason): return "The local API could not start: \(reason)"
            }
        }
    }

    /// A lock-protected flag so a Sendable state handler can resume its continuation only once.
    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return done }
        func finish() { lock.lock(); done = true; lock.unlock() }
    }

    /// Touched only on the main queue (every NWConnection and listener runs there), so crossing closures is safe.
    private final class Connection: @unchecked Sendable {
        let nw: NWConnection
        var buffer = Data()
        var isWebSocket = false
        var lastActivity: Date
        var closing = false
        var tokenID: UUID?
        /// Its key in the registry.
        var id: UInt64 = 0
        /// True when the connection came in on the TLS listener (every request on it is encrypted).
        let lan: Bool
        init(_ nw: NWConnection, now: Date, lan: Bool) { self.nw = nw; self.lastActivity = now; self.lan = lan }
    }

    private let router: LocalAPIRouter
    private let snapshots: ControlSnapshotPublisher
    private let snapshotProvider: @MainActor () -> ControlStateSnapshot
    private let clock: ControlClock
    private let configuration: Configuration
    private var listeners: [NWListener] = []
    private var lanListener: NWListener?
    private(set) var lanPort: UInt16?
    var isLANRunning: Bool { lanListener != nil }
    private var connections = LocalAPIConnectionRegistry<Connection>()
    private var cancellables = Set<AnyCancellable>()
    private var pollTask: Task<Void, Never>?
    private var sweepTask: Task<Void, Never>?
    private(set) var port: UInt16?
    private(set) var isRunning = false

    var connectionCount: Int { connections.members.count }
    var lanConnectionCount: Int { connections.members.values.filter { $0.lan }.count }
    var webSocketCount: Int { connections.members.values.filter { $0.isWebSocket && !$0.closing }.count }

    init(
        router: LocalAPIRouter,
        snapshots: ControlSnapshotPublisher,
        snapshot: @escaping @MainActor () -> ControlStateSnapshot,
        clock: ControlClock = SystemControlClock(),
        configuration: Configuration = Configuration()
    ) {
        self.router = router
        self.snapshots = snapshots
        self.snapshotProvider = snapshot
        self.clock = clock
        self.configuration = configuration
    }

    // MARK: Binding

    enum Family { case ipv4, ipv6 }

    /// Parameters for one loopback listener. The host is the loopback address, never a wildcard.
    nonisolated static func listenerParameters(_ family: Family) -> NWParameters {
        let parameters = NWParameters.tcp
        let host: NWEndpoint.Host = family == .ipv4 ? .ipv4(.loopback) : .ipv6(.loopback)
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
        parameters.requiredInterfaceType = .loopback
        return parameters
    }

    /// Parameters for the LAN listener: TLS 1.2 or later with the app's own certificate, all interfaces. Plain TCP never
    /// gets past the handshake, so plain HTTP is refused.
    nonisolated static func lanListenerParameters(identity: sec_identity_t) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }

    nonisolated static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback
        default: return false
        }
    }

    func start() async throws {
        guard !isRunning else { return }
        let nwPort = NWEndpoint.Port(rawValue: configuration.port) ?? .any
        var started: [NWListener] = []
        do {
            let first = try NWListener(using: Self.listenerParameters(.ipv4), on: nwPort)
            let bound = try await ready(first, lan: false)
            started.append(first)
            port = bound
            // The IPv6 loopback listener shares the port; if the machine has no ::1, IPv4 alone is fine.
            if let second = try? NWListener(
                using: Self.listenerParameters(.ipv6), on: NWEndpoint.Port(rawValue: bound) ?? .any),
               (try? await ready(second, lan: false)) != nil {
                started.append(second)
            }
        } catch {
            for listener in started { listener.cancel() }
            port = nil
            throw (error as? StartError) ?? StartError.listenerFailed(error.localizedDescription)
        }
        listeners = started
        isRunning = true
        snapshots.publisher
            .sink { [weak self] snapshot in self?.broadcast(snapshot) }
            .store(in: &cancellables)
        sweepTask = Task { [weak self] in
            let interval = max(0.05, min(30, (self?.configuration.idleTimeout ?? 300) / 2))
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                self?.sweepIdle()
            }
        }
    }

    /// Starts the TLS listener on every interface and, unless switched off, advertises it over Bonjour. Needs `start()` first.
    func startLAN(identity: sec_identity_t) async throws {
        guard isRunning, lanListener == nil else { return }
        let nwPort = NWEndpoint.Port(rawValue: configuration.lanPort) ?? .any
        do {
            let listener = try NWListener(using: Self.lanListenerParameters(identity: identity), on: nwPort)
            if configuration.advertiseBonjour {
                listener.service = NWListener.Service(type: Self.bonjourType)
            }
            lanPort = try await ready(listener, lan: true)
            lanListener = listener
        } catch {
            lanPort = nil
            throw (error as? StartError) ?? StartError.listenerFailed(error.localizedDescription)
        }
    }

    /// Stops the TLS listener and drops every LAN client; the loopback listeners keep running.
    func stopLAN() {
        lanListener?.cancel()
        lanListener = nil
        lanPort = nil
        for connection in connections.members.values where connection.lan { drop(connection) }
        updatePolling()
    }

    private func drop(_ connection: Connection) {
        if connection.isWebSocket {
            close(connection, after: LocalAPIWebSocket.encode(.close, LocalAPIWebSocket.closePayload(1001)))
        } else {
            close(connection)
        }
    }

    private func ready(_ listener: NWListener, lan: Bool) async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection, lan: lan) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                guard !once.isFinished else { return }
                switch state {
                case .ready:
                    once.finish()
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    once.finish()
                    continuation.resume(throwing: StartError.listenerFailed(error.localizedDescription))
                case .cancelled:
                    once.finish()
                    continuation.resume(throwing: StartError.listenerFailed("canceled"))
                case .waiting(let error):
                    // A loopback listener that cannot start now (no ::1, no path) is not going to start later.
                    once.finish()
                    listener.cancel()
                    continuation.resume(throwing: StartError.listenerFailed(error.localizedDescription))
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    func stop() {
        guard isRunning || !listeners.isEmpty else { return }
        isRunning = false
        for listener in listeners { listener.cancel() }
        listeners = []
        lanListener?.cancel()
        lanListener = nil
        lanPort = nil
        cancellables.removeAll()
        pollTask?.cancel()
        pollTask = nil
        sweepTask?.cancel()
        sweepTask = nil
        for connection in connections.members.values {
            if connection.isWebSocket {
                connection.nw.send(
                    content: LocalAPIWebSocket.encode(.close, LocalAPIWebSocket.closePayload(1001)),
                    completion: .contentProcessed { _ in connection.nw.cancel() })
            } else {
                connection.nw.cancel()
            }
        }
        connections.removeAll()
        port = nil
    }

    // MARK: Connections

    private func accept(_ nw: NWConnection, lan: Bool) {
        guard isRunning, lan || Self.isLoopback(nw.endpoint), connections.members.count < configuration.maxConnections else {
            nw.cancel()
            return
        }
        let connection = Connection(nw, now: clock.now, lan: lan)
        let id = connections.add(connection)
        connection.id = id
        nw.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled:
                    self?.connections.remove(id)
                    self?.updatePolling()
                default: break
                }
            }
        }
        nw.start(queue: .main)
        receive(connection)
    }

    private func receive(_ connection: Connection) {
        connection.nw.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak connection] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, let connection, !connection.closing else { return }
                if let data, !data.isEmpty {
                    connection.lastActivity = self.clock.now
                    connection.buffer.append(data)
                    Task { @MainActor [weak self, weak connection] in
                        guard let self, let connection else { return }
                        await self.drain(connection)
                        if !connection.closing { self.receive(connection) }
                    }
                } else if complete || error != nil {
                    self.close(connection)
                } else {
                    self.receive(connection)
                }
            }
        }
    }

    private func drain(_ connection: Connection) async {
        if connection.isWebSocket {
            drainWebSocket(connection)
            return
        }
        while !connection.closing, !connection.isWebSocket {
            switch LocalAPIHTTPParser.parse(connection.buffer) {
            case .needMore:
                return
            case .failure(let error):
                let response = LocalAPIResponse.error(error.status, code: "bad_request", message: error.message)
                send(response, on: connection, keepAlive: false)
                return
            case .request(let request, let consumed):
                connection.buffer.removeSubrange(connection.buffer.startIndex..<connection.buffer.startIndex + consumed)
                let outcome = await router.handle(request, secure: connection.lan)
                guard !connection.closing else { return }
                switch outcome {
                case .response(let response):
                    send(response, on: connection, keepAlive: !request.wantsClose && response.status < 400)
                case .upgradeToEvents(let key, let tokenID):
                    guard webSocketCount < configuration.maxWebSocketClients else {
                        send(
                            .error(503, code: "too_many_clients", message: "At most \(configuration.maxWebSocketClients) event clients."),
                            on: connection, keepAlive: false)
                        return
                    }
                    connection.isWebSocket = true
                    connection.tokenID = tokenID
                    connection.nw.send(
                        content: LocalAPIWebSocket.handshakeResponse(clientKey: key).serialized(keepAlive: true),
                        completion: .contentProcessed { _ in })
                    sendEvent(snapshotProvider(), to: connection)
                    updatePolling()
                    drainWebSocket(connection)
                }
            }
        }
    }

    private func send(_ response: LocalAPIResponse, on connection: Connection, keepAlive: Bool) {
        if keepAlive {
            connection.nw.send(content: response.serialized(keepAlive: true), completion: .contentProcessed { _ in })
        } else {
            close(connection, after: response.serialized(keepAlive: false))
        }
    }

    private func drainWebSocket(_ connection: Connection) {
        while !connection.closing {
            switch LocalAPIWebSocket.decode(connection.buffer) {
            case .needMore:
                return
            case .violation(let code):
                close(connection, after: LocalAPIWebSocket.encode(.close, LocalAPIWebSocket.closePayload(code)))
                return
            case .frame(let frame, let consumed):
                connection.buffer.removeSubrange(connection.buffer.startIndex..<connection.buffer.startIndex + consumed)
                switch frame.opcode {
                case .ping:
                    connection.nw.send(
                        content: LocalAPIWebSocket.encode(.pong, frame.payload), completion: .contentProcessed { _ in })
                case .close:
                    close(connection, after: LocalAPIWebSocket.encode(.close, LocalAPIWebSocket.closePayload(1000)))
                    return
                default:
                    break  // events flow one way; client messages are ignored
                }
            }
        }
    }

    /// Sends the final bytes (if any), then closes the socket.
    private func close(_ connection: Connection, after final: Data? = nil) {
        guard !connection.closing else { return }
        connection.closing = true
        connections.remove(connection.id)
        if let final {
            connection.nw.send(content: final, completion: .contentProcessed { _ in connection.nw.cancel() })
        } else {
            connection.nw.cancel()
        }
        updatePolling()
    }

    /// Closes sockets with no client bytes for `idleTimeout`. Called by the sweep timer; tests call it with a fake clock.
    func sweepIdle() {
        let now = clock.now
        for connection in connections.members.values where now.timeIntervalSince(connection.lastActivity) >= configuration.idleTimeout {
            if connection.isWebSocket {
                close(connection, after: LocalAPIWebSocket.encode(.close, LocalAPIWebSocket.closePayload(1001)))
            } else {
                close(connection)
            }
        }
    }

    /// Closes the event streams that belong to a revoked token.
    func disconnect(tokenID: UUID) {
        for connection in connections.members.values where connection.tokenID == tokenID {
            close(connection, after: LocalAPIWebSocket.encode(.close, LocalAPIWebSocket.closePayload(1008)))
        }
    }

    // MARK: Events

    nonisolated static func eventData(_ snapshot: ControlStateSnapshot) -> Data {
        let object: [String: Any] = ["api": LocalAPIResponse.version, "event": "state", "state": LocalAPIRouter.object(snapshot)]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private func sendEvent(_ snapshot: ControlStateSnapshot, to connection: Connection) {
        connection.nw.send(
            content: LocalAPIWebSocket.encode(.text, Self.eventData(snapshot)), completion: .contentProcessed { _ in })
    }

    private func broadcast(_ snapshot: ControlStateSnapshot) {
        for connection in connections.members.values where connection.isWebSocket && !connection.closing {
            sendEvent(snapshot, to: connection)
        }
    }

    /// One poll of the control state: publishes a coalesced change to every event client. The timer calls it at 10 Hz while
    /// at least one event client is connected, and not at all otherwise (so an idle listener costs nothing).
    func tick() {
        snapshots.stateMayHaveChanged()
        snapshots.flush()
    }

    private func updatePolling() {
        if webSocketCount > 0, pollTask == nil, isRunning {
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    self?.tick()
                }
            }
        } else if webSocketCount == 0 {
            pollTask?.cancel()
            pollTask = nil
        }
    }
}
