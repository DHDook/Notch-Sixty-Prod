import CryptoKit
import Foundation
import Security

// E16 S4 (behind `e16.local-api`): API tokens. A token is 256 random bits, shown once when it is made. Only its SHA-256
// hash is stored (Keychain, behind `LocalAPITokenStore`), with a name the user chose, so a token can be revoked but never
// read back. Nothing here is on the audio path.

struct LocalAPITokenRecord: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// Lower-case hex SHA-256 of the token text.
    var hash: String
    var createdAt: Date
}

protocol LocalAPITokenStore: AnyObject {
    func load() -> [LocalAPITokenRecord]
    func save(_ records: [LocalAPITokenRecord]) -> Bool
}

final class InMemoryLocalAPITokenStore: LocalAPITokenStore {
    private(set) var records: [LocalAPITokenRecord] = []
    var failSaves = false
    func load() -> [LocalAPITokenRecord] { records }
    func save(_ records: [LocalAPITokenRecord]) -> Bool {
        guard !failSaves else { return false }
        self.records = records
        return true
    }
}

/// The app's Keychain: one generic-password item holding the JSON list of records (hashes only).
final class KeychainLocalAPITokenStore: LocalAPITokenStore {
    private let service: String
    private let account = "local-api-tokens"

    init(service: String = "com.notchsixty.local-api") { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func load() -> [LocalAPITokenRecord] {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([LocalAPITokenRecord].self, from: data)) ?? []
    }

    func save(_ records: [LocalAPITokenRecord]) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(records) else { return false }
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

@MainActor
final class LocalAPITokenManager {
    static let prefix = "n60_"
    static let maxTokens = 16

    private let store: LocalAPITokenStore
    private let randomBytes: () -> [UInt8]
    private let clock: ControlClock
    private(set) var records: [LocalAPITokenRecord]

    init(
        store: LocalAPITokenStore,
        clock: ControlClock = SystemControlClock(),
        randomBytes: @escaping () -> [UInt8] = LocalAPITokenManager.secureRandom
    ) {
        self.store = store
        self.clock = clock
        self.randomBytes = randomBytes
        self.records = store.load()
    }

    nonisolated static func secureRandom() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return status == errSecSuccess ? bytes : []
    }

    nonisolated static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    enum CreateError: Error, Equatable {
        case emptyName, tooMany, randomnessUnavailable, storeFailed
        var message: String {
            switch self {
            case .emptyName: return "Give the token a name."
            case .tooMany: return "Revoke a token before making another."
            case .randomnessUnavailable: return "The system could not make a random token."
            case .storeFailed: return "The token could not be saved to the Keychain."
            }
        }
    }

    /// Makes a token. The returned text is the only time it exists in readable form.
    func create(name: String) -> Result<(record: LocalAPITokenRecord, token: String), CreateError> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyName) }
        guard records.count < Self.maxTokens else { return .failure(.tooMany) }
        let bytes = randomBytes()
        guard bytes.count == 32 else { return .failure(.randomnessUnavailable) }
        let encoded = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = Self.prefix + encoded
        let record = LocalAPITokenRecord(
            id: UUID(), name: String(trimmed.prefix(60)), hash: Self.hash(token), createdAt: clock.now)
        guard store.save(records + [record]) else { return .failure(.storeFailed) }
        records.append(record)
        return .success((record, token))
    }

    @discardableResult
    func revoke(_ id: UUID) -> Bool {
        guard records.contains(where: { $0.id == id }) else { return false }
        let remaining = records.filter { $0.id != id }
        guard store.save(remaining) else { return false }
        records = remaining
        return true
    }

    /// The record a token belongs to, compared by hash in constant time.
    func record(for token: String) -> LocalAPITokenRecord? {
        let digest = Self.hash(token)
        var match: LocalAPITokenRecord?
        for record in records where Self.constantTimeEqual(record.hash, digest) { match = record }
        return match
    }

    nonisolated static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<a.count { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}

/// At most `limit` requests in any `window` seconds per key (design note 8: 20 a second per token).
@MainActor
final class LocalAPIRateLimiter {
    private let limit: Int
    private let window: TimeInterval
    private let clock: ControlClock
    private var hits: [UUID: [Date]] = [:]

    init(limit: Int = 20, window: TimeInterval = 1, clock: ControlClock = SystemControlClock()) {
        self.limit = limit
        self.window = window
        self.clock = clock
    }

    /// Records a request; false when the key is over its limit. `retryAfter` is how long until one slot frees.
    func allow(_ key: UUID) -> (allowed: Bool, retryAfter: TimeInterval) {
        let now = clock.now
        var recent = (hits[key] ?? []).filter { now.timeIntervalSince($0) < window }
        guard recent.count < limit else {
            hits[key] = recent
            let oldest = recent.first ?? now
            return (false, max(0.05, window - now.timeIntervalSince(oldest)))
        }
        recent.append(now)
        hits[key] = recent
        return (true, 0)
    }

    func forget(_ key: UUID) { hits[key] = nil }
}
