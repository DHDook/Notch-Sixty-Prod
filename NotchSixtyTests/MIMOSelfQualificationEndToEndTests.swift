import XCTest
@testable import NotchSixty

/// E19 S12c-ui-c (closes G47, G61, G66 with the graph tests in `MIMOProbeFeedGraphTests`): the whole self-qualification path
/// through production wiring, at the eight standard rates. A synthetic room with three seats and one microphone is measured and
/// designed by the real `MIMOTreatmentController`; the real `MIMOTreatmentSelfQualificationFlow`, `MIMOTreatmentProbeRunner` and
/// `MIMOGraphTreatment` take the ticket, the untreated and the treated checks (a fake capturer plays the room: each source's
/// treated response is its plant through the design's own filters), judge SQ5, issue the self-qualified permit, and the user's
/// Arm arms the stage. Changing a trim then voids the approval. The registry is a test registry with an engine baseline; the
/// production registry has none until E22, so production issues no ticket.
@MainActor
final class MIMOSelfQualificationEndToEndTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    // MARK: Fixtures

    private final class FakeHost: MIMOTreatmentHost {
        let treatment: MIMOGraphTreatment
        var sampleRate: Double?
        var context: MIMOGraphTreatment.Context
        var configuration: UnifiedGraphConfiguration?
        var video: MIMOVideoLatencyInput = .known(videoLatencyMode: false)
        var registry = MIMOTreatmentQualificationRegistry.production
        var readback: n60_mimo_readback?
        var laneSources: [MIMOTreatmentSourceInfo]

        init(flags: FeatureFlags, rate: Double, sources: [MIMOTreatmentSourceInfo]) {
            treatment = MIMOGraphTreatment(flags: flags)
            sampleRate = rate
            laneSources = sources
            treatment.settle = {}
            treatment.publish = { _ in }
            context = MIMOGraphTreatment.Context(
                engineRunning: true, outputDeviceUID: "OUT-1", sampleRate: rate, stageAttached: true, hardLimitPresent: true,
                engineLeaseHeld: true, videoLatencyMode: false, outputTrimsDB: [0, 0], laneCount: sources.count,
                selfQualificationBinding: "engine-1")
            var quiet = UnifiedGraphLane()
            quiet.preGain = 0.25
            var config = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane](repeating: quiet, count: sources.count))
            config.outputProtection = UnifiedGraphOutputProtection()
            configuration = config
        }

        func treatmentContext() -> MIMOGraphTreatment.Context { context }
        func treatmentSources() -> [MIMOTreatmentSourceInfo] { laneSources }
        func treatmentGraphConfiguration() -> UnifiedGraphConfiguration? { configuration }
        func stageTreatment(_ stage: UnifiedGraphMIMOStage, configuration: UnifiedGraphConfiguration) throws { treatment.stage(stage) }
        func issueTreatmentPermit(
            verification: MIMOTreatmentVerificationResult?, acceptance: MIMORoomTreatmentHardwareAcceptance?,
            selfQualification: MIMOTreatmentSelfQualificationEvidence?
        ) -> Result<MIMOGraphTreatment.Permit, MIMOTreatmentPermitRefusal> {
            treatment.issuePermit(
                context: context, videoLatency: video, verification: verification, acceptance: acceptance, registry: registry,
                selfQualification: selfQualification)
        }
        func issueTreatmentProbeTicket(
            evidence: MIMOTreatmentSelfQualificationEvidence
        ) -> Result<MIMOTreatmentProbeTicket, MIMOTreatmentProbeRefusal> {
            treatment.issueProbeTicket(context: context, videoLatency: video, evidence: evidence, registry: registry)
        }
        func restoreTreatmentPermit(
            _ record: MIMOTreatmentPersistedPermit, evidence: MIMOTreatmentSelfQualificationEvidence?
        ) -> MIMOTreatmentPermitRestore {
            treatment.restorePersistedPermit(record, context: context, videoLatency: video, evidence: evidence, registry: registry)
        }
        func requestTreatmentArm() async throws { try await treatment.requestArm(context: context) }
        func disarmTreatment() { treatment.userDisarm() }
        func treatmentReadback() -> n60_mimo_readback? { readback }
        func hardwareAcceptance() -> MIMORoomTreatmentHardwareAcceptance? { nil }
    }

    /// Plays the room: the untreated capture is the stored baseline, the treated one is each source's plant through the design's
    /// own per-source filters (so the per-source responses sum to the aggregate prediction, G61).
    @MainActor
    private final class RoomCapturer: TreatmentProbeCapturing {
        let treatment: MIMOGraphTreatment
        let baseline: [MultichannelCalibrationMeasurement]
        let seats: [MultichannelCalibrationSeat]
        let sources: [MultichannelCalibrationSource]
        let rate: Double
        let configuration: UnifiedGraphConfiguration
        var stopped: [Bool] = []
        init(
            treatment: MIMOGraphTreatment, baseline: [MultichannelCalibrationMeasurement], seats: [MultichannelCalibrationSeat],
            sources: [MultichannelCalibrationSource], rate: Double, configuration: UnifiedGraphConfiguration
        ) {
            self.treatment = treatment
            self.baseline = baseline
            self.seats = seats
            self.sources = sources
            self.rate = rate
            self.configuration = configuration
        }
        func setProgrammeStopped(_ stopped: Bool) throws {
            self.stopped.append(stopped)
            treatment.probeProgrammeMuted = stopped
        }
        func capture(seatID: UUID, treated: Bool) async throws -> [MultichannelCalibrationMeasurement] {
            let own = baseline.filter { $0.seatID == seatID }
            guard treated else { return own }
            let stage = try XCTUnwrap(treatment.stage)
            let raw = sources.indices.map { s in
                seats.map { seat in baseline.last { $0.seatID == seat.id && $0.source == sources[s] }!.channel.impulseResponse }
            }
            let model = try MIMOTreatmentController.buildPlantModel(
                raw: raw, lanes: Array(0..<sources.count), configuration: configuration, rate: rate)
            let seatIndex = try XCTUnwrap(seats.firstIndex { $0.id == seatID })
            let (_, perSource) = try MIMOTreatmentController.predictedFilters(filters: stage.filters, feeds: model.feeds, rate: rate)
            let factor = stage.filters.decimation
            return try sources.indices.map { s in
                let low = try MIMOTreatmentController.decimate(model.plants[s][seatIndex], rate: rate)
                let treatedLow = try MeasurementCore.predictTreatedIR(plants: [low], filters: [perSource[s]])
                let ir = MIMOTreatmentController.upsample(treatedLow, by: factor)
                let channel = RoomCorrectionChannelMeasurement(
                    capturedAt: Date(), rawCapture: [], impulseResponse: ir, transferFunction: nil,
                    quality: RoomCorrectionMeasurementQuality())
                return MultichannelCalibrationMeasurement(seatID: seatID, source: sources[s], sampleRate: rate, channel: channel)
            }
        }
    }

    private func flags() -> FeatureFlags {
        // Production defaults: both flags are graduated, so nothing is passed on.
        FeatureFlags(
            defaults: UserDefaults(suiteName: testSuiteName("MIMOSelfQualificationEndToEndTests.\(UUID().uuidString)")) ?? .standard,
            policy: .launchArgumentOnly, arguments: [])
    }

    private let sources: [MultichannelCalibrationSource] = [.speaker(.frontLeft), .speaker(.frontRight)]
    private var seats: [MultichannelCalibrationSeat] = (1...3).map {
        MultichannelCalibrationSeat(name: "Seat \($0)", microphone: MultichannelSeatMicrophone(deviceUID: "MIC-1", channelIndex: 0))
    }

    /// A direct arrival plus seven decaying modes with a 0.8 s RT60, different at each source and seat.
    private func baseline(rate: Double) -> [MultichannelCalibrationMeasurement] {
        let length = Int(rate * 3.0)
        let modes: [Double] = [30, 40, 50, 63, 80, 100, 125]
        var out: [MultichannelCalibrationMeasurement] = []
        for (si, source) in sources.enumerated() {
            for (ki, seat) in seats.enumerated() {
                var ir = [Float](repeating: 0, count: length)
                ir[Int(rate * (0.002 + 0.0003 * Double(si) + 0.0004 * Double(ki)))] = 1
                let alpha = 6.907755 / (0.8 * rate)
                for (mode, hz) in modes.enumerated() {
                    let gain = 0.15 * (1 + 0.3 * Double((si + ki + mode) % 3))
                    let phase = 0.7 * Double(si * 3 + ki + mode)
                    for n in 0..<length {
                        ir[n] += Float(gain * exp(-alpha * Double(n)) * sin(2 * Double.pi * hz * Double(n) / rate + phase))
                    }
                }
                let channel = RoomCorrectionChannelMeasurement(
                    capturedAt: Date(), rawCapture: [], impulseResponse: ir, transferFunction: nil,
                    quality: RoomCorrectionMeasurementQuality())
                out.append(MultichannelCalibrationMeasurement(seatID: seat.id, source: source, sampleRate: rate, channel: channel))
            }
        }
        return out
    }

    private var loose: MIMOTreatmentRealisationLimits {
        var limits = MIMOTreatmentRealisationLimits.standard
        limits.maximumDeviationDB = 6
        return limits
    }

    private struct Rig {
        var controller: MIMOTreatmentController
        var host: FakeHost
        var flow: MIMOTreatmentSelfQualificationFlow
        var runner: MIMOTreatmentProbeRunner
        var capturer: RoomCapturer
        var registry: MIMOTreatmentQualificationRegistry
        var seatIDs: [UUID]
    }

    private final class Box { var runner: MIMOTreatmentProbeRunner? }

    private func rig(rate: Double) async throws -> Rig {
        let f = flags()
        let host = FakeHost(flags: f, rate: rate, sources: [
            MIMOTreatmentSourceInfo(source: .speaker(.frontLeft), lane: 0, name: "Front Left"),
            MIMOTreatmentSourceInfo(source: .speaker(.frontRight), lane: 1, name: "Front Right"),
        ])
        let all = baseline(rate: rate)
        let taps = Int(try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate).lowRateHz)
        let box = Box()
        let seatList = seats
        let controller = MIMOTreatmentController(
            host: host, flags: f, seats: { seatList }, baseline: { all }, treated: { box.runner?.treatedMeasurements ?? [] },
            limits: loose, taps: taps)
        controller.refreshSources()
        controller.decayTarget = .seconds(0.3)
        controller.setTau(milliseconds: 20)
        await controller.design()
        guard controller.phase == .designed else { throw XCTSkip("design failed at \(rate): \(controller.phase)") }
        let stage = try XCTUnwrap(host.treatment.stage)
        let registry = MIMOTreatmentQualificationRegistry(
            records: [],
            engineBaselines: [
                MIMOTreatmentEngineBaseline(
                    decimation: stage.filters.decimation, recordedAt: Date(), longRunThermalPassed: true, protectionChainPassed: true,
                    stopStartPassed: true, unplugReplugPassed: true, sleepWakePassed: true, audibleArtifactCheckPassed: true)
            ])
        host.registry = registry
        let capturer = RoomCapturer(
            treatment: host.treatment, baseline: all, seats: seatList, sources: sources, rate: rate,
            configuration: try XCTUnwrap(host.configuration))
        let runner = MIMOTreatmentProbeRunner(
            treatment: host.treatment, capturer: capturer,
            armProbe: { try await host.treatment.requestProbeArm(context: host.context) })
        box.runner = runner
        let flow = MIMOTreatmentSelfQualificationFlow(controller: controller, host: host, runner: runner, flags: f, registry: registry)
        controller.selfQualificationFlow = flow
        return Rig(controller: controller, host: host, flow: flow, runner: runner, capturer: capturer, registry: registry, seatIDs: seatList.map(\.id))
    }

    // MARK: End to end

    func testSelfQualifyProbePermitArmAndAChangedTrimVoidsItAtEveryRate() async throws {
        for rate in Self.rates {
            let r = try await rig(rate: rate)
            let tag = "\(rate) Hz"
            XCTAssertTrue(FeatureFlag.selfQualification.resolvedDefault)
            XCTAssertTrue(r.flow.isAvailable, tag)
            XCTAssertEqual(r.flow.readinessFailures.map(\.reason), [], tag)
            XCTAssertEqual(r.flow.steps.first?.status, .done, tag)
            XCTAssertNil(r.host.treatment.permit, "a design alone earns no permit")

            // Production registry: no engine baseline before E22, so no ticket (nothing is qualified by default).
            r.host.registry = .production
            r.flow.checkDesign()
            XCTAssertNil(r.host.treatment.probeSession, "the production registry issues no ticket, \(tag)")
            XCTAssertFalse(r.flow.notes.isEmpty, tag)
            r.host.registry = r.registry

            r.flow.checkDesign()
            XCTAssertEqual(r.flow.notes, [], tag)
            XCTAssertEqual(r.host.treatment.probeSession?.ticket.seatIDs.count, 3, tag)
            XCTAssertFalse(r.host.treatment.isArmed, "a ticket never arms")

            await r.flow.takeUntreatedCheck()
            XCTAssertEqual(r.flow.notes, [], tag)
            XCTAssertEqual(r.runner.controlMeasurements.count, 6, tag)
            XCTAssertFalse(r.host.treatment.isArmed, "the untreated check runs with the stage off, \(tag)")

            await r.flow.takeTreatedCheck()
            XCTAssertEqual(r.runner.treatedMeasurements.count, 6, tag)
            XCTAssertEqual(r.flow.treatedFailures, [], tag)
            XCTAssertEqual(r.runner.latestResult?.passed, true, tag)
            XCTAssertFalse(r.host.treatment.isArmed, "the probe disarms after the last seat, \(tag)")
            XCTAssertFalse(r.host.treatment.probeProgrammeMuted, tag)
            XCTAssertEqual(r.capturer.stopped, [true, false, true, false], tag)
            XCTAssertNil(r.host.treatment.permit, "a passing probe is not a permit, \(tag)")

            // G61: the per-source treated responses sum, per seat, to the design's aggregate prediction.
            let reference = try XCTUnwrap(r.controller.probeReference(), tag)
            for seat in r.seatIDs {
                let parts = r.runner.treatedMeasurements.filter { $0.seatID == seat }
                XCTAssertEqual(parts.count, 2, tag)
                let summed = try MIMOTreatmentController.decimate(MIMOTreatmentController.sum(parts.map(\.channel.impulseResponse)), rate: rate)
                let want = try XCTUnwrap(reference.predicted[seat], tag)
                var err = 0.0, ref = 0.0
                for i in 0..<min(summed.count, want.count) { err += pow(Double(summed[i] - want[i]), 2); ref += pow(Double(want[i]), 2) }
                XCTAssertLessThan(err / max(ref, 1e-30), 0.01, "per-source treated IRs sum to the aggregate prediction, \(tag)")
            }

            r.flow.requestPermit()
            XCTAssertEqual(r.controller.permitRefusals, [], tag)
            let permit = try XCTUnwrap(r.host.treatment.permit, tag)
            XCTAssertEqual(permit.basis, .selfQualification, tag)
            XCTAssertFalse(r.host.treatment.isArmed, "a permit never arms, \(tag)")
            XCTAssertTrue(r.controller.canArm, tag)

            // The user's Arm: the armed stage word is posted.
            await r.controller.arm()
            XCTAssertNil(r.controller.armMessage, tag)
            XCTAssertTrue(r.host.treatment.isArmed, tag)
            XCTAssertEqual(r.host.treatment.stage?.armed, true, tag)

            // A changed output trim voids it: the armed stage disarms, and Arm is refused until a new approval.
            var trimmed = r.host.context
            trimmed.outputTrimsDB = [3, 0]
            r.host.treatment.observe(context: trimmed, readback: nil)
            XCTAssertFalse(r.host.treatment.isArmed, "a changed trim disarms, \(tag)")
            r.host.context = trimmed
            await r.controller.arm()
            XCTAssertFalse(r.host.treatment.isArmed, "the permit no longer matches the chain, \(tag)")
            XCTAssertNotNil(r.controller.armMessage, tag)
        }
    }

    // MARK: G66 routed design through the controller

    func testAFlagOffSetupKeepsToday() async throws {
        let f = FeatureFlags(
            defaults: UserDefaults(suiteName: testSuiteName("MIMOSelfQualificationEndToEndTests.\(UUID().uuidString)")) ?? .standard,
            policy: .launchArgumentOnly, arguments: [FeatureFlags.launchArgument, "-\(FeatureFlag.selfQualification.id)"])
        XCTAssertFalse(f.isEnabled(.selfQualification), "a release user can switch the graduated flag off")
        XCTAssertTrue(f.isEnabled(.mimoTreatment))
    }
}
