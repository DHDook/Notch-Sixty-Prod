import Foundation
@testable import NotchSixty

// E23 S9: moved from the app target (no app caller); test fixture for the upstream survey.

/// E4 S24 step 2 run: feeds one pair capture (the moved microphone beside the seat monitor, through S23's
/// `CrossDevicePairCapture` or one device's two channels) into the S9b2 survey for coherence and into the
/// lead estimator, then assesses. Measurement only: no output. One queue; not thread-safe.
final class QuietZoneUpstreamSurveyRun {
    let sampleRate: Double
    private let survey: QuietZoneFeedForwardNoiseSurvey
    private let lead: QuietZoneUpstreamLeadEstimator
    private var nextSampleTime: Double?

    init?(sampleRate: Double) {
        guard let survey = QuietZoneFeedForwardNoiseSurvey(sampleRate: sampleRate) else { return nil }
        guard let lead = QuietZoneUpstreamLeadEstimator(sampleRate: sampleRate) else { return nil }
        self.sampleRate = sampleRate
        self.survey = survey
        self.lead = lead
    }

    var capturedFrames: Int { survey.capturedFrames }

    func ingest(reference frames: [N60FeedForwardReferenceFrame], error samples: [Float]) {
        if let first = frames.first {
            let time = first.firstFrameSampleTime + Double(first.frameOffset)
            if let expected = nextSampleTime, abs(time - expected) > 0.5 { lead.markDiscontinuity() }
        }
        if let last = frames.last { nextSampleTime = last.firstFrameSampleTime + Double(last.frameOffset) + 1 }
        survey.ingest(reference: frames, error: samples)
        lead.ingest(reference: frames.map(\.sample), error: samples)
    }

    func assess(
        latencySeconds: Double, flightSeconds: Double, clockOffsetErrorSeconds: Double = 0,
        referenceKind: QuietZoneReferenceInputKind = .microphone
    ) -> QuietZoneUpstreamAssessment {
        QuietZoneUpstreamAssessment.assess(
            estimate: lead.estimate(), bands: survey.bands(), latencySeconds: latencySeconds,
            flightSeconds: flightSeconds, clockOffsetErrorSeconds: clockOffsetErrorSeconds,
            referenceKind: referenceKind)
    }
}
