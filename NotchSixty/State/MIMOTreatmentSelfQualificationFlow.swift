import Combine
import Foundation

/// E19 S12c-ui-b (flag `e19.self-qualification`): the guided self-qualification flow behind the Room Treatment card. Control
/// plane, main actor. The steps are: measure and design (the seat flow and the Design button), check the design (SQ1 to SQ4 give
/// the one-shot ticket), the untreated check, the treated check (the one user action that arms the stage for the measurement),
/// and the permit request. Every refusal is shown in plain words. Nothing here arms by itself: the treated check is a button, it
/// goes through `MIMOGraphTreatment`'s probe gates, and the final Arm stays `MIMOTreatmentController.arm()` with `LiveTreatmentArm`.
///
/// G53: the per-source captures are each aligned by their own direct arrival, as the E24 baseline captures are, so the four
/// responses SQ5 compares (baseline, untreated, predicted, treated) are summed in the same way and no figure here uses the delay
/// between two sources.
@MainActor
final class MIMOTreatmentSelfQualificationFlow: ObservableObject {
    enum Step: Int, CaseIterable, Identifiable {
        case measure, checkDesign, untreatedCheck, treatedCheck, permit
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .measure: return "Measure and design"
            case .checkDesign: return "Check the design"
            case .untreatedCheck: return "Untreated check"
            case .treatedCheck: return "Treated check"
            case .permit: return "Ask for approval"
            }
        }
    }

    enum Status: Equatable { case blocked, ready, running, done, failed }

    struct Line: Identifiable, Equatable {
        var step: Step
        var status: Status
        var detail: String
        var id: Int { step.rawValue }
    }

    private let controller: MIMOTreatmentController
    private let host: MIMOTreatmentHost
    private let runner: MIMOTreatmentProbeRunner
    private let flags: FeatureFlags
    /// The table the criteria are shown against; the engine judges against its own (the production table).
    private let registry: MIMOTreatmentQualificationRegistry
    private var observations: [AnyCancellable] = []

    @Published private(set) var running: Step?
    /// Plain-words refusals and errors of the last action.
    @Published private(set) var notes: [String] = []
    /// The treated check's failures, once it ran.
    @Published private(set) var treatedFailures: [String] = []

    init(controller: MIMOTreatmentController, host: MIMOTreatmentHost, runner: MIMOTreatmentProbeRunner, flags: FeatureFlags,
         registry: MIMOTreatmentQualificationRegistry = .production) {
        self.registry = registry
        self.controller = controller
        self.host = host
        self.runner = runner
        self.flags = flags
        // The card reads the controller, the runner and the treatment; their changes redraw it through this object.
        observations = [
            controller.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
            runner.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
            host.treatment.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
        ]
    }

    var isAvailable: Bool { flags.isEnabled(.selfQualification) && controller.isAvailable }

    // MARK: Readiness

    /// Every self-qualification criterion the current evidence does not meet, without the treated check (it has its own step).
    var readinessFailures: [MIMOTreatmentSelfQualificationFailure] {
        guard let evidence = controller.selfQualificationEvidence, let stage = host.treatment.stage else { return [] }
        return MIMOTreatmentSelfQualification.evaluate(
            evidence, decimation: stage.filters.decimation, registry: registry)
            .filter { if case .treatedProbeMissing = $0 { return false } else { return true } }
    }


    private var session: MIMOTreatmentProbeSession? { host.treatment.probeSession }
    private var ticketHeld: Bool { session?.isLive == true || (session != nil && runner.latestResult != nil) }
    private var untreatedDone: Bool {
        guard let session else { return false }
        return Set(runner.controlMeasurements.map(\.seatID)).isSuperset(of: session.ticket.seatIDs) && !session.ticket.seatIDs.isEmpty
    }

    var evidenceSummary: [String] {
        guard let evidence = controller.selfQualificationEvidence else { return [] }
        var lines = ["\(evidence.includedSeats.count) seats and \(evidence.sourceCount) \(evidence.routed ? "speakers" : "sources") measured."]
        lines.append(evidence.microphoneUID == nil ? "The measurements do not come from one microphone." : "One microphone for every measurement.")
        if let snr = evidence.captures.flatMap(\.thirdOctaveSNRDB).min() {
            lines.append(String(format: "Weakest measurement: %.0f dB above the noise (30 needed).", snr))
        }
        if let bands = evidence.captures.map(\.reliableBands).min() {
            lines.append("Fewest usable bass decay bands: \(bands) (5 needed).")
        }
        if let reserve = evidence.budgets.map(\.headroomReserveDB).min() {
            lines.append(String(format: "Smallest headroom left after the design: %.1f dB (3 needed).", reserve))
        }
        if let thermal = evidence.thermalDeltaRMSDB {
            lines.append(String(format: "Designed bass effort: %.1f dB re programme (-6 or lower needed).", thermal))
        }
        return lines
    }

    var steps: [Line] {
        let failures = readinessFailures
        let haveEvidence = controller.selfQualificationEvidence != nil
        let measureStatus: Status = !haveEvidence ? .blocked : (failures.isEmpty ? .done : .failed)
        let measureDetail: String
        if !haveEvidence {
            measureDetail = "Measure each speaker at three or more seats with one microphone, then press Design."
        } else if failures.isEmpty {
            measureDetail = "The measurements and the design meet every requirement so far."
        } else {
            measureDetail = failures.map(\.reason).joined(separator: " ")
        }
        let ticketStatus: Status = ticketHeld ? .done : (measureStatus == .done ? .ready : .blocked)
        let untreatedStatus: Status = running == .untreatedCheck ? .running : untreatedDone ? .done : (session?.isLive == true ? .ready : .blocked)
        let treatedStatus: Status
        if running == .treatedCheck { treatedStatus = .running }
        else if let result = runner.latestResult { treatedStatus = result.passed ? .done : .failed }
        else { treatedStatus = untreatedDone && session?.isLive == true ? .ready : .blocked }
        let permitStatus: Status = controller.permitHeld ? .done
            : (runner.latestResult?.passed == true ? .ready : (controller.permitRefusals.isEmpty ? .blocked : .failed))
        return [
            Line(step: .measure, status: measureStatus, detail: measureDetail),
            Line(step: .checkDesign, status: ticketStatus, detail: ticketStatus == .done
                 ? "The design passed the pre-checks. The treated check is allowed." : "Checks seats, measurements, headroom, excursion and heat."),
            Line(step: .untreatedCheck, status: untreatedStatus,
                 detail: "Plays each speaker alone at each seat with the treatment off. Programme audio stops while it runs."),
            Line(step: .treatedCheck, status: treatedStatus, detail: treatedStatus == .failed
                 ? treatedFailures.joined(separator: " ")
                 : "You start it. The treatment fades in for the measurement only, about two minutes per seat at most, then turns off."),
            Line(step: .permit, status: permitStatus,
                 detail: controller.permitHeld ? "Approved. Arm it in the Treatment card when you are ready." : "Asks for the approval Arm needs."),
        ]
    }

    // MARK: Actions

    /// Step 2: issues the one-shot ticket. Never arms.
    func checkDesign() {
        notes = []
        treatedFailures = []
        guard let evidence = controller.selfQualificationEvidence else {
            notes = ["Measure and design first: there is no evidence yet."]
            return
        }
        if case .failure(let refusal) = host.issueTreatmentProbeTicket(evidence: evidence) { notes = [refusal.reason] }
    }

    /// Step 3: the untreated capture at every seat, treatment off.
    func takeUntreatedCheck() async {
        notes = []
        running = .untreatedCheck
        defer { running = nil }
        do { try await runner.captureControls() } catch { notes = [Self.describe(error)] }
        if let message = runner.message { notes.append(message) }
    }

    /// Step 4 (a user action): arms the staged design for the measurement, captures every seat, disarms, and judges the result.
    func takeTreatedCheck() async {
        notes = []
        treatedFailures = []
        running = .treatedCheck
        defer { running = nil }
        do {
            try await runner.armAndMeasureTreated()
        } catch {
            notes = [Self.describe(error)]
            if let message = runner.message, !notes.contains(message) { notes.append(message) }
            return
        }
        guard let rate = host.sampleRate, let reference = controller.probeReference() else {
            notes = ["The design's predicted response is not available; design again."]
            return
        }
        let result = runner.evaluate(
            baseline: reference.baseline, predicted: reference.predicted, sampleRate: rate, referenceLowRateHz: reference.lowRateHz)
        treatedFailures = result?.failures.map(\.reason) ?? ["The treated check did not finish."]
        if let message = runner.message { notes.append(message) }
    }

    func stopTreatedCheck() { host.treatment.stopProbe() }

    /// Step 5: the permit request (the controller's own, with the treated captures and this probe's result).
    func requestPermit() {
        notes = []
        controller.requestPermit()
    }

    static func describe(_ error: Error) -> String {
        // G54: the capturer refuses a microphone and an output that run at different rates; say how to fix it.
        if let capture = error as? MIMOTreatmentProbeCapturerError, case .microphoneRateMismatch = capture {
            return capture.localizedDescription
                + " Set the microphone and the output device to the same sample rate in Audio MIDI Setup, then repeat the check."
        }
        return error.localizedDescription
    }
}
