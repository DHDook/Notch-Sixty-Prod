import SwiftUI

// E30 S4 (`e30.everyday`): "Level at your seat" in the setup's Level step. Stores what the calibrated microphone reads while
// the Level noise plays, for the loudness contour's Calibrated Level and the estimate on Meters.

/// Why the level cannot be stored yet, in the order the section asks for things.
enum SeatLevelCaptureBlock: Equatable {
    case noMicrophone, notCalibrated, amplifierNotConfirmed, noiseStopped, bassOnlyChannel, volumeUnknown, severalOutputs, settling, noReading

    var text: String {
        switch self {
        case .noMicrophone: "Choose a microphone first."
        case .notCalibrated:
            "The microphone needs an absolute calibration: put an acoustic calibrator on it, or import a calibration file with a Sensitivity line in dBFS. A Sens Factor line is not enough, because it does not say what the level is relative to."
        case .amplifierNotConfirmed: "Confirm that your amplifier volume stays where it is."
        case .noiseStopped: "Play the noise at a comfortable listening level."
        case .bassOnlyChannel: "Choose a full-range channel, or All channels without the bass-only channel."
        case .volumeUnknown: "This output does not report its volume in decibels, so the level at your seat cannot be followed."
        case .severalOutputs: AudioIOEngine.severalOutputsSeatLevelNote
        case .settling: "Waiting for a steady reading…"
        case .noReading: "The meter is not reading yet."
        }
    }
}

/// Gathers the inputs of one seat level reading. The maths is the core's.
@MainActor
final class SeatLevelSetupModel: ObservableObject {
    /// The noise, level, channel, volume and microphone must stay put this long: the output's short-term loudness is a 3 s
    /// window and the meter's slow reading has a 1 s time constant.
    static let settleSeconds = 4.0
    static let calibratorSeconds = 3.0

    /// What a reading depends on; any change starts the settling again.
    private struct Conditions: Equatable {
        var noisePlaying: Bool
        var levelDB: Double
        var target: SignalGeneratorLaneSelection
        var input: MeasurementInputKey?
        var outputUID: String?
        var deviceVolumeDB: Double?
        var softwareVolume: MasterVolumeConfiguration
        var calibration: AbsoluteMicrophoneCalibration?
        /// The output loudness is measured only while the window can be seen, so its return settles again.
        var windowVisible: Bool
    }

    let model: SystemSetupFlowModel
    @Published private(set) var block: SeatLevelCaptureBlock? = .noMicrophone
    @Published private(set) var calibrating = false
    @Published private(set) var message: String?
    /// Test seams: the clock, the meter's C-weighted reading and the running graph's output loudness.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var reading: (() -> Double?)?
    var liveLUFS: (() -> Double?)?

    private var conditions: Conditions?
    private var settledSince: TimeInterval = 0
    /// E23 (G134): held only while the window can be seen; nil while the page is closed.
    private var demand: VisibleAnalysisDemand?
    private var appliedSensitivity: Double?

    init(model: SystemSetupFlowModel) { self.model = model }

    private var engine: AudioIOEngine { model.engine }
    private var monitor: MeasurementInputMonitor { model.levelMonitor }

    var input: MeasurementInputKey? {
        model.microphone.selectedInputDevice.map { MeasurementInputKey(uid: $0.uid, channel: model.microphone.selectedInputChannelIndex) }
    }
    var stored: SeatLevelCalibration? { engine.seatLevelCalibration }

    /// "My amplifier volume stays where it is" (Q6). Kept with the stored record; before there is one, for this window.
    @Published private var confirmedBeforeStoring = false
    var amplifierVolumeFixed: Bool {
        get { stored?.amplifierVolumeFixed ?? confirmedBeforeStoring }
        set {
            confirmedBeforeStoring = newValue
            if var record = stored {
                record.amplifierVolumeFixed = newValue
                engine.setSeatLevelCalibration(record)
            }
            refresh()
        }
    }

    // MARK: - Page life

    func begin() {
        // The running graph measures its output loudness only while somebody asks for it.
        if demand == nil {
            demand = VisibleAnalysisDemand(
                ledger: ProductionMetersView.analysisDemandLedger(for: engine),
                mask: UInt32(N60_ANALYSIS_DEMAND_STEREO) | ProductionAnalysisDemand.loudness)
        }
        refresh()
    }

    func end() {
        demand?.release()
        demand = nil
    }

    /// Called four times a second while the section shows.
    func refresh() {
        followMicrophone()
        let visible = ProductionMeterHub.shared(for: engine).isWindowVisible
        demand?.follow(visible: visible)
        let current = Conditions(
            noisePlaying: model.noiseIsPlaying, levelDB: model.level.levelDB, target: model.level.target, input: input,
            outputUID: engine.selectedOutputDevice?.uid, deviceVolumeDB: engine.seatDeviceVolumeDB,
            softwareVolume: engine.masterVolumeConfiguration, calibration: monitor.absoluteCalibration,
            windowVisible: visible)
        if current != conditions {
            conditions = current
            settledSince = now()
        }
        let next = captureBlock()
        if next != block { block = next }
    }

    /// A calibration belongs to one microphone channel: another one drops it, and a file with a sensitivity line sets it. An
    /// acoustic calibrator beats the file.
    private func followMicrophone() {
        if let held = monitor.absoluteCalibration, held.input != input {
            monitor.setCalibration(offsetDB: nil)
            appliedSensitivity = nil
        }
        let sensitivity = input == nil ? nil : model.microphone.microphoneCalibration?.sensitivityDBFS
        if monitor.absoluteCalibration?.source == .acousticCalibrator { return }
        guard sensitivity != appliedSensitivity || (sensitivity != nil) != (monitor.absoluteCalibration != nil) else { return }
        let offset = sensitivity.map(n60_measure_seat_sensitivity_offset_db)
        monitor.setCalibration(offsetDB: offset, input: input)
        appliedSensitivity = sensitivity
    }

    private var isBassOnly: Bool {
        if model.level.targetIsLFE { return true }
        if case .allProgram(let includeLFE) = model.level.target { return includeLFE && model.noiseChannels.contains(where: \.isLFE) }
        return false
    }

    private var currentReading: Double? { reading?() ?? monitor.reading?.slowDB }

    private func captureBlock() -> SeatLevelCaptureBlock? {
        guard input != nil else { return .noMicrophone }
        guard monitor.absoluteCalibration?.input == input else { return .notCalibrated }
        guard amplifierVolumeFixed else { return .amplifierNotConfirmed }
        guard engine.otherSetupOutputs.isEmpty else { return .severalOutputs }
        guard engine.seatDeviceVolumeDB != nil else { return .volumeUnknown }
        guard model.noiseIsPlaying else { return .noiseStopped }
        guard !isBassOnly else { return .bassOnlyChannel }
        guard now() - settledSince >= Self.settleSeconds else { return .settling }
        guard currentReading != nil else { return .noReading }
        return nil
    }

    // MARK: - Actions

    /// Takes the acoustic calibrator's tone as `level` dB SPL after three steady seconds.
    func calibrate(toCalibratorLevel level: Double) {
        guard !calibrating, let input else { return }
        guard !model.noiseIsPlaying else { message = "Stop the noise before you calibrate the microphone."; return }
        model.startLevelMeter()
        guard monitor.isRunning else { message = monitor.lastError ?? "The meter could not start."; return }
        message = nil
        calibrating = true
        monitor.resetReadings()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.calibratorSeconds))
            guard let self else { return }
            self.calibrating = false
            guard self.input == input, !self.model.noiseIsPlaying, let reading = self.monitor.reading else {
                self.message = "The microphone changed while it was being calibrated. Try again."
                return
            }
            guard abs(reading.fastDB - reading.leqDB) <= 1 else {
                self.message = "The tone was not steady. Seat the calibrator on the microphone, switch it on and try again."
                return
            }
            self.monitor.calibrate(toReferenceSPL: level, input: input)
        }
    }

    /// Stores the reading for this output. Returns false (with a message) when it cannot be used.
    @discardableResult
    func store() -> Bool {
        refresh()
        if let block { message = block.text; return false }
        guard let spl = currentReading, let lufs = stimulusLUFS, let volume = engine.seatDeviceVolumeDB,
              let device = model.microphone.selectedInputDevice, let calibration = monitor.absoluteCalibration else {
            message = "The loudness of the noise is not known yet. Let it play a few seconds longer."
            return false
        }
        let record = SeatLevelCalibration(
            splDB: spl, stimulusLUFS: lufs, deviceVolumeDB: volume, microphoneUID: device.uid, microphoneName: device.name,
            absoluteSource: calibration.source, amplifierVolumeFixed: true, date: Date())
        guard record.usableOffsetDB != nil else {
            message = "The reading of \(String(format: "%.0f", spl)) dB is not plausible for this noise. Check the microphone's calibration and its gain."
            return false
        }
        engine.setSeatLevelCalibration(record)
        message = nil
        return true
    }

    func forget() {
        engine.setSeatLevelCalibration(nil)
        confirmedBeforeStoring = false
        refresh()
    }

    /// Loudness of the noise at the output: the running graph's own short-term reading, or, with playback idle, what the
    /// level session's generator plays (it applies no volume and no speaker trims).
    var stimulusLUFS: Double? {
        if engine.lifecycleState != .idle {
            return liveLUFS?() ?? engine.productionAnalysisSnapshot().loudnessOutput?.shortTerm
        }
        let environment = EngineLevelSessionEnvironment(engine: engine, profiles: model.profiles, microphone: model.microphone)
        guard let request = try? environment.makeRequest() else { return nil }
        let roles = request.routePlan.programLayout.roles
        guard let mask = model.level.target.mask(
            laneCount: roles.count, lfeLane: roles.firstIndex(of: .lowFrequencyEffects)) else { return nil }
        let weights = LoudnessChannelPosition.positions(for: roles).enumerated()
            .filter { mask >> UInt64($0.offset) & 1 == 1 }.map(\.element.weight)
        let settings = model.level.generatorSettings(sampleRate: request.sampleRate)
        let lufs = n60_measure_band_pink_lufs(
            request.sampleRate, settings.lowHz, settings.highHz, settings.levelDB, weights, UInt32(weights.count))
        return lufs.isFinite ? lufs : nil
    }
}

struct SystemSetupSeatLevelSection: View {
    @StateObject private var seat: SeatLevelSetupModel
    @ObservedObject private var model: SystemSetupFlowModel
    @ObservedObject private var monitor: MeasurementInputMonitor

    init(model: SystemSetupFlowModel) {
        self.init(seat: SeatLevelSetupModel(model: model))
    }

    init(seat: SeatLevelSetupModel) {
        _seat = StateObject(wrappedValue: seat)
        _model = ObservedObject(wrappedValue: seat.model)
        _monitor = ObservedObject(wrappedValue: seat.model.levelMonitor)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Divider()
            Text("Level at your seat").font(DesignType.sectionTitle.font)
            caption("Optional. With a calibrated microphone at your main seat, Notch Sixty can estimate how loud playback is there. Meters shows the estimate, and Loudness Compensation can use it as Calibrated Level. It is not a sound level meter and does not track exposure.")
            Text(calibrationStatus).font(DesignType.label.font)
                .accessibilityIdentifier("setup.seatLevel.microphone")
            row {
                Button("Calibrator reads 94 dB") { seat.calibrate(toCalibratorLevel: 94) }
                Button("Calibrator reads 114 dB") { seat.calibrate(toCalibratorLevel: 114) }
                if seat.calibrating { Text("Listening to the calibrator…").foregroundStyle(.secondary) }
            }
            .disabled(seat.calibrating || seat.input == nil || model.noiseIsPlaying)
            Toggle("My amplifier volume stays where it is", isOn: Binding(
                get: { seat.amplifierVolumeFixed }, set: { seat.amplifierVolumeFixed = $0 }))
                .accessibilityIdentifier("setup.seatLevel.amplifier")
            row {
                Button("Store the level at my seat") { seat.store() }
                    .disabled(seat.block != nil)
                    .accessibilityIdentifier("setup.seatLevel.store")
                if let stored = seat.stored {
                    Text(Self.summary(stored)).monospacedDigit()
                    Button("Forget") { seat.forget() }.accessibilityIdentifier("setup.seatLevel.forget")
                }
            }
            if let text = seat.message ?? seat.block?.text { caption(text) }
        }
        .task {
            seat.begin()
            while !Task.isCancelled {
                seat.refresh()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onDisappear { seat.end() }
    }

    private var calibrationStatus: String {
        guard let held = monitor.absoluteCalibration, held.input == seat.input else { return "Microphone level: not calibrated" }
        switch held.source {
        case .acousticCalibrator: return "Microphone level: set with an acoustic calibrator"
        case .calibrationFile: return "Microphone level: from the calibration file. It holds only at the input gain the file was made with, and can be up to 3 dB out because files define full scale in two ways. An acoustic calibrator avoids both."
        }
    }

    static func summary(_ record: SeatLevelCalibration) -> String {
        "Stored \(String(format: "%.1f", record.splDB)) dB(C), \(record.date.formatted(date: .abbreviated, time: .omitted))"
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let content = content()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignSpacing.m.pt) { content }
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { content }
        }
    }
}
