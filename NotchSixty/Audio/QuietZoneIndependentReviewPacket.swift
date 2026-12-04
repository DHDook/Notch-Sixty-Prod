import Foundation

/// Review acknowledgments are untrusted external assertions. Matching two
/// people to a digest does NOT cryptographically verify the instrument.
enum QuietZoneExternalReviewRole: String, CaseIterable, Sendable {
    case acoustics, electricalSafety
}

enum QuietZoneExternalReviewDecision: String, Sendable {
    case recommendFurtherHardwareReview, rejectEvidence
}

struct QuietZoneExternalReviewAcknowledgment: Sendable {
    let role: QuietZoneExternalReviewRole
    let reviewerID: String
    let evidenceSHA256Hex: String
    let reviewedAt: Date
    let decision: QuietZoneExternalReviewDecision
    let notes: String
}

struct QuietZoneExternalReviewPacket: Sendable {
    let evidenceSHA256Hex: String
    let reviews: [QuietZoneExternalReviewAcknowledgment]
    let numericalAcceptance: Bool
    let independentRolesAcknowledged: Bool
    /// No key material, trusted instrument enrollment, or signatures exist.
    let reviewerIdentityCryptographicallyVerified: Bool = false
    let instrumentEvidenceIndependentlyAuthenticated: Bool = false
    let physicalAttenuationVerified: Bool = false
    let emergencyMuteHardwareVerified: Bool = false
    let liveANCQualified: Bool = false
    let outputConnected: Bool = false

    var reviewText: String {
        "Review packet: two distinct claimed reviewers / digest " +
        evidenceSHA256Hex + " — numerical review ONLY; physical ANC unverified"
    }
}
