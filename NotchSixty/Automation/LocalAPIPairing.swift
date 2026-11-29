import Foundation
import Security

// E16 S5 (behind `e16.local-api`): pairing a device on the network. The user asks the app for a 6-digit code; it lives 2
// minutes and allows five tries. A client on the TLS listener sends the code to `POST /v1/pair` and gets a token back
// once, and the code is then gone. A fifth wrong try (or the clock) ends the code; the user must ask for a new one. The
// token is made by the same `LocalAPITokenManager` as a hand-made token, so it is listed and revoked the same way.

@MainActor
final class LocalAPIPairing {
    nonisolated static let lifetime: TimeInterval = 120
    nonisolated static let maxTries = 5

    struct Offer: Equatable {
        var code: String
        var expiresAt: Date
    }

    enum Failure: Error, Equatable {
        case noCode
        case expired
        case locked
        case wrongCode(triesLeft: Int)
        case token(LocalAPITokenManager.CreateError)

        var message: String {
            switch self {
            case .noCode: return "No pairing code is showing. Ask for a new code in Notch Sixty."
            case .expired: return "The pairing code has expired. Ask for a new code in Notch Sixty."
            case .locked: return "Too many wrong tries. Ask for a new code in Notch Sixty."
            case .wrongCode(let left): return "That code is not right. \(left) tries left."
            case .token(let error): return error.message
            }
        }
    }

    private let tokens: LocalAPITokenManager
    private let clock: ControlClock
    private let randomValue: () -> UInt32
    private(set) var offer: Offer?
    private var tries = 0
    /// Called after a token is issued (the settings list refreshes).
    var onPaired: (() -> Void)?
    /// Called whenever the offer appears or goes away (new code, used, locked, cancelled).
    var onChange: (() -> Void)?

    init(
        tokens: LocalAPITokenManager, clock: ControlClock = SystemControlClock(),
        randomValue: @escaping () -> UInt32 = LocalAPIPairing.secureRandom
    ) {
        self.tokens = tokens
        self.clock = clock
        self.randomValue = randomValue
    }

    nonisolated static func secureRandom() -> UInt32 {
        var value: UInt32 = 0
        let status = withUnsafeMutableBytes(of: &value) { SecRandomCopyBytes(kSecRandomDefault, 4, $0.baseAddress!) }
        return status == errSecSuccess ? value : UInt32.random(in: 0...UInt32.max)
    }

    /// The current offer, or nil once it has expired.
    var activeOffer: Offer? {
        guard let offer, clock.now < offer.expiresAt else { return nil }
        return offer
    }

    @discardableResult
    func newCode() -> Offer {
        // Reject the top sliver so every digit string is equally likely.
        let limit = UInt32.max - (UInt32.max % 1_000_000)
        var value = randomValue()
        var attempts = 0
        while value >= limit && attempts < 8 {
            value = randomValue()
            attempts += 1
        }
        let made = Offer(
            code: String(format: "%06d", Int(value % 1_000_000)),
            expiresAt: clock.now.addingTimeInterval(Self.lifetime))
        offer = made
        tries = 0
        onChange?()
        return made
    }

    func cancel() {
        let hadOffer = offer != nil
        offer = nil
        tries = 0
        if hadOffer { onChange?() }
    }

    func redeem(code: String, name: String) -> Result<(record: LocalAPITokenRecord, token: String), Failure> {
        guard let current = offer else { return .failure(.noCode) }
        guard clock.now < current.expiresAt else {
            cancel()
            return .failure(.expired)
        }
        guard LocalAPITokenManager.constantTimeEqual(code.trimmingCharacters(in: .whitespaces), current.code) else {
            tries += 1
            if tries >= Self.maxTries {
                cancel()
                return .failure(.locked)
            }
            return .failure(.wrongCode(triesLeft: Self.maxTries - tries))
        }
        switch tokens.create(name: name.isEmpty ? "Paired device" : name) {
        case .success(let made):
            cancel()
            onPaired?()
            return .success(made)
        case .failure(let error):
            return .failure(.token(error))
        }
    }
}
