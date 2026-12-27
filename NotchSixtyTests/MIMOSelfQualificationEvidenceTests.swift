import XCTest
@testable import NotchSixty

/// E19 S12c-ui-a (G48): the self-qualification evidence builds from a live unrouted design at every standard rate, binds the
/// permit through its digest, never carries a probe result, and its per-capture figures behave.
@MainActor
final class MIMOSelfQualificationEvidenceTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private final class FakeHost: MIMOTreatmentHost {
        let treatment: MIMOGraphTreatment
        var sampleRate: Double? = 48_000
        var context: MIMOGraphTreatment.Context
        var configuration: UnifiedGraphConfiguration?
        var staged: [UnifiedGraphMIMOStage] = []
        var video: MIMOVideoLatencyInput = .known(videoLatencyMode: false)
        var acceptance: MIMORoomTreatmentHardwareAcceptance?
        var readback: n60_mimo_readback?
        var registry = MIMOTreatmentQualificationRegistry.production

        init(flags: FeatureFlags, rate: Double = 48_000) {
            treatment = MIMOGraphTreatment(flags: flags)
            sampleRate = rate
            treatment.settle = {}
            treatment.publish = { _ in }
            context = MIMOGraphTreatment.Context(
                engineRunning: true, outputDeviceUID: "OUT-1", sampleRate: rate, stageAttached: true, hardLimitPresent: true,
                engineLeaseHeld: true, videoLatencyMode: false, outputTrimsDB: [0, 0], laneCount: 2)
            // A chain 12 dB below the hard limit leaves the designer room to treat (budget capped at 9 dB).
            var quiet = UnifiedGraphLane()
            quiet.preGain = 0.25
            var config = UnifiedGraphConfiguration(sampleRate: rate, lanes: [quiet, quiet])
            config.outputProtection = UnifiedGraphOutputProtection()
            configuration = config
        }

        func treatmentContext() -> MIMOGraphTreatment.Context { context }
        func treatmentSources() -> [MIMOTreatmentSourceInfo] {
            [MIMOTreatmentSourceInfo(source: .speaker(.frontLeft), lane: 0, name: "Front Left"),
             MIMOTreatmentSourceInfo(source: .speaker(.frontRight), lane: 1, name: "Front Right")]
        }
        func treatmentGraphConfiguration() -> UnifiedGraphConfiguration? { configuration }
        func stageTreatment(_ stage: UnifiedGraphMIMOStage, configuration: UnifiedGraphConfiguration) throws {
            staged.append(stage)
            treatment.stage(stage)
        }
        func issueTreatmentPermit(
            verification: MIMOTreatmentVerificationResult?, acceptance: MIMORoomTreatmentHardwareAcceptance?,
            selfQualification: MIMOTreatmentSelfQualificationEvidence? = nil
        ) -> Result<MIMOGraphTreatment.Permit, MIMOTreatmentPermitRefusal> {
            treatment.issuePermit(
                context: context, videoLatency: video, verification: verification, acceptance: acceptance, registry: registry, selfQualification: selfQualification)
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
        func hardwareAcceptance() -> MIMORoomTreatmentHardwareAcceptance? { acceptance }
    }


    private func flags(on: Bool) -> FeatureFlags {
        FeatureFlags(
            defaults: UserDefaults(suiteName: testSuiteName("MIMOSelfQualificationEvidenceTests.\(UUID().uuidString)")) ?? .standard,
            policy: .launchArgumentOnly,
            arguments: [
                FeatureFlags.launchArgument,
                FeatureFlag.mimoTreatment.id + (on ? ",\(FeatureFlag.selfQualification.id)" : ",-\(FeatureFlag.selfQualification.id)"),
            ])
    }

    private var seats: [MultichannelCalibrationSeat] = [
        MultichannelCalibrationSeat(name: "Seat 1", microphone: MultichannelSeatMicrophone(deviceUID: "MIC-1", channelIndex: 0)),
        MultichannelCalibrationSeat(name: "Seat 2", microphone: MultichannelSeatMicrophone(deviceUID: "MIC-1", channelIndex: 0)),
    ]

    /// Two sources, two seats: a direct arrival plus two decaying modes, as in the designer tests.
    fileprivate func measurements(rate: Double, sources: [MultichannelCalibrationSource]) -> [MultichannelCalibrationMeasurement] {
        let length = Int(rate * 3.0)
        var out: [MultichannelCalibrationMeasurement] = []
        for (si, source) in sources.enumerated() {
            for (ki, seat) in seats.enumerated() {
                var ir = [Float](repeating: 0, count: length)
                ir[Int(rate * (0.002 + 0.0003 * Double(si) + 0.0004 * Double(ki)))] = 1
                let alpha = 6.907755 / (0.8 * rate)
                for (mode, hz) in [40.0, 70.0].enumerated() {
                    let gain = 0.2 * (1 + 0.3 * Double((si + ki + mode) % 3))
                    let phase = 0.7 * Double(si * 2 + ki + mode)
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

    private func rig(rate: Double, on: Bool = true) throws -> (MIMOTreatmentController, FakeHost) {
        let f = flags(on: on)
        let host = FakeHost(flags: f, rate: rate)
        let all = measurements(rate: rate, sources: [.speaker(.frontLeft), .speaker(.frontRight)])
        let taps = Int(try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate).lowRateHz)
        let controller = MIMOTreatmentController(
            host: host, flags: f, seats: { self.seats }, baseline: { all }, limits: loose, taps: taps)
        controller.refreshSources()
        controller.decayTarget = .seconds(0.3)
        controller.setTau(milliseconds: 20)
        return (controller, host)
    }

    func testAnUnroutedDesignBuildsTheEvidenceAtEveryRate() async throws {
        for rate in Self.rates {
            let (controller, host) = try rig(rate: rate)
            await controller.design()
            XCTAssertEqual(controller.phase, .designed, "\(rate) Hz \(controller.phase)")
            let evidence = try XCTUnwrap(controller.selfQualificationEvidence, "\(rate) Hz")
            XCTAssertEqual(evidence.sampleRate, rate)
            XCTAssertFalse(evidence.routed)
            XCTAssertEqual(evidence.captures.count, 4, "two seats times two sources, \(rate) Hz")
            XCTAssertEqual(Set(evidence.captures.map(\.lane)), [0, 1])
            XCTAssertTrue(evidence.captures.allSatisfy { $0.microphoneUID == "MIC-1" && !$0.digest.isEmpty && $0.sampleRate == rate })
            XCTAssertEqual(evidence.budgets.count, 2)
            XCTAssertNotNil(evidence.thermalDeltaRMSDB)
            XCTAssertNotNil(evidence.predictedDecay, "\(rate) Hz")
            XCTAssertNotNil(evidence.predictedSpatial, "\(rate) Hz")
            XCTAssertNil(evidence.probeResult, "the builder never sets the probe result (G49)")
            XCTAssertEqual(evidence.laneCount, 2)
            XCTAssertEqual(evidence.protectedLaneCount, 2)
            XCTAssertEqual(host.treatment.selfQualificationEvidenceDigest, evidence.bindingDigest, "\(rate) Hz")
        }
    }

    func testFlagOffLeavesNoEvidenceAndNoDigest() async throws {
        let (controller, host) = try rig(rate: 48_000, on: false)
        await controller.design()
        XCTAssertNil(controller.selfQualificationEvidence)
        XCTAssertEqual(host.treatment.selfQualificationEvidenceDigest, "")
    }

    func testASeatOrWeightChangeMovesTheDigestAndTheFingerprint() async throws {
        let (controller, host) = try rig(rate: 48_000)
        await controller.design()
        let before = host.treatment.selfQualificationEvidenceDigest
        XCTAssertFalse(before.isEmpty)
        let fingerprint = host.treatment.currentFingerprint(try XCTUnwrap(host.treatment.stage), host.context, selfQualified: true)
        seats[1].weight = 0.5
        await controller.refreshSelfQualificationEvidence()
        let after = host.treatment.selfQualificationEvidenceDigest
        XCTAssertNotEqual(before, after)
        XCTAssertNotEqual(fingerprint, host.treatment.currentFingerprint(try XCTUnwrap(host.treatment.stage), host.context, selfQualified: true))
        seats[1].included = false
        await controller.refreshSelfQualificationEvidence()
        XCTAssertEqual(controller.selfQualificationEvidence?.captures.count, 2)
        XCTAssertNotEqual(after, host.treatment.selfQualificationEvidenceDigest)
    }

    func testANewDesignClearsTheEvidenceUntilItIsRebuilt() async throws {
        let (controller, _) = try rig(rate: 48_000)
        await controller.design()
        XCTAssertNotNil(controller.selfQualificationEvidence)
        controller.setIncluded(false, lane: 1)
        await controller.design()
        XCTAssertEqual(controller.selfQualificationEvidence?.captures.count, 2, "only the included source is captured")
    }

    // MARK: Per-capture figures

    private func decayingIR(rate: Double, noise: Float, seconds: Double = 3) -> [Float] {
        let n = Int(rate * seconds)
        var ir = [Float](repeating: 0, count: n)
        var seed: UInt32 = 12345
        let alpha = 6.907755 / (0.5 * rate)
        for i in 0..<n {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let r = Float(Int32(bitPattern: seed)) / Float(Int32.max)
            ir[i] = Float(exp(-alpha * Double(i)) * sin(2 * Double.pi * 60 * Double(i) / rate)) + noise * r
        }
        return ir
    }

    func testSNRSeparatesAQuietFromANoisyCaptureAtEveryRate() throws {
        for rate in Self.rates {
            let lowRate = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate).lowRateHz
            let centres = [50.0, 63.0, 80.0]
            let quiet = try MIMOTreatmentController.decimate(decayingIR(rate: rate, noise: 1e-5), rate: rate)
            let noisy = try MIMOTreatmentController.decimate(decayingIR(rate: rate, noise: 0.05), rate: rate)
            let q = try XCTUnwrap(MIMOTreatmentSelfQualificationEvidenceBuilder.thirdOctaveSNRDB(quiet, lowRateHz: lowRate, centres: centres))
            let n = try XCTUnwrap(MIMOTreatmentSelfQualificationEvidenceBuilder.thirdOctaveSNRDB(noisy, lowRateHz: lowRate, centres: centres))
            XCTAssertEqual(q.count, 3)
            XCTAssertGreaterThan(q[1], n[1] + 20, "\(rate) Hz quiet \(q[1]) noisy \(n[1])")
        }
        XCTAssertNil(MIMOTreatmentSelfQualificationEvidenceBuilder.thirdOctaveSNRDB([0, 0, 0], lowRateHz: 400, centres: [50]))
    }

    private func filterSet(rate: Double, shape: (Double) -> Double) throws -> MIMOTreatmentFilterSet {
        let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
        let lowRate = Double(low.lowRateHz)
        let taps = Int(lowRate)
        // A single tap source/feed whose response is `shape(hz)`: built as a windowed sum of cosines (zero phase, centred).
        var h = [Float](repeating: 0, count: taps)
        let centre = taps / 2
        for k in 0..<taps {
            var acc = 0.0
            for hz in stride(from: 1.0, through: 300.0, by: 1.0) {
                acc += shape(hz) * cos(2 * Double.pi * hz * Double(k - centre) / lowRate)
            }
            let window = 0.5 + 0.5 * cos(Double.pi * Double(k - centre) / Double(centre))
            h[k] = Float(acc * window * 2 / lowRate)
        }
        return MIMOTreatmentFilterSet(
            sampleRate: rate, lowRateHz: lowRate, decimation: low.decimation, sourceCount: 1, tapCount: taps, tauSeconds: 0,
            taps: h, solved: [], gridLowHz: 0, gridBins: 0)
    }

    func testEffortSlopeIsSteepForABandPassAndNearZeroForAFlatEffortAndHighForNothing() throws {
        for rate in Self.rates {
            let band = try filterSet(rate: rate) { hz in hz >= 40 ? 1 : pow(hz / 40, 4) }
            let slope = MIMOTreatmentSelfQualificationEvidenceBuilder.effortSlopeDBPerOctave(band, source: 0, limitHz: 40)
            XCTAssertGreaterThan(slope, 12, "\(rate) Hz steep band edge: \(slope)")
            let flat = try filterSet(rate: rate) { _ in 1 }
            let flatSlope = MIMOTreatmentSelfQualificationEvidenceBuilder.effortSlopeDBPerOctave(flat, source: 0, limitHz: 40)
            XCTAssertLessThan(flatSlope, 6, "\(rate) Hz flat effort: \(flatSlope)")
            let none = try filterSet(rate: rate) { _ in 0 }
            XCTAssertEqual(MIMOTreatmentSelfQualificationEvidenceBuilder.effortSlopeDBPerOctave(none, source: 0, limitHz: 40), 120)
        }
    }
}
