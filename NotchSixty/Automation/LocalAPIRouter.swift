import Foundation

// E16 S4 (behind `e16.local-api`): maps an authenticated request to a `ControlCommand` and hands it to `ControlService`,
// the one command path. The router has no way to arm a treatment or choose an output: it can only build `ControlCommand`
// values, and `ControlCommand` has no such case. Order of checks: browser origin, token, rate limit, version, route.

@MainActor
final class LocalAPIRouter {
    enum Outcome: Equatable {
        case response(LocalAPIResponse)
        /// The client asked for the event stream and passed every check; the server completes the handshake.
        case upgradeToEvents(clientKey: String, tokenID: UUID)
    }

    private let service: ControlService
    private let tokens: LocalAPITokenManager
    private let limiter: LocalAPIRateLimiter
    /// Set while the LAN switch is on (E16 S5); pairing is answered only on the TLS listener.
    var pairing: LocalAPIPairing?

    init(service: ControlService, tokens: LocalAPITokenManager, limiter: LocalAPIRateLimiter) {
        self.service = service
        self.tokens = tokens
        self.limiter = limiter
    }

    /// Authenticates a request; the token's id keys the rate limit and, for events, the connection.
    func handle(_ request: LocalAPIRequest, secure: Bool = false) async -> Outcome {
        if request.headers["origin"] != nil {
            return .response(.error(403, code: "browser_origin", message: "Requests from web pages are not accepted."))
        }
        if request.path == "/v1/pair", secure, let pairing {
            return pair(request, pairing)
        }
        guard let token = request.bearerToken, let record = tokens.record(for: token) else {
            return .response(.error(
                401, code: "unauthorized", message: "A valid bearer token is required.",
                headers: ["WWW-Authenticate": "Bearer"]))
        }
        let limit = limiter.allow(record.id)
        guard limit.allowed else {
            let seconds = max(1, Int(limit.retryAfter.rounded(.up)))
            return .response(.error(
                429, code: "rate_limited", message: "Too many requests; at most 20 a second per token.",
                headers: ["Retry-After": String(seconds)]))
        }
        guard request.path.hasPrefix("/v1/") else {
            let isVersioned = request.path.range(of: #"^/v[0-9]+/"#, options: .regularExpression) != nil
            return .response(.error(
                404, code: isVersioned ? "unknown_version" : "not_found",
                message: isVersioned ? "Only /v1/ is available." : "No such path."))
        }
        let route = String(request.path.dropFirst(4))
        return await dispatch(route, request, tokenID: record.id)
    }

    private func dispatch(_ route: String, _ request: LocalAPIRequest, tokenID: UUID) async -> Outcome {
        switch route {
        case "status":
            return get(request) { .done(state: service.snapshot) }
        case "systems":
            return get(request) {
                let selected = service.snapshot.system?.id.uuidString
                return .fields([
                    "systems": service.systems.map {
                        var entry: [String: Any] = ["id": $0.id.uuidString, "name": $0.name]
                        if let uid = $0.outputUID { entry["outputUID"] = uid }
                        return entry
                    },
                    "selected": selected.map { $0 as Any } ?? NSNull()
                ])
            }
        case "presets":
            return get(request) {
                .fields([
                    "presets": service.presets.map { ["id": $0.id.uuidString, "name": $0.name] },
                    "selected": (service.snapshot.preset?.id.uuidString).map { $0 as Any } ?? NSNull()
                ])
            }
        case "events":
            guard request.method == "GET" else { return methodNotAllowed("GET") }
            guard request.isWebSocketUpgrade, request.headers["sec-websocket-version"] == "13",
                  let key = request.headers["sec-websocket-key"], !key.isEmpty
            else {
                return .response(.error(400, code: "websocket_required", message: "This path is a websocket event stream."))
            }
            return .upgradeToEvents(clientKey: key, tokenID: tokenID)
        case "processing": return await post(request) { try Self.flag($0, "on").map(ControlCommand.setProcessing) }
        case "bypass": return await post(request) { try Self.flag($0, "on").map(ControlCommand.setBypass) }
        case "room-correction": return await post(request) { try Self.flag($0, "on").map(ControlCommand.setRoomCorrection) }
        case "mute":
            return await post(request) { body in
                if body["toggle"] != nil {
                    guard try Self.flag(body, "toggle") == true else { throw LocalAPIBadBody("toggle must be true.") }
                    return .toggleMute
                }
                return try Self.flag(body, "muted").map(ControlCommand.setMuted)
            }
        case "volume":
            return await post(request) { body in
                if body["step"] != nil { return .stepVolume(try Self.number(body, "step")) }
                return .setVolume(try Self.number(body, "level"))
            }
        case "system": return await post(request) { .selectSystem(try Self.identifier($0)) }
        case "preset": return await post(request) { .selectPreset(try Self.identifier($0)) }
        default:
            return .response(.error(404, code: "not_found", message: "No such path."))
        }
    }

    // MARK: Helpers

    private enum Reply {
        case done(state: ControlStateSnapshot)
        case fields([String: Any])
    }

    private func get(_ request: LocalAPIRequest, _ build: () -> Reply) -> Outcome {
        guard request.method == "GET" else { return methodNotAllowed("GET") }
        switch build() {
        case .done(let state): return .response(.json(200, ["state": Self.object(state)]))
        case .fields(let fields): return .response(.json(200, fields))
        }
    }

    private func post(
        _ request: LocalAPIRequest, _ command: ([String: Any]) throws -> ControlCommand?
    ) async -> Outcome {
        guard request.method == "POST" else { return methodNotAllowed("POST") }
        let body: [String: Any]
        if request.body.isEmpty {
            body = [:]
        } else if let parsed = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] {
            body = parsed
        } else {
            return .response(.error(400, code: "bad_body", message: "The body must be a JSON object."))
        }
        let built: ControlCommand
        do {
            guard let value = try command(body) else {
                return .response(.error(400, code: "bad_body", message: "A required field is missing."))
            }
            built = value
        } catch let error as LocalAPIBadBody {
            return .response(.error(400, code: "bad_body", message: error.message))
        } catch {
            return .response(.error(400, code: "bad_body", message: "The body could not be read."))
        }
        switch await service.perform(built) {
        case .done, .status:
            return .response(.json(200, ["ok": true, "state": Self.object(service.snapshot)]))
        case .superseded:
            return .response(.json(200, ["ok": true, "superseded": true, "state": Self.object(service.snapshot)]))
        case .refused(let reason):
            if reason == ControlRefusal.notAvailable {
                return .response(.error(503, code: "not_available", message: reason))
            }
            return .response(.error(409, code: "refused", message: reason))
        }
    }

    /// The one request that needs no token: a code from the pairing screen for a new token. Only on the TLS listener.
    private func pair(_ request: LocalAPIRequest, _ pairing: LocalAPIPairing) -> Outcome {
        guard request.method == "POST" else { return methodNotAllowed("POST") }
        guard let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
              let code = body["code"] as? String
        else {
            return .response(.error(400, code: "bad_body", message: "Send {\"code\": \"123456\", \"name\": \"My phone\"}."))
        }
        let name = (body["name"] as? String) ?? ""
        switch pairing.redeem(code: code, name: name) {
        case .success(let made):
            return .response(.json(200, ["ok": true, "token": made.token, "name": made.record.name]))
        case .failure(let failure):
            let status: Int
            let errorCode: String
            switch failure {
            case .noCode: (status, errorCode) = (403, "pairing_unavailable")
            case .expired: (status, errorCode) = (403, "pairing_expired")
            case .locked: (status, errorCode) = (429, "pairing_locked")
            case .wrongCode: (status, errorCode) = (403, "pairing_code_wrong")
            case .token: (status, errorCode) = (409, "pairing_failed")
            }
            return .response(.error(status, code: errorCode, message: failure.message))
        }
    }

    private func methodNotAllowed(_ allowed: String) -> Outcome {
        .response(.error(405, code: "method_not_allowed", message: "Use \(allowed) here.", headers: ["Allow": allowed]))
    }

    struct LocalAPIBadBody: Error { var message: String; init(_ message: String) { self.message = message } }

    private static func flag(_ body: [String: Any], _ key: String) throws -> Bool? {
        guard let value = body[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw LocalAPIBadBody("\(key) must be true or false.")
        }
        return number.boolValue
    }

    private static func number(_ body: [String: Any], _ key: String) throws -> Double {
        guard let number = body[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw LocalAPIBadBody("\(key) must be a number.")
        }
        return number.doubleValue
    }

    private static func identifier(_ body: [String: Any]) throws -> UUID {
        guard let text = body["id"] as? String, let id = UUID(uuidString: text) else {
            throw LocalAPIBadBody("id must be a UUID string.")
        }
        return id
    }

    /// The snapshot as plain JSON values, so the same encoding feeds responses and events.
    nonisolated static func object(_ snapshot: ControlStateSnapshot) -> Any {
        guard let data = try? JSONEncoder().encode(snapshot),
              let object = try? JSONSerialization.jsonObject(with: data)
        else { return [String: Any]() }
        return object
    }
}
