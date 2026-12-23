import Foundation

// E35 S3 part 4 (G5, `e35.speaker-3d`): the guided in-ear measurement for "3D sound from two speakers".
//
// A main-actor state machine over an injectable environment. The environment owns the hardware (the ear microphones,
// the sweep on each speaker, the measurement store); the flow owns the order (left speaker, then right speaker), the
// quality gate with retry, and the rule that nothing is stored until both passes are in and the canceller designs from
// them. Both passes run inside one measurement session. Cancel at any step ends the session (the runner cancels the
// transport and restores any device rate) and drops both passes.
//
// Realtime impact: none. Everything here runs on the main actor and tasks.

@MainActor
protocol Speaker3DMeasureEnvironment: AnyObject {
    /// Claims the measurement path (stops playback). Called once before the first pass.
    func beginSession() throws
    /// Releases it. Idempotent.
    func finishSession()
    /// Sweeps `role` (front left or front right) with the front-left timing chirp ahead of it, while both ears record.
    func speakerPass(
        role: OutputProgramRole, ears: MeasurementSeatPlan, sampleRate: Double
    ) async throws -> (pass: Speaker3DSpeakerPass, quality: BRIRPassQuality)
    func save(_ measurement: Speaker3DMeasurement) throws -> Speaker3DMeasurementReference
}

enum Speaker3DMeasureStep: Int, CaseIterable, Comparable {
    case microphones, capture, review, saved

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .microphones: return "Microphones"
        case .capture: return "Measure"
        case .review: return "Review"
        case .saved: return "Saved"
        }
    }
}

@MainActor
final class Speaker3DMeasureFlow: ObservableObject {
    static let speakers: [OutputProgramRole] = [.frontLeft, .frontRight]

    @Published private(set) var step: Speaker3DMeasureStep = .microphones
    @Published var leftEar: MeasurementSeat?
    @Published var rightEar: MeasurementSeat?
    @Published private(set) var passes: [Speaker3DSpeakerPass] = []
    @Published private(set) var isCapturing = false
    @Published private(set) var problem: String?
    @Published private(set) var lastQuality: BRIRPassQuality?
    /// The measurement and the canceller designed from it, shown in the review.
    @Published private(set) var result: (measurement: Speaker3DMeasurement, design: CrosstalkCancellerDesign)?
    @Published private(set) var savedReference: Speaker3DMeasurementReference?

    let sampleRate: Double
    private let environment: Speaker3DMeasureEnvironment
    private var sessionOpen = false
    private var captureTask: Task<Void, Never>?

    init(environment: Speaker3DMeasureEnvironment, sampleRate: Double) {
        self.environment = environment
        self.sampleRate = sampleRate
    }

    /// 0 to 1 over the two passes.
    var progress: Double { Double(passes.count) / Double(Self.speakers.count) }

    var currentSpeaker: OutputProgramRole? { Self.speakers.indices.contains(passes.count) ? Self.speakers[passes.count] : nil }

    var prompt: String {
        guard let speaker = currentSpeaker else { return "" }
        return "Sit in your listening seat, centered, facing straight ahead, and keep still. Capture \(speaker.displayName) (\(passes.count + 1) of 2)."
    }

    var ears: MeasurementSeatPlan? {
        guard let leftEar, let rightEar else { return nil }
        return try? MeasurementSeatPlan(seats: [leftEar, rightEar])
    }

    /// Why the flow cannot leave the current step, or nil.
    var blocker: String? {
        switch step {
        case .microphones:
            guard let leftEar, let rightEar else { return "Choose a microphone channel for each ear." }
            if leftEar.id == rightEar.id { return "The left and right ear need different channels." }
            // One interface, one clock: the interaural timing must be exact.
            return ears?.mode == .sharedClock ? nil : Speaker3DMeasurementError.invalidMicrophones.errorDescription
        case .capture:
            return currentSpeaker == nil ? nil : "Capture both speakers first."
        case .review:
            return result == nil ? "The canceller could not be designed from this measurement. Measure again." : nil
        case .saved:
            return nil
        }
    }

    func advance() {
        guard !isCapturing, blocker == nil, step == .microphones else { return }
        passes = []
        result = nil
        problem = nil
        step = .capture
    }

    /// From the capture step back to the microphones: drops any pass already taken and releases the device.
    func back() {
        guard step == .capture, !isCapturing else { return }
        releaseSession()
        passes = []
        problem = nil
        lastQuality = nil
        step = .microphones
    }

    // MARK: Capture

    func startCapture() {
        guard captureTask == nil else { return }
        captureTask = Task { [weak self] in
            await self?.capture()
            self?.captureTask = nil
        }
    }

    /// Captures the current speaker. A pass that clips or is too noisy is dropped and offered again; any other failure
    /// leaves the pass where it was. After the second pass the session is released, the four responses are put on one
    /// time base and designed, and the flow moves to the review.
    func capture() async {
        guard step == .capture, !isCapturing, let speaker = currentSpeaker, let ears else { return }
        isCapturing = true
        problem = nil
        defer { isCapturing = false }
        do {
            if !sessionOpen {
                try environment.beginSession()
                sessionOpen = true
            }
            let outcome = try await environment.speakerPass(role: speaker, ears: ears, sampleRate: sampleRate)
            try Task.checkCancellation()
            lastQuality = outcome.quality
            if let message = outcome.quality.problem { problem = message; return }
            passes.append(outcome.pass)
            guard currentSpeaker == nil else { return }
            releaseSession()
            await finish()
        } catch is CancellationError {
            // `cancel()` already released the session and dropped the passes.
        } catch {
            problem = error.localizedDescription
        }
    }

    /// The design runs off the main actor (G13): at 384 kHz it would stall the sheet.
    private func finish() async {
        do {
            let measurement = try Speaker3DMeasurementAssembler.combine(left: passes[0], right: passes[1], sampleRate: sampleRate)
            let design = try await Task.detached(priority: .userInitiated) { try measurement.design() }.value
            try Task.checkCancellation()
            result = (measurement, design)
            step = .review
        } catch is CancellationError {
            // `cancel()` already dropped the passes.
        } catch let refusal as CrosstalkCancellerDesign.Refusal {
            restart(refusal.reason)
        } catch {
            restart(error.localizedDescription)
        }
    }

    /// Both passes go: a measurement that cannot be used is measured again from the left speaker.
    private func restart(_ message: String) {
        passes = []
        result = nil
        problem = message
    }

    /// Ends the flow from any step: stops a pass in flight, releases the device and drops every pass.
    func cancel() {
        captureTask?.cancel()
        captureTask = nil
        releaseSession()
        passes = []
        result = nil
        lastQuality = nil
        problem = nil
        isCapturing = false
        step = .microphones
    }

    private func releaseSession() {
        guard sessionOpen else { return }
        sessionOpen = false
        environment.finishSession()
    }

    // MARK: Review and save

    /// Stores the measurement and returns the reference the caller gives the settings.
    @discardableResult
    func save() -> Speaker3DMeasurementReference? {
        guard step == .review, let result else { return nil }
        do {
            let reference = try environment.save(result.measurement)
            savedReference = reference
            problem = nil
            step = .saved
            return reference
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }
}

/// The "Measure at my ears…" button's action as a testable function (G12: the hosted-page harness cannot see a plain
/// SwiftUI button). nil when no output device with a rate is selected, which also disables the button.
@MainActor
enum Speaker3DMeasureLauncher {
    static func makeFlow(calibration: MultichannelCalibrationController) -> Speaker3DMeasureFlow? {
        guard let rate = calibration.engine.selectedOutputDevice?.nominalSampleRate, rate > 0 else { return nil }
        return Speaker3DMeasureFlow(
            environment: Speaker3DLiveMeasureEnvironment(
                calibration: calibration, store: calibration.engine.speaker3DRuntime.measurementStore),
            sampleRate: rate)
    }
}

/// The real-transport environment: speaker passes go through the multichannel calibration route (the user's speaker
/// arrangement and the physical channel of each front speaker) and the E11 multi-microphone runner.
@MainActor
final class Speaker3DLiveMeasureEnvironment: Speaker3DMeasureEnvironment {
    typealias Transport = (_ pass: MultichannelSeatPass) -> MultiMicTransportFactory

    private let calibration: MultichannelCalibrationController
    private let store: Speaker3DMeasurementStore
    private let transport: Transport
    private var sessionOpen = false

    init(
        calibration: MultichannelCalibrationController, store: Speaker3DMeasurementStore,
        transport: @escaping Transport = { pass in
            MultichannelCalibrationTransport.multiMicFactory(
                routePlan: pass.routePlan, outputs: pass.outputs, program: pass.program,
                physicalOutputChannelIndex: pass.physicalOutputChannel, referenceProgram: pass.referenceProgram,
                outputSweepSamples: pass.outputSweepSamples)
        }
    ) {
        self.calibration = calibration
        self.store = store
        self.transport = transport
    }

    func beginSession() throws {
        try calibration.beginExternalPass()
        sessionOpen = true
    }

    func finishSession() {
        guard sessionOpen else { return }
        sessionOpen = false
        calibration.endExternalPass()
    }

    func speakerPass(
        role: OutputProgramRole, ears: MeasurementSeatPlan, sampleRate: Double
    ) async throws -> (pass: Speaker3DSpeakerPass, quality: BRIRPassQuality) {
        let pass = try calibration.prepareSeatPass(for: .speaker(role))
        guard abs(pass.sampleRate - sampleRate) < 0.5 else { throw Speaker3DMeasurementError.sampleRateChanged }
        let frontLeft = role == .frontLeft ? pass : try calibration.prepareSeatPass(for: .speaker(.frontLeft))
        let layout = try Speaker3DMeasurementCapture.layout(
            role: role, pass: pass, frontLeftChannel: frontLeft.physicalOutputChannel)
        var result = try await Speaker3DMeasurementCapture.run(
            ears: ears, timing: layout.timing, program: layout.program, sampleRate: sampleRate,
            dropouts: calibration.microphone.dropoutWatcher, makeTransport: transport(layout.pass))
        // E39 S6b: the passes meet on the front-left chirp, so only the offset between the two speakers' devices is left.
        let offset = pass.offset.relative(to: frontLeft.offset)
        result.pass.referenceArrivalFrames += offset.offsetSeconds * sampleRate
        result.quality.appendWarning(offset.warning)
        return result
    }

    func save(_ measurement: Speaker3DMeasurement) throws -> Speaker3DMeasurementReference {
        try store.save(measurement)
    }
}
