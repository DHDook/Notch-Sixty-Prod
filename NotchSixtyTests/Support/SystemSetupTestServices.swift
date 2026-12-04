import Foundation
@testable import NotchSixty

// E23 S9: test-only helpers moved from `NotchSixty/State/SystemSetupFlow.swift`.

/// Deterministic stand-in used by tests: a synthetic room with a fixed per-seat result, no audio.
/// (The C++ reference room is not bridged to Swift; E12 S4 tests the numerics through the real path.)
actor SimulatedSystemSetupServices: SystemSetupServices {
    private(set) var live: PlaybackSystemState
    private(set) var appliedStages: [SystemSetupDesignStage] = []
    private(set) var reverted = false
    private(set) var saved: [PlaybackSystemProfile] = []
    var verificationPasses = true
    var failMeasureAtSeat: Int?
    var verifyDelaySeconds = 0.0

    init(initial: PlaybackSystemState) { live = initial }

    func setVerificationPasses(_ value: Bool) { verificationPasses = value }
    func setFailMeasureAtSeat(_ value: Int?) { failMeasureAtSeat = value }
    func setVerifyDelaySeconds(_ value: Double) { verifyDelaySeconds = value }

    func measureSeat(index: Int, sampleRate: Double) async throws -> SystemSetupMeasurementRecord {
        if failMeasureAtSeat == index { throw SimulatedFailure.measurement }
        let id = UUID(uuid: (UInt8(truncatingIfNeeded: index), 0xE1, 0x12, 0, 0, 0, 0, 0,
                             0, 0, 0, 0, 0, 0, 0, UInt8(truncatingIfNeeded: Int(sampleRate / 100))))
        return SystemSetupMeasurementRecord(id: id, seatIndex: index, sampleRate: sampleRate)
    }

    func design(
        stage: SystemSetupDesignStage,
        records: [SystemSetupMeasurementRecord],
        state: PlaybackSystemState
    ) async throws -> PlaybackSystemState {
        var next = state
        switch stage {
        case .alignment: next.outputGainDB = state.outputGainDB - 1
        case .bass: next.bassManagement.subGainDB = state.bassManagement.subGainDB + 0.5
        case .correction: next.roomCorrection.enabled = true
        }
        appliedStages.append(stage)
        return next
    }

    func apply(_ state: PlaybackSystemState) async throws { live = state }

    func revert(to snapshot: PlaybackSystemState) async throws {
        live = snapshot
        reverted = true
    }

    func verify(
        state: PlaybackSystemState,
        records: [SystemSetupMeasurementRecord]
    ) async throws -> SystemSetupVerificationReport {
        if verifyDelaySeconds > 0 { try await Task.sleep(nanoseconds: UInt64(verifyDelaySeconds * 1_000_000_000)) }
        return SystemSetupVerificationReport(
            passed: verificationPasses,
            predictedErrorDB: 1.0,
            measuredErrorDB: verificationPasses ? 1.2 : 6.0,
            sampleRate: records.first?.sampleRate ?? 0
        )
    }

    func save(
        name: String,
        state: PlaybackSystemState,
        report: SystemSetupVerificationReport?
    ) async throws -> PlaybackSystemProfile {
        let profile = PlaybackSystemProfile(name: name, state: state)
        saved.append(profile)
        return profile
    }

    enum SimulatedFailure: Error { case measurement }
}

/// Runs the work of the current step through the services and feeds the result into the reducer.
@MainActor
final class SystemSetupDriver {
    private(set) var flow = SystemSetupFlow()
    private(set) var working: PlaybackSystemState
    private(set) var records: [SystemSetupMeasurementRecord] = []
    private(set) var report: SystemSetupVerificationReport?
    private(set) var savedProfile: PlaybackSystemProfile?
    private var beforeCorrection: PlaybackSystemState?
    private var verificationTask: Task<SystemSetupVerificationReport, Error>?
    private let services: SystemSetupServices

    init(services: SystemSetupServices, current: PlaybackSystemState) {
        self.services = services
        self.working = current
    }

    func start(choices: SystemSetupChoices = .init()) throws {
        try flow.start(snapshot: working, choices: choices)
    }

    func update(_ edit: (inout SystemSetupChoices) -> Void) { edit(&flow.choices) }
    func next() throws { try flow.next() }
    func back() throws { try flow.back() }
    func skip() throws { try flow.skip() }

    /// Measures every seat that has no record yet. A failure stops the flow at this step.
    func measureSeats() async {
        guard let rate = flow.choices.sampleRate else { return }
        do {
            for index in flow.choices.seatNames.indices where index >= records.count {
                let record = try await services.measureSeat(index: index, sampleRate: rate)
                records.append(record)
                flow.choices.measurementIDs.append(record.id)
            }
        } catch {
            flow.fail("Measurement failed: \(error)")
        }
    }

    func applyAlignment() async { await applyStage(.alignment) { $0.alignmentApplied = true } }
    func applyBass() async { await applyStage(.bass) { $0.bassApplied = true } }

    func applyCorrection() async {
        beforeCorrection = working
        await applyStage(.correction) { $0.correctionApplied = true }
    }

    /// Verifies through the services. A timeout or a cancel (see `cancelVerification`) reverts the
    /// correction and returns to the Correction step; so does a mixed-phase mismatch.
    func runVerification(timeoutSeconds: Double = 60) async {
        guard verificationTask == nil else { return }
        let services = self.services, state = working, records = self.records
        let task = Task { () -> SystemSetupVerificationReport in
            try await withThrowingTaskGroup(of: SystemSetupVerificationReport.self) { group in
                group.addTask { try await services.verify(state: state, records: records) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    throw SystemSetupVerificationError.timedOut(seconds: timeoutSeconds)
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else {
                    throw SystemSetupVerificationError.timedOut(seconds: timeoutSeconds)
                }
                return first
            }
        }
        verificationTask = task
        defer { verificationTask = nil }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            report = result
            if result.passed || flow.choices.designKind == .minimumPhase {
                flow.choices.verificationPassed = result.passed
            } else {
                await revertCorrectionTrial(reason: "Verification did not match the design; the correction was reverted.")
            }
        } catch is CancellationError {
            await revertCorrectionTrial(reason: "Verification was cancelled; the correction was reverted.")
        } catch let error as SystemSetupVerificationError {
            await revertCorrectionTrial(reason: error.errorDescription ?? "Verification failed; the correction was reverted.")
        } catch {
            flow.fail("Verification failed: \(error)")
        }
    }

    func cancelVerification() { verificationTask?.cancel() }

    private func revertCorrectionTrial(reason: String) async {
        do {
            if let base = beforeCorrection {
                try await services.revert(to: base)
                working = base
            }
            flow.verificationFailed(reason: reason)
        } catch {
            flow.fail("Restoring the previous correction failed: \(error)")
        }
    }

    func finish() async {
        do {
            try flow.finish()
            savedProfile = try await services.save(
                name: flow.choices.profileName, state: working, report: report
            )
        } catch let refusal as SystemSetupRefusal {
            flow.fail(refusal.reason)
        } catch {
            flow.fail("Saving failed: \(error)")
        }
    }

    func cancel() async {
        guard let snapshot = try? flow.cancel() else { return }
        do {
            try await services.revert(to: snapshot)
            working = snapshot
        } catch {
            flow.fail("Restoring the previous settings failed: \(error)")
        }
    }

    private func applyStage(
        _ stage: SystemSetupDesignStage, mark: (inout SystemSetupChoices) -> Void
    ) async {
        do {
            let trial = try await services.design(stage: stage, records: records, state: working)
            try await services.apply(trial)
            working = trial
            mark(&flow.choices)
        } catch {
            flow.fail("\(stage.rawValue) failed: \(error)")
        }
    }
}
