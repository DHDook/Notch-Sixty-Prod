import Foundation

/// E19 S12c-ui-b (D14): a self-qualified permit survives a restart as a record, never as a switch. The record holds the
/// fingerprint the permit bound and the digest of the evidence behind it. It has no time expiry. On load it is re-validated: the
/// same self-qualification criteria must pass on the current evidence and the current fingerprint (taps, sources, tau, output,
/// chain, trims, evidence digest, engine binding) must equal the record, or the record is dropped. A restored permit only makes
/// Arm available; arming stays the user's action through `LiveTreatmentArm` and every gate, and the arm is never persisted.
struct MIMOTreatmentPersistedPermit: Codable, Equatable, Sendable {
    var fingerprint: String
    var evidenceDigest: String
    var issuedAt: Date
}

@MainActor
protocol MIMOTreatmentPermitStoring: AnyObject {
    func load() -> MIMOTreatmentPersistedPermit?
    func save(_ record: MIMOTreatmentPersistedPermit)
    func clear()
}

/// The production store: one JSON value in the app's preferences (inside the sandbox container).
@MainActor
final class UserDefaultsMIMOTreatmentPermitStore: MIMOTreatmentPermitStoring {
    static let key = "mimoTreatment.selfQualifiedPermit"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = ProductProcessEnvironment.preferences) { self.defaults = defaults }

    func load() -> MIMOTreatmentPersistedPermit? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(MIMOTreatmentPersistedPermit.self, from: data)
    }

    func save(_ record: MIMOTreatmentPersistedPermit) {
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: Self.key) }
    }

    func clear() { defaults.removeObject(forKey: Self.key) }
}

enum MIMOTreatmentPermitRestore: Equatable {
    case restored
    case dropped(String)
}

extension MIMOGraphTreatment {
    /// The record of a held self-qualified permit, for the store; nil for any other basis.
    func persistedRecord() -> MIMOTreatmentPersistedPermit? {
        guard let permit, permit.basis == .selfQualification, let issuedAt = permit.issuedAt else { return nil }
        return MIMOTreatmentPersistedPermit(
            fingerprint: permit.fingerprint, evidenceDigest: selfQualificationEvidenceDigest, issuedAt: issuedAt)
    }

    /// Re-validates a stored record against the current design and evidence (D14) and, only if everything still holds, holds the
    /// permit again. The probe result is not needed: the fingerprint binds the evidence digest and the engine binding the permit
    /// was issued on, and a probe is bound to that same fingerprint. Never arms.
    func restorePersistedPermit(
        _ record: MIMOTreatmentPersistedPermit, context: Context, videoLatency: MIMOVideoLatencyInput,
        evidence: MIMOTreatmentSelfQualificationEvidence?, registry: MIMOTreatmentQualificationRegistry = .production
    ) -> MIMOTreatmentPermitRestore {
        guard flags.isEnabled(.selfQualification) else { return .dropped("Self-qualification is switched off.") }
        switch videoLatency {
        case .unknown: return .dropped(MIMOTreatmentPermitRefusal.videoLatencyInputNotWired.reason)
        case .known(let mode): if mode || context.videoLatencyMode { return .dropped(MIMOTreatmentPermitRefusal.videoLatencyMode.reason) }
        }
        guard let stage, let evidence else { return .dropped("The saved approval was for a design that is not staged.") }
        let failures = MIMOTreatmentSelfQualification.evaluate(evidence, decimation: stage.filters.decimation, registry: registry)
        guard failures.isEmpty else { return .dropped(failures.map(\.reason).joined(separator: " ")) }
        let previous = selfQualificationEvidenceDigest
        selfQualificationEvidenceDigest = evidence.bindingDigest
        guard record.evidenceDigest == evidence.bindingDigest,
              record.fingerprint == currentFingerprint(stage, context, selfQualified: true) else {
            selfQualificationEvidenceDigest = previous
            return .dropped("The saved approval no longer matches this setup (design, seats, measurements, output or chain changed).")
        }
        setPermit(Permit(fingerprint: record.fingerprint, issuedAt: record.issuedAt, basis: .selfQualification))
        return .restored
    }
}
