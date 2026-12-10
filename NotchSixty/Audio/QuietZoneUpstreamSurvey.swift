import Foundation

/// What the upstream (reference) input channel is. Any input channel with a type label works; there is
/// no driver or special path (E4 S24).
enum QuietZoneReferenceInputKind: String, Codable, CaseIterable, Sendable {
    case microphone
    case contactMicrophone
    case accelerometer

    var label: String {
        switch self {
        case .microphone: return "Microphone"
        case .contactMicrophone: return "Contact microphone"
        case .accelerometer: return "Accelerometer"
        }
    }
}

/// E4 S24: estimates how long the noise takes to reach the seat monitor after it passes the upstream
/// reference. Both channels are low-passed and decimated to about 4 kHz with the same linear-phase FIR (so
/// the filter delay cancels), then cross-correlated. The lead is the lag of the correlation peak, refined
/// by a parabola through the peak and its neighbours. Control plane only: it allocates and is not
/// thread-safe; feed it from the survey queue, never from an audio callback.
final class QuietZoneUpstreamLeadEstimator {
    static let targetRate = 4_000.0
    /// Low-pass edge. Only the 25-150 Hz noise matters; this leaves headroom for the filter skirt.
    static let cutoffHz = 400.0
    static let maximumLagSeconds = 0.3

    let sampleRate: Double
    let decimation: Int
    var decimatedRate: Double { sampleRate / Double(decimation) }
    /// The filter, decimation and correlation all run in `libn60core` (`n60/anc_design.h`); Swift only feeds samples and reads
    /// results (owner rule 9 Dec 2026, E21 S15).
    private let core: QuietZoneDesignCore.LeadHandle
    var reference: [Float] { core.decimated().reference }
    var error: [Float] { core.decimated().error }

    /// nil for a rate the core refuses.
    init?(sampleRate: Double) {
        guard let core = QuietZoneDesignCore.LeadHandle(sampleRate: sampleRate) else { return nil }
        self.sampleRate = sampleRate
        self.core = core
        decimation = core.decimation
    }

    var decimatedCount: Int { core.decimatedCount }
    var decimatedSeconds: Double { Double(decimatedCount) / decimatedRate }

    /// A lost callback: forget the filter history so no output spans the gap.
    func markDiscontinuity() { core.markDiscontinuity() }

    func ingest(reference samples: [Float], error seat: [Float]) {
        precondition(samples.count == seat.count)
        core.ingest(reference: samples, error: seat)
    }

    struct Estimate: Equatable, Sendable {
        /// Seconds the seat monitor hears the noise after the reference does (negative: before).
        var leadSeconds: Double
        /// Normalised correlation at the peak, 0 to 1.
        var peakCorrelation: Double
        /// Half the decimated sample period, an upper bound on the interpolation error.
        var resolutionSeconds: Double
    }

    /// nil when there is too little signal (under 2 s) or no energy.
    func estimate() -> Estimate? { core.estimate() }
}

enum QuietZoneUpstreamVerdict: String, Codable, Equatable, Sendable {
    /// The upstream position gives enough lead and coherence.
    case suitable
    /// The noise reaches the seat monitor too soon after the reference: place it further out.
    case moveFurtherOut
    /// The two signals do not follow each other: the reference is not hearing the same noise.
    case lowCoherence
    /// No usable correlation peak: nothing common was heard.
    case noCommonNoise

    var message: String {
        switch self {
        case .suitable: return "This position gives enough warning. Quiet Zone can use it as a reference."
        case .moveFurtherOut: return "Move the microphone further out: the noise must reach it earlier than the processing and sound path need."
        case .lowCoherence: return "The microphones hear different noise. Place the reference where the noise to cancel passes first (doorway, party wall, window or duct)."
        case .noCommonNoise: return "No noise common to both microphones was found. Measure while the noise to cancel is present."
        }
    }
}

/// E4 S24: the step 2 result of the one-microphone, two-step setup survey, and the prediction.
struct QuietZoneUpstreamAssessment: Equatable, Sendable {
    struct Band: Equatable, Sendable {
        var frequencyHz: Double
        var coherence: Double
        var predictedReductionDB: Double
    }

    static let lowestBandHz = 25.0
    static let highestBandHz = 150.0
    static let minimumCoherence = 0.85
    /// Margin added to the budget (S2).
    static let marginSeconds = 0.001
    /// The coherence bound is capped here: no setup earns more than this, whatever the estimate says.
    static let maximumPredictedReductionDB = 30.0
    static let minimumPeakCorrelation = 0.2

    var verdict: QuietZoneUpstreamVerdict
    var leadSeconds: Double
    var leadUncertaintySeconds: Double
    var budgetSeconds: Double
    var meanCoherence: Double
    var bands: [Band]
    /// Mean of the per-band bounds over 25-150 Hz; nil unless the setup is suitable.
    var predictedReductionDB: Double?
    var referenceKind: QuietZoneReferenceInputKind

    /// The coherence bound on feed-forward cancellation: -10 log10(1 - gamma^2) (Nelson and Elliott,
    /// Active Control of Sound, ch. 7), capped.
    static func reductionBoundDB(coherence: Double) -> Double {
        n60_anc_upstream_reduction_bound_db(coherence)
    }

    /// - Parameters:
    ///   - latencySeconds: measured round trip of the speaker path (the S7 store).
    ///   - flightSeconds: speaker-to-seat flight time (path onset).
    ///   - clockOffsetErrorSeconds: the S23 offset error between the two devices; 0 for one device.
    static func assess(
        estimate: QuietZoneUpstreamLeadEstimator.Estimate?,
        bands survey: [QuietZoneFeedForwardSurveyBand],
        latencySeconds: Double,
        flightSeconds: Double,
        clockOffsetErrorSeconds: Double = 0,
        referenceKind: QuietZoneReferenceInputKind = .microphone
    ) -> QuietZoneUpstreamAssessment {
        QuietZoneDesignCore.assess(
            estimate: estimate, bands: survey, latencySeconds: latencySeconds, flightSeconds: flightSeconds,
            clockOffsetErrorSeconds: clockOffsetErrorSeconds, referenceKind: referenceKind)
    }
}
