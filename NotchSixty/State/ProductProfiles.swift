import Combine
import Foundation

enum ProductProfileOrigin: String, Codable, Sendable {
    case factory
    case user
}

struct ContentPresetState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var stereoEQ: StereoEQConfiguration
    var inputPreampDB: Double
    var headroomAttenuationDB: Double
    var dynamics: DynamicsConfiguration
    var audioUnitRack: AudioUnitRackConfiguration
    /// E27 S3a: auto preamp toggle and the user's trim. Absent in older profiles: off and 0 dB.
    var autoPreampEnabled: Bool
    var preampTrimDB: Double

    init(
        schemaVersion: Int = ContentPresetState.currentSchemaVersion,
        stereoEQ: StereoEQConfiguration = StereoEQConfiguration(),
        inputPreampDB: Double = 0,
        headroomAttenuationDB: Double = 0,
        dynamics: DynamicsConfiguration = DynamicsConfiguration(),
        audioUnitRack: AudioUnitRackConfiguration = AudioUnitRackConfiguration(),
        autoPreampEnabled: Bool = false,
        preampTrimDB: Double = 0
    ) {
        self.schemaVersion = schemaVersion
        self.autoPreampEnabled = autoPreampEnabled
        self.preampTrimDB = preampTrimDB
        self.stereoEQ = stereoEQ
        self.inputPreampDB = inputPreampDB
        self.headroomAttenuationDB = headroomAttenuationDB
        self.dynamics = dynamics
        self.audioUnitRack = audioUnitRack
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case stereoEQ
        case inputPreampDB
        case headroomAttenuationDB
        case dynamics
        case audioUnitRack
        case autoPreampEnabled
        case preampTrimDB
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        autoPreampEnabled = try values.decodeIfPresent(Bool.self, forKey: .autoPreampEnabled) ?? false
        preampTrimDB = try values.decodeIfPresent(Double.self, forKey: .preampTrimDB) ?? 0
        stereoEQ = try values.decode(
            StereoEQConfiguration.self,
            forKey: .stereoEQ
        )
        inputPreampDB = try values.decode(
            Double.self,
            forKey: .inputPreampDB
        )
        headroomAttenuationDB = try values.decode(
            Double.self,
            forKey: .headroomAttenuationDB
        )
        dynamics = try values.decode(
            DynamicsConfiguration.self,
            forKey: .dynamics
        )
        audioUnitRack = try values.decodeIfPresent(
            AudioUnitRackConfiguration.self,
            forKey: .audioUnitRack
        ) ?? AudioUnitRackConfiguration()
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(stereoEQ, forKey: .stereoEQ)
        try values.encode(inputPreampDB, forKey: .inputPreampDB)
        try values.encode(
            headroomAttenuationDB,
            forKey: .headroomAttenuationDB
        )
        try values.encode(dynamics, forKey: .dynamics)
        try values.encode(audioUnitRack, forKey: .audioUnitRack)
        try values.encode(autoPreampEnabled, forKey: .autoPreampEnabled)
        try values.encode(preampTrimDB, forKey: .preampTrimDB)
    }

    func composingGain(over base: DSPGainConfiguration) -> DSPGainConfiguration {
        var result = base
        result.inputPreampDB = inputPreampDB
        result.headroomAttenuationDB = headroomAttenuationDB
        return result
    }
}

struct ContentPreset: Identifiable, Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var id: UUID
    var name: String
    var origin: ProductProfileOrigin
    var state: ContentPresetState

    init(
        schemaVersion: Int = ContentPreset.currentSchemaVersion,
        id: UUID = UUID(),
        name: String,
        origin: ProductProfileOrigin,
        state: ContentPresetState
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.origin = origin
        self.state = state
    }
}


enum ContentABSlot: String, CaseIterable, Identifiable, Sendable {
    case a
    case b

    var id: String { rawValue }

    var displayName: String {
        rawValue.uppercased()
    }

    var opposite: ContentABSlot {
        self == .a ? .b : .a
    }
}

/// The deliberately narrow state that may participate in instantaneous A/B
/// auditioning. It contains content-facing DSP only. Audio Unit rack topology
/// and every Playback-System / hardware-domain setting are intentionally
/// outside this type.
struct ContentABAuditionState: Equatable, Sendable {
    var stereoEQ: StereoEQConfiguration
    var inputPreampDB: Double
    var headroomAttenuationDB: Double
    var dynamics: DynamicsConfiguration

    init(
        stereoEQ: StereoEQConfiguration,
        inputPreampDB: Double,
        headroomAttenuationDB: Double,
        dynamics: DynamicsConfiguration
    ) {
        self.stereoEQ = stereoEQ
        self.inputPreampDB = inputPreampDB
        self.headroomAttenuationDB = headroomAttenuationDB
        self.dynamics = dynamics
    }

    init(contentState: ContentPresetState) {
        self.init(
            stereoEQ: contentState.stereoEQ,
            inputPreampDB: contentState.inputPreampDB,
            headroomAttenuationDB: contentState.headroomAttenuationDB,
            dynamics: contentState.dynamics
        )
    }

    /// Reconstitutes the safe audition subset over the *current* content
    /// state. The current Audio Unit rack is retained rather than captured or
    /// silently replaced by an A/B snapshot.
    func merging(into current: ContentPresetState) -> ContentPresetState {
        var result = current
        result.stereoEQ = stereoEQ
        result.inputPreampDB = inputPreampDB
        result.headroomAttenuationDB = headroomAttenuationDB
        result.dynamics = dynamics
        return result
    }
}

enum ContentABSystemCompatibility: Equatable, Sendable {
    case ready
    case playbackSystemChanged
    case playbackSystemStateChanged

    var isReady: Bool {
        self == .ready
    }
}

/// Pins the Playback System identity and exact system-domain state that was
/// present when an A/B snapshot was captured. A later audition must fail
/// closed if either changes; A/B is never authority to alter this boundary.
struct ContentABSystemBoundary: Equatable, Sendable {
    var selectedSystemProfileID: UUID?
    var systemState: PlaybackSystemState

    func compatibility(
        currentSystemProfileID: UUID?,
        currentSystemState: PlaybackSystemState
    ) -> ContentABSystemCompatibility {
        guard currentSystemProfileID == selectedSystemProfileID else {
            return .playbackSystemChanged
        }
        guard currentSystemState == systemState else {
            return .playbackSystemStateChanged
        }
        return .ready
    }
}

struct ContentABSnapshot: Identifiable, Equatable, Sendable {
    let id: UUID
    let capturedAt: Date
    let sourceContentPresetID: UUID?
    let sourceContentPresetName: String
    let loudnessReferenceLUFS: Double?
    let auditionState: ContentABAuditionState
    let systemBoundary: ContentABSystemBoundary

    init(
        id: UUID = UUID(),
        capturedAt: Date = Date(),
        sourceContentPresetID: UUID?,
        sourceContentPresetName: String,
        loudnessReferenceLUFS: Double? = nil,
        auditionState: ContentABAuditionState,
        systemBoundary: ContentABSystemBoundary
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.sourceContentPresetID = sourceContentPresetID
        self.sourceContentPresetName = sourceContentPresetName
        self.loudnessReferenceLUFS = loudnessReferenceLUFS
        self.auditionState = auditionState
        self.systemBoundary = systemBoundary
    }
}


struct ContentABLoudnessMatchPlan: Equatable, Sendable {
    static let maximumAttenuationDB = 12.0

    let referenceLUFS: Double
    let attenuationA_DB: Double
    let attenuationB_DB: Double

    static func make(
        aLUFS: Double?,
        bLUFS: Double?
    ) -> ContentABLoudnessMatchPlan? {
        guard let aLUFS, let bLUFS,
              aLUFS.isFinite, bLUFS.isFinite,
              aLUFS > -60, bLUFS > -60,
              aLUFS < 6, bLUFS < 6 else {
            return nil
        }

        // Never boost a side to create a perceptual advantage or spend
        // headroom. The quieter measured side becomes the reference and only
        // the louder side is attenuated, with a conservative bound.
        let reference = min(aLUFS, bLUFS)
        let a = max(reference - aLUFS, -maximumAttenuationDB)
        let b = max(reference - bLUFS, -maximumAttenuationDB)
        return ContentABLoudnessMatchPlan(
            referenceLUFS: reference,
            attenuationA_DB: min(a, 0),
            attenuationB_DB: min(b, 0)
        )
    }

    func attenuation(for slot: ContentABSlot) -> Double {
        slot == .a ? attenuationA_DB : attenuationB_DB
    }
}

/// E33 S18 (G38): a preset switch while EQ slot B differs from A needs a choice first.
enum EQSlotChoiceError: Error, LocalizedError, Equatable {
    case choiceRequired

    var errorDescription: String? {
        "Choose Keep A or Keep B in the Equalizer compare bar before switching presets."
    }
}

enum ContentABComparisonError: Error, LocalizedError, Equatable {
    case eqComparisonActive
    case emptySlot(ContentABSlot)
    case playbackSystemChanged
    case playbackSystemStateChanged
    case restoreBoundaryChanged

    var errorDescription: String? {
        switch self {
        case .eqComparisonActive:
            return "Keep an EQ slot (A or B) on the Equalizer page before starting a content A/B comparison."
        case .emptySlot(let slot):
            return "Capture \(slot.displayName) before auditioning it."
        case .playbackSystemChanged:
            return "A/B is blocked because the selected Playback System changed after capture."
        case .playbackSystemStateChanged:
            return "A/B is blocked because the Playback System state changed after capture."
        case .restoreBoundaryChanged:
            return "The pre-A/B state was not restored because the Playback System changed during comparison."
        }
    }
}

/// PR113B Slice 1 is capture/validation only. This controller intentionally
/// has no live-audio apply or switch method. Slice 2 will add the click-free
/// executor only after the snapshot safety boundary is regression-locked.
@MainActor
final class ContentABComparisonController: ObservableObject {
    private let profiles: ProductProfileController

    @Published private(set) var snapshotA: ContentABSnapshot?
    @Published private(set) var snapshotB: ContentABSnapshot?
    @Published private(set) var activeSlot: ContentABSlot?
    @Published private(set) var sessionBaseline: ContentABAuditionState?
    @Published private(set) var sessionBoundary: ContentABSystemBoundary?
    @Published private(set) var isSwitching = false
    @Published var levelMatchingEnabled = false
    @Published private(set) var lastErrorDescription: String?

    /// The live restore stage's average lift in dB, nil when the module is off or no graph renders. Tests inject a fake.
    var restoreAverageLiftDB: () -> Double?

    init(profiles: ProductProfileController) {
        self.profiles = profiles
        self.restoreAverageLiftDB = { [weak profiles] in
            guard let reading = profiles?.engine.restoreReading() else { return nil }
            return Double(reading.averageLiftDB)
        }
        // E27 S3b: EQ A/B and content A/B are mutually exclusive.
        profiles.eqComparison.contentABActive = { [weak self] in
            guard let self else { return false }
            return self.activeSlot != nil || self.sessionBaseline != nil
        }
    }

    var loudnessMatchPlan: ContentABLoudnessMatchPlan? {
        ContentABLoudnessMatchPlan.make(
            aLUFS: snapshotA?.loudnessReferenceLUFS,
            bLUFS: snapshotB?.loudnessReferenceLUFS
        )
    }

    var levelMatchingAvailable: Bool {
        loudnessMatchPlan != nil
    }

    func snapshot(for slot: ContentABSlot) -> ContentABSnapshot? {
        switch slot {
        case .a: return snapshotA
        case .b: return snapshotB
        }
    }

    func capture(_ slot: ContentABSlot) {
        let snapshot = ContentABSnapshot(
            sourceContentPresetID: profiles.selectedContentPresetID,
            sourceContentPresetName: profiles.selectedContentPresetName,
            loudnessReferenceLUFS: currentLoudnessReferenceLUFS(),
            auditionState: ContentABAuditionState(
                contentState: profiles.captureContentState()
            ),
            systemBoundary: ContentABSystemBoundary(
                selectedSystemProfileID: profiles.selectedSystemProfileID,
                systemState: profiles.captureSystemState()
            )
        )

        switch slot {
        case .a: snapshotA = snapshot
        case .b: snapshotB = snapshot
        }

        if loudnessMatchPlan == nil {
            levelMatchingEnabled = false
        }
        activeSlot = nil
        lastErrorDescription = nil
    }

    func clear(_ slot: ContentABSlot) {
        switch slot {
        case .a: snapshotA = nil
        case .b: snapshotB = nil
        }
        if activeSlot == slot {
            activeSlot = nil
        }
        if loudnessMatchPlan == nil {
            levelMatchingEnabled = false
        }
        lastErrorDescription = nil
    }

    func clearAll() {
        snapshotA = nil
        snapshotB = nil
        activeSlot = nil
        sessionBaseline = nil
        sessionBoundary = nil
        levelMatchingEnabled = false
        lastErrorDescription = nil
    }

    func swapSnapshots() {
        let previousA = snapshotA
        snapshotA = snapshotB
        snapshotB = previousA

        if let activeSlot {
            self.activeSlot = activeSlot.opposite
        }
        lastErrorDescription = nil
    }

    func compatibility(for slot: ContentABSlot) -> ContentABSystemCompatibility? {
        guard let snapshot = snapshot(for: slot) else { return nil }
        return snapshot.systemBoundary.compatibility(
            currentSystemProfileID: profiles.selectedSystemProfileID,
            currentSystemState: profiles.captureSystemState()
        )
    }

    func currentContentDiffers(from slot: ContentABSlot) -> Bool? {
        guard let snapshot = snapshot(for: slot) else { return nil }
        return ContentABAuditionState(
            contentState: profiles.captureContentState()
        ) != snapshot.auditionState
    }

    func audition(_ slot: ContentABSlot) async {
        guard !isSwitching else { return }
        do {
            try validate(slot)
            guard let snapshot = snapshot(for: slot) else {
                throw ContentABComparisonError.emptySlot(slot)
            }

            if sessionBaseline == nil {
                sessionBaseline = ContentABAuditionState(
                    contentState: profiles.captureContentState()
                )
                sessionBoundary = ContentABSystemBoundary(
                    selectedSystemProfileID: profiles.selectedSystemProfileID,
                    systemState: profiles.captureSystemState()
                )
            }

            let matchAttenuation =
                levelMatchingEnabled
                ? (loudnessMatchPlan?.attenuation(for: slot) ?? 0)
                : 0

            isSwitching = true
            // E38 S24 (G90): the side's EQ FIR designs off the main actor; a newer EQ change made meanwhile wins.
            let engine = profiles.engine
            let request = engine.beginEQOffMainRequest(editBase: nil)
            defer { engine.endEQOffMainRequest(request) }
            try await engine.prepareEQFIRForApplyOffMain(rendering: snapshot.auditionState.stereoEQ)
            guard engine.isCurrentEQOffMainRequest(request) else {
                isSwitching = false
                return
            }
            try engine.transitionContentAuditionState(
                snapshot.auditionState,
                additionalInputAttenuationDB: matchAttenuation
            )
            activeSlot = slot
            lastErrorDescription = nil

            // The transport transition is 8 ms down + 8 ms up. Keep UI
            // switching locked slightly longer so a second FIR preparation
            // cannot race the in-flight structural transition.
            try? await Task.sleep(nanoseconds: 25_000_000)
            isSwitching = false
        } catch {
            isSwitching = false
            lastErrorDescription = error.localizedDescription
        }
    }

    func endAudition(restoringBaseline: Bool = true) async {
        guard !isSwitching else { return }

        defer {
            activeSlot = nil
            sessionBaseline = nil
            sessionBoundary = nil
            isSwitching = false
        }

        guard restoringBaseline,
              let baseline = sessionBaseline,
              let boundary = sessionBoundary else {
            lastErrorDescription = nil
            return
        }

        let compatibility = boundary.compatibility(
            currentSystemProfileID: profiles.selectedSystemProfileID,
            currentSystemState: profiles.captureSystemState()
        )
        guard compatibility.isReady else {
            lastErrorDescription =
                ContentABComparisonError.restoreBoundaryChanged.localizedDescription
            return
        }

        do {
            isSwitching = true
            // E38 S24 (G90): the baseline's EQ FIR designs off the main actor first. The restore always applies (it is
            // never superseded), so ending the session always returns to the baseline.
            let engine = profiles.engine
            try await engine.prepareEQFIRForApplyOffMain(rendering: baseline.stereoEQ)
            try engine.transitionContentAuditionState(
                baseline,
                additionalInputAttenuationDB: 0
            )
            try? await Task.sleep(nanoseconds: 25_000_000)
            lastErrorDescription = nil
        } catch {
            lastErrorDescription = error.localizedDescription
        }
    }

    func clearError() {
        lastErrorDescription = nil
    }

    private func validate(_ slot: ContentABSlot) throws {
        if profiles.eqComparison.isComparing { throw ContentABComparisonError.eqComparisonActive }
        guard snapshot(for: slot) != nil else {
            throw ContentABComparisonError.emptySlot(slot)
        }
        switch compatibility(for: slot) {
        case .ready:
            return
        case .playbackSystemChanged:
            throw ContentABComparisonError.playbackSystemChanged
        case .playbackSystemStateChanged:
            throw ContentABComparisonError.playbackSystemStateChanged
        case .none:
            throw ContentABComparisonError.emptySlot(slot)
        }
    }

    private func currentLoudnessReferenceLUFS() -> Double? {
        guard profiles.engine.lifecycleState == .running,
              let diagnostics =
                profiles.engine.diagnosticsSnapshot().renderKernelDiagnostics
        else {
            return nil
        }
        let value = Double(diagnostics.loudnessShortTermLUFS)
        guard value.isFinite, value > -60, value < 6 else {
            return nil
        }
        return Self.loudnessReference(
            shortTermLUFS: value, restoreAverageLiftDB: restoreAverageLiftDB()
        )
    }

    /// E38 S15 (I7 point 7): the loudness readback sits upstream of the Transients & Contrast stage, so a side with that
    /// module on is louder than the readback says by the stage's average lift. nil (module off, no stage) adds nothing.
    nonisolated static func loudnessReference(shortTermLUFS: Double, restoreAverageLiftDB: Double?) -> Double {
        guard let lift = restoreAverageLiftDB, lift.isFinite else { return shortTermLUFS }
        return shortTermLUFS + lift
    }
}

/// E23 S9 (G104, owner ruling 4 Dec 2026): listening symmetry is retired. Profiles and backups saved before it
/// still carry `symmetryBalanceEnabled` and `symmetryBalancePosition`. They are kept only as opaque pass-through
/// values so a re-encoded old backup hashes the same and passes its integrity check; nothing reads them, new state
/// never writes them, and equality ignores them. E35 S2 retires the one-knob crosstalk canceller the same way: the
/// three `crosstalk*` keys are pass-through only (the E35 canceller keeps its own state from S3).
struct PlaybackSystemControlState: Codable, Equatable, Sendable {
    var balance: Double
    var speakerCrossfeedEnabled: Bool
    var speakerCrossfeedAmount: Double
    /// Retired (E35 S2). Pass-through only; never read. Kept in its old place so the encoded key order is unchanged.
    private(set) var crosstalkCancellationEnabled: Bool?
    /// Retired (E35 S2). Pass-through only; never read.
    private(set) var crosstalkCancellationAmount: Double?
    /// Retired (E35 S2). Pass-through only; never read.
    private(set) var crosstalkHeadShadowFrequencyHz: Double?
    var interChannelDelayMs: Double
    /// Retired (G104). Pass-through only; never read.
    private(set) var symmetryBalanceEnabled: Bool?
    /// Retired (G104). Pass-through only; never read.
    private(set) var symmetryBalancePosition: Double?
    /// E14 S2: the system upmix. Optional so profiles saved before S2 decode (nil reads as off, strength 0.5).
    private var upmixEnabledStored: Bool?
    private var upmixStrengthStored: Double?
    /// E38 S27: the Mono switch. Optional so profiles and presets saved before it decode (nil reads as off).
    private var monoOutputStored: Bool?

    var monoOutput: Bool { monoOutputStored ?? false }
    var upmixEnabled: Bool { upmixEnabledStored ?? false }
    var upmixStrength: Double { upmixStrengthStored ?? PlaybackControlConfiguration.defaultUpmixStrength }

    private enum CodingKeys: String, CodingKey {
        case balance, speakerCrossfeedEnabled, speakerCrossfeedAmount, crosstalkCancellationEnabled,
             crosstalkCancellationAmount, crosstalkHeadShadowFrequencyHz, interChannelDelayMs, symmetryBalanceEnabled,
             symmetryBalancePosition
        case upmixEnabledStored = "upmixEnabled"
        case upmixStrengthStored = "upmixStrength"
        case monoOutputStored = "monoOutput"
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.balance == rhs.balance
            && lhs.speakerCrossfeedEnabled == rhs.speakerCrossfeedEnabled
            && lhs.speakerCrossfeedAmount == rhs.speakerCrossfeedAmount
            && lhs.interChannelDelayMs == rhs.interChannelDelayMs
            && lhs.upmixEnabled == rhs.upmixEnabled
            && lhs.upmixStrength == rhs.upmixStrength
            && lhs.monoOutput == rhs.monoOutput
    }

    init(_ playback: PlaybackControlConfiguration = PlaybackControlConfiguration()) {
        balance = playback.balance
        speakerCrossfeedEnabled = playback.speakerCrossfeedEnabled
        speakerCrossfeedAmount = playback.speakerCrossfeedAmount
        interChannelDelayMs = playback.interChannelDelayMs
        upmixEnabledStored = playback.upmixEnabled
        upmixStrengthStored = playback.upmixStrength
        monoOutputStored = playback.monoOutput
    }

    func applying(to base: PlaybackControlConfiguration) -> PlaybackControlConfiguration {
        var result = base
        result.balance = balance
        result.speakerCrossfeedEnabled = speakerCrossfeedEnabled
        result.speakerCrossfeedAmount = speakerCrossfeedAmount
        result.interChannelDelayMs = interChannelDelayMs
        result.upmixEnabled = upmixEnabled
        result.upmixStrength = upmixStrength
        result.monoOutput = monoOutput
        // E38 S27: a profile that turns Mono off must glide out, so the graph keeps the stage once Mono has been on.
        result.monoStageHeld = base.monoStageHeld || base.monoOutput || monoOutput
        return result
    }
}

struct PlaybackSystemState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var associatedOutputUID: String?
    var outputGainDB: Double
    var playback: PlaybackSystemControlState
    var bassManagement: BassManagementConfiguration
    var roomCorrection: RoomCorrectionConfiguration
    var roomCorrectionCalibration: RoomCorrectionCalibrationSummary?
    var outputRouting: MultiOutputRoutingConfiguration?
    var outputDeviceProfile: OutputDeviceProfileConfiguration?
    var headphoneDeviceProfile: HeadphoneDeviceProfileConfiguration?
    /// E13 S10: the list of headphones; `headphoneDeviceProfile` mirrors the selected entry. nil (the default)
    /// leaves the stored profile byte-identical; it is made on first use behind `e13.headphones-page`.
    var headphoneList: HeadphoneList?
    var speakerDriverProcessing: SpeakerDriverProcessingConfiguration?
    var speakerIR: SpeakerIRConfiguration
    var ambientCompensation: AmbientCompensationConfiguration?
    var activeQuietZone: ActiveQuietZoneConfiguration?
    /// E8 S3: source-to-output routing with per-way crossovers. nil (the default) leaves the stored profile
    /// byte-identical; loaded profiles with a legacy physical crossover are migrated on launch (E8 S5).
    var speakerRouting: SpeakerRoutingConfiguration?
    /// E25 S1: outputs and speaker arrangement. nil (the default) leaves the stored profile byte-identical.
    var systemArrangement: SystemArrangement?
    /// E12 S15: the passing verification, the "I moved something" mark and the stamp that decides when the
    /// calibration is out of date. nil (the default) leaves the stored profile byte-identical.
    var calibrationRecord: SystemCalibrationRecord?
    /// E30 S2: how much of the room correction is applied, 0...1, one value per playback system. nil (the default)
    /// is 1 and leaves the stored profile byte-identical. A snapshot restore does not put it back yet (E30 G41).
    var correctionStrength: Double?

    init(
        schemaVersion: Int = PlaybackSystemState.currentSchemaVersion,
        associatedOutputUID: String? = nil,
        outputGainDB: Double = 0,
        playback: PlaybackSystemControlState = PlaybackSystemControlState(),
        bassManagement: BassManagementConfiguration = BassManagementConfiguration(),
        roomCorrection: RoomCorrectionConfiguration = RoomCorrectionConfiguration(),
        roomCorrectionCalibration: RoomCorrectionCalibrationSummary? = nil,
        outputRouting: MultiOutputRoutingConfiguration? = nil,
        outputDeviceProfile: OutputDeviceProfileConfiguration? = nil,
        headphoneDeviceProfile: HeadphoneDeviceProfileConfiguration? = nil,
        headphoneList: HeadphoneList? = nil,
        speakerDriverProcessing: SpeakerDriverProcessingConfiguration? = nil,
        speakerIR: SpeakerIRConfiguration = SpeakerIRConfiguration(),
        ambientCompensation: AmbientCompensationConfiguration? = nil,
        activeQuietZone: ActiveQuietZoneConfiguration? = nil,
        speakerRouting: SpeakerRoutingConfiguration? = nil,
        systemArrangement: SystemArrangement? = nil,
        calibrationRecord: SystemCalibrationRecord? = nil,
        correctionStrength: Double? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.associatedOutputUID = associatedOutputUID
        self.outputGainDB = outputGainDB
        self.playback = playback
        self.bassManagement = bassManagement
        self.roomCorrection = roomCorrection
        self.roomCorrectionCalibration = roomCorrectionCalibration
        self.outputRouting = outputRouting
        self.outputDeviceProfile = outputDeviceProfile
        self.headphoneDeviceProfile = headphoneDeviceProfile
        self.headphoneList = headphoneList
        self.speakerDriverProcessing = speakerDriverProcessing
        self.speakerIR = speakerIR
        self.ambientCompensation = ambientCompensation
        self.activeQuietZone = activeQuietZone
        self.speakerRouting = speakerRouting
        self.systemArrangement = systemArrangement
        self.calibrationRecord = calibrationRecord
        self.correctionStrength = correctionStrength
    }

    /// `correctionStrength` with the default of 1.
    var effectiveCorrectionStrength: Double { correctionStrength ?? 1 }

    func composingGain(over base: DSPGainConfiguration) -> DSPGainConfiguration {
        var result = base
        result.outputGainDB = outputGainDB
        return result
    }
}

struct PlaybackSystemProfile: Identifiable, Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var id: UUID
    var name: String
    var state: PlaybackSystemState
    /// E29 S2: the profile keeps only the ID of its room model; the model and its IRs live in `RoomModelStore`.
    var roomModelID: UUID?
    /// E39 S6i (G106): what each tweeter's high-pass is compared with, so several small steps cannot pass an octave
    /// without a question over a relaunch. No setting: neither shown nor restored. nil in older files.
    var highPassReferences: [StoredHighPassReference]?

    init(
        schemaVersion: Int = PlaybackSystemProfile.currentSchemaVersion,
        id: UUID = UUID(),
        name: String,
        state: PlaybackSystemState,
        roomModelID: UUID? = nil,
        highPassReferences: [StoredHighPassReference]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.state = state
        self.roomModelID = roomModelID
        self.highPassReferences = highPassReferences
    }
}


struct PlaybackSystemHardwareMappingRequirement:
    Identifiable, Codable, Equatable, Sendable {
    var systemProfileID: UUID
    var importedDeviceUIDs: [String]
    var createdAt: Date

    var id: UUID { systemProfileID }

    init(
        systemProfileID: UUID,
        importedDeviceUIDs: [String],
        createdAt: Date = Date()
    ) {
        self.systemProfileID = systemProfileID
        self.importedDeviceUIDs = Array(Set(importedDeviceUIDs))
            .sorted()
        self.createdAt = createdAt
    }
}

struct ProductProfileBackupSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var contentPresets: [ContentPreset]
    var systemProfiles: [PlaybackSystemProfile]
    var selectedContentPresetID: UUID?
    var selectedSystemProfileID: UUID?
    var hardwareMappingRequirements:
        [PlaybackSystemHardwareMappingRequirement] = []
    /// E15 S1: output-to-system bindings. Optional so older backups decode.
    var outputBindings: OutputProfileBindings?
    /// E39 S6d: as in the profile archive; nil in older backups.
    var storesCrossovers: Bool?
    /// E39 S6c (G123): the measured offsets between output devices; nil in older backups.
    var deviceOffsets: DeviceOffsetTable?

    func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw ProductProfileError.persistenceVersion(schemaVersion)
        }
        guard contentPresets.allSatisfy({
            $0.schemaVersion == ContentPreset.currentSchemaVersion
                && $0.state.schemaVersion
                    == ContentPresetState.currentSchemaVersion
        }) else {
            throw ProductProfileError.persistenceVersion(schemaVersion)
        }
        guard systemProfiles.allSatisfy({
            $0.schemaVersion == PlaybackSystemProfile.currentSchemaVersion
                && $0.state.schemaVersion
                    == PlaybackSystemState.currentSchemaVersion
        }) else {
            throw ProductProfileError.persistenceVersion(schemaVersion)
        }
        guard Set(contentPresets.map(\.id)).count
                == contentPresets.count,
              Set(systemProfiles.map(\.id)).count
                == systemProfiles.count,
              Set(hardwareMappingRequirements.map(\.systemProfileID))
                .count == hardwareMappingRequirements.count else {
            throw ProductProfileError.invalidBackupSnapshot
        }
        if let selectedContentPresetID,
           !contentPresets.contains(where: {
               $0.id == selectedContentPresetID
           }) {
            throw ProductProfileError.invalidBackupSnapshot
        }
        if let selectedSystemProfileID,
           !systemProfiles.contains(where: {
               $0.id == selectedSystemProfileID
           }) {
            throw ProductProfileError.invalidBackupSnapshot
        }
        guard hardwareMappingRequirements.allSatisfy({
            requirement in
            systemProfiles.contains {
                $0.id == requirement.systemProfileID
            }
        }) else {
            throw ProductProfileError.invalidBackupSnapshot
        }
    }
}

extension PlaybackSystemState {
    var referencedHardwareDeviceUIDs: Set<String> {
        var result = Set<String>()

        func include(_ value: String?) {
            guard let value else { return }
            let trimmed = value.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !trimmed.isEmpty {
                result.insert(trimmed)
            }
        }

        include(associatedOutputUID)

        if let routing = outputRouting {
            include(routing.referenceDeviceUID)
            for route in routing.routes {
                include(route.destination.deviceUID)
            }
        }

        // E39 S6d: a crossover restored from a backup names its outputs too, so a missing one asks for mapping.
        if let routing = speakerRouting, routing.enabled {
            for endpoint in routing.outputEndpoints { include(endpoint.deviceUID) }
        }

        if let outputProfile = outputDeviceProfile {
            include(outputProfile.referenceDeviceUID)
            result.formUnion(outputProfile.requiredDeviceUIDs)
        }

        if let headphone = headphoneDeviceProfile {
            include(headphone.outputDeviceUID)
            include(headphone.programSourceDeviceUID)
        }

        return result
    }
}


struct ProductProfileRestoreReport: Equatable, Sendable {
    var hardwareMappingRequiredSystemIDs: [UUID]
    /// E39 S6f (G78): what to tell the user when a crossover did not come back; the banner shows it too.
    var crossoverNotice: String? = nil

    var hardwareMappingRequiredCount: Int {
        hardwareMappingRequiredSystemIDs.count
    }
}

enum ProductProfileError: Error, LocalizedError {
    case outputChangeRequiresIdle(profile: String)
    case persistenceVersion(Int)
    case roomCorrectionCalibrationVersion(Int)
    case selectedSystemProfileRequired
    case invalidBackupSnapshot
    case backupRestoreRequiresIdle
    case hardwareMappingRequired(profile: String)
    case systemCannotReload(profile: String)

    var errorDescription: String? {
        switch self {
        case .outputChangeRequiresIdle(let profile):
            return "Stop processing before selecting \(profile); it is associated with a different output device."
        case .persistenceVersion(let version):
            return "Saved profile data uses unsupported schema version \(version)."
        case .roomCorrectionCalibrationVersion(let version):
            return "Room-correction calibration metadata uses unsupported schema version \(version)."
        case .selectedSystemProfileRequired:
            return "Select a Playback System before changing this."
        case .invalidBackupSnapshot:
            return "The backup contains invalid or internally inconsistent profile data."
        case .backupRestoreRequiresIdle:
            return "Stop audio processing before restoring a Notch Sixty backup."
        case .systemCannotReload(let profile):
            return "\u{201C}\(profile)\u{201D} was not saved: its outputs, bass management and headphone settings do not fit"
                + " together, so it could not be loaded again."
        case .hardwareMappingRequired(let profile):
            return "\(profile) was restored from a backup and still references hardware that is not available on this Mac. Review its output mapping before activation."
        }
    }
}

@MainActor
final class ProductProfileController: ObservableObject {
    private struct Archive: Codable {
        static let currentSchemaVersion = 3
        var schemaVersion: Int = currentSchemaVersion
        var contentPresets: [ContentPreset]?
        var userContentPresets: [ContentPreset]?
        var systemProfiles: [PlaybackSystemProfile]
        var selectedContentPresetID: UUID?
        var selectedSystemProfileID: UUID?
        var hardwareMappingRequirements:
            [PlaybackSystemHardwareMappingRequirement]?
        /// E33 S15: the factory-preset refresh already applied to this archive (nil before it). Optional, so older archives decode.
        var factoryRefreshRevision: Int?
        /// E15 S1: output-to-system bindings for Follow macOS output (nil before it, so older archives decode).
        var outputBindings: OutputProfileBindings?
        /// E39 S6d: true once this file stores the crossovers the user sets (`droppingLeftoverSpeakerRouting`).
        var storesCrossovers: Bool?
    }

    /// E39 S6h: the last setup change a page made, and the one that still starts playback again.
    @Published var setupChangeStatus = SetupChangeStatus()
    /// E39 S8 (G141): a user's own, confirmed edit has just taken a filter away. An open setup run notes what plays
    /// then, so it does not bring the filter back.
    let crossoverRemovedByUser = PassthroughSubject<Void, Never>()
    var setupChangeTask: Task<Void, Never>?
    /// The last Output Routing change's note about speakers that lost their delay and polarity (E39 G170).
    var setupResetNote: String?
    /// E38 S29 (G124): counts system-profile switches that design off the main actor; a newer one supersedes an older.
    var systemSwitchRevision = 0
    /// E10 S11: counts each Off from the page, the remote or strength 0, so a strength raise that still runs stays off after it.
    var roomCorrectionOffCount = 0
    /// E30 G44, G49: counts snapshot restores per Playback System; each brings its own correction and strength.
    var correctionRestores: [UUID: Int] = [:]
    /// E30 G43: per Playback System the newest strength change that is still running, and the strength from before it and
    /// the changes it replaced, which is the one of the correction that plays.
    struct UnsettledStrength { var changeID: UUID, settled: Double, restores: Int }
    var strengthUnsettled: [UUID: UnsettledStrength] = [:]
    /// The strength of the selected system's correction as it plays, as stored in `PlaybackSystemState` (nil is 1): what a
    /// snapshot, or a change that replaces the correction, keeps with it while a new strength still designs.
    var settledCorrectionStrength: Double? {
        guard let system = selectedSystemProfile else { return nil }
        guard let running = strengthUnsettled[system.id], running.restores == correctionRestores[system.id, default: 0] else {
            return system.state.correctionStrength
        }
        return running.settled == 1 ? nil : running.settled
    }
    /// What a design that waits compares: an Off or a restore since it began wins.
    var correctionChoice: [Int] { [roomCorrectionOffCount, correctionRestores.values.reduce(0, +)] }
    /// E30 G41: the correction of a design that is kept because a snapshot names it. Set by `connectSnapshots`.
    var snapshotDesignLookup: ((ConfigurationSnapshotCorrection) -> RoomCorrectionConfiguration?)?
    /// E10 S11: a snapshot's correction among the seat presets' stored designs, for the snapshot's system when it is being
    /// restored. Set by `ProductController`.
    var seatPresetSnapshotLookup: ((ConfigurationSnapshotCorrection, PlaybackSystemState?) -> SeatPresetSnapshotMatch?)?
    /// E10 S11: the summary of the seat-preset design a live correction came from (`playingCorrectionCalibration`).
    var seatPresetSummaryLookup: ((RoomCorrectionConfiguration) -> RoomCorrectionCalibrationSummary?)?

    /// Bump when a factory preset changes and `refreshFactoryContentPresets` handles the change.
    private static let factoryRefreshRevision = 1

    /// Unsaved content edits on top of `presetID`, kept in a small sidecar file
    /// next to the archive so frequent working-state saves never rewrite the
    /// archive (which embeds deployed room-correction filters).
    private struct WorkingContentFile: Codable {
        var presetID: UUID?
        var state: ContentPresetState
    }

    private static let referencePresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000001")!
    private static let defaultSystemID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000002")!
    private static let rockArenaPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000010")!
    private static let modernPopPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000011")!
    private static let hipHopClubPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000012")!
    private static let cinemaPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000013")!
    private static let streamingPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000014")!
    private static let classicPopRockPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000015")!
    private static let vocalStandardsPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000016")!
    private static let cinemaNightPresetID = UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000017")!

    private static func factoryBand(
        _ type: EQFilterType,
        _ frequencyHz: Double,
        _ gainDB: Double,
        _ q: Double
    ) -> EQBand {
        EQBand(
            enabled: true,
            type: type,
            frequencyHz: frequencyHz,
            gainDB: gainDB,
            q: q,
            slope: .db12
        )
    }

    private static func factoryEQ(_ bands: [EQBand]) -> StereoEQConfiguration {
        StereoEQConfiguration(
            channelMode: .linked,
            editChannel: .linked,
            phaseMode: .minimumPhase,
            bypassed: false,
            linkedBands: bands
        )
    }

    private static func factoryBaseDynamics(
        limiterLookAheadMs: Double = 1.5,
        limiterReleaseMs: Double = 80.0
    ) -> DynamicsConfiguration {
        var dynamics = DynamicsConfiguration()
        dynamics.dcOffsetFilter.enabled = true
        dynamics.infrasonicFilter.enabled = true
        dynamics.infrasonicFilter.cutoffHz = 18.0
        dynamics.infrasonicFilter.slope = .db48
        dynamics.limiter.enabled = true
        dynamics.limiter.ceilingDB = -0.5
        dynamics.limiter.attackMs = 0.1
        dynamics.limiter.lookAheadMs = limiterLookAheadMs
        dynamics.limiter.releaseMs = limiterReleaseMs
        dynamics.limiter.truePeakGuardEnabled = true
        return dynamics
    }

    /// E33 S15 (decision 14): Cinema keeps the base protection and gains the dialogue leveller and loudness settings. A two
    /// level-control preset, so the stacking hint stays quiet. The limiter is unchanged, and Auto Release stays off here so a
    /// flags-off build publishes what it always did.
    static func cinemaDynamics() -> DynamicsConfiguration {
        var dynamics = factoryBaseDynamics()
        dynamics.dialogueRelativeLeveler.enabled = true
        dynamics.dialogueRelativeLeveler.targetGapDB = 8.0
        dynamics.dialogueRelativeLeveler.boostRatio = 1.8
        dynamics.dialogueRelativeLeveler.maxBoostDB = 6.0
        dynamics.loudnessMatch.enabled = true
        dynamics.loudnessMatch.dialogueGateEnabled = true
        dynamics.loudnessMatch.targetLUFS = -23.0
        dynamics.loudnessMatch.maxCorrectionDB = 6.0
        dynamics.loudnessMatch.attackSeconds = 2.0
        dynamics.loudnessMatch.releaseSeconds = 5.0
        return dynamics
    }

    /// Cinema's Dynamics before E33 S15. A stored Cinema whose Dynamics equal this was never edited, so load replaces it with
    /// the new one; an edited or copied Cinema is left exactly as it is.
    static func legacyCinemaDynamics() -> DynamicsConfiguration { factoryBaseDynamics() }

    /// E33 S15: Cinema EQ with the Late night recipe. The limiter's Auto Release is not set (flag-off identity).
    static func cinemaNightDynamics() -> DynamicsConfiguration {
        var dynamics = DynamicsStartingPoint.lateNight.applying(to: factoryBaseDynamics())
        dynamics.limiter.autoRelease = nil
        return dynamics
    }

    private static func modernPopDynamics() -> DynamicsConfiguration {
        var dynamics = factoryBaseDynamics()
        dynamics.compressor.enabled = true
        dynamics.compressor.thresholdDB = -18.0
        dynamics.compressor.ratio = 1.4
        dynamics.compressor.attackMs = 20.0
        dynamics.compressor.releaseMs = 120.0
        dynamics.compressor.kneeWidthDB = 6.0
        dynamics.compressor.makeupGainDB = 0.7
        dynamics.stereoWidener.enabled = true
        dynamics.stereoWidener.monoLowBand = true
        dynamics.stereoWidener.lowWidth = 0.0
        dynamics.stereoWidener.midWidth = 1.15
        dynamics.stereoWidener.highWidth = 1.12
        dynamics.stereoWidener.lowMidFrequencyHz = 180.0
        dynamics.stereoWidener.midHighFrequencyHz = 4_000.0
        return dynamics
    }

    private static func hipHopClubDynamics() -> DynamicsConfiguration {
        var dynamics = factoryBaseDynamics(limiterLookAheadMs: 2.0, limiterReleaseMs: 100.0)
        dynamics.compressor.enabled = true
        dynamics.compressor.thresholdDB = -20.0
        dynamics.compressor.ratio = 1.5
        dynamics.compressor.attackMs = 25.0
        dynamics.compressor.releaseMs = 150.0
        dynamics.compressor.kneeWidthDB = 6.0
        dynamics.compressor.makeupGainDB = 1.0
        dynamics.stereoWidener.enabled = true
        dynamics.stereoWidener.monoLowBand = true
        dynamics.stereoWidener.lowWidth = 0.0
        dynamics.stereoWidener.midWidth = 1.08
        dynamics.stereoWidener.highWidth = 1.05
        dynamics.stereoWidener.lowMidFrequencyHz = 180.0
        dynamics.stereoWidener.midHighFrequencyHz = 4_000.0
        return dynamics
    }

    private static func streamingDynamics() -> DynamicsConfiguration {
        var dynamics = factoryBaseDynamics()
        dynamics.compressor.enabled = true
        dynamics.compressor.thresholdDB = -20.0
        dynamics.compressor.ratio = 1.35
        dynamics.compressor.attackMs = 15.0
        dynamics.compressor.releaseMs = 100.0
        dynamics.compressor.kneeWidthDB = 6.0
        dynamics.compressor.makeupGainDB = 0.5
        dynamics.stereoWidener.enabled = true
        dynamics.stereoWidener.monoLowBand = false
        dynamics.stereoWidener.lowWidth = 1.0
        dynamics.stereoWidener.midWidth = 1.05
        dynamics.stereoWidener.highWidth = 1.05
        dynamics.stereoWidener.lowMidFrequencyHz = 180.0
        dynamics.stereoWidener.midHighFrequencyHz = 4_000.0
        return dynamics
    }

    private static func factoryState(
        bands: [EQBand],
        inputPreampDB: Double,
        headroomAttenuationDB: Double,
        dynamics: DynamicsConfiguration
    ) -> ContentPresetState {
        ContentPresetState(
            stereoEQ: factoryEQ(bands),
            inputPreampDB: inputPreampDB,
            headroomAttenuationDB: headroomAttenuationDB,
            dynamics: dynamics
        )
    }

    private static let cinemaBands: [EQBand] = [
        factoryBand(.lowShelf, 45, 0.4, 0.70),
        factoryBand(.peaking, 120, -0.6, 1.00),
        factoryBand(.peaking, 300, -0.7, 1.10),
        factoryBand(.peaking, 2_000, 1.1, 0.90),
        factoryBand(.peaking, 3_500, 0.4, 1.10),
        factoryBand(.peaking, 7_000, -0.3, 1.00),
        factoryBand(.highShelf, 12_000, 0.5, 0.70),
    ]

    private static let factoryContentPresets: [ContentPreset] = [
        ContentPreset(
            id: referencePresetID,
            name: "Reference",
            origin: .factory,
            state: factoryState(
                bands: [
                    factoryBand(.lowShelf, 42, 0.4, 0.65),
                    factoryBand(.peaking, 78, 0.5, 0.90),
                    factoryBand(.peaking, 165, -0.5, 1.00),
                    factoryBand(.peaking, 320, -0.4, 1.20),
                    factoryBand(.peaking, 680, 0.2, 1.00),
                    factoryBand(.peaking, 2_100, 0.4, 0.90),
                    factoryBand(.peaking, 3_600, -0.7, 1.20),
                    factoryBand(.peaking, 6_800, -0.2, 1.10),
                    factoryBand(.highShelf, 11_500, 0.8, 0.70),
                ],
                inputPreampDB: -1.5,
                headroomAttenuationDB: -0.7,
                dynamics: factoryBaseDynamics()
            )
        ),
        ContentPreset(
            id: rockArenaPresetID,
            name: "Rock Arena",
            origin: .factory,
            state: factoryState(
                bands: [
                    factoryBand(.lowShelf, 45, 0.8, 0.70),
                    factoryBand(.peaking, 82, 1.3, 0.90),
                    factoryBand(.peaking, 165, -0.5, 1.00),
                    factoryBand(.peaking, 320, 0.8, 1.00),
                    factoryBand(.peaking, 700, 1.5, 0.90),
                    factoryBand(.peaking, 1_800, 1.2, 1.00),
                    factoryBand(.peaking, 3_600, -1.3, 1.20),
                    factoryBand(.peaking, 6_500, -0.2, 1.10),
                    factoryBand(.highShelf, 12_000, 0.4, 0.70),
                ],
                inputPreampDB: -2.0,
                headroomAttenuationDB: -1.0,
                dynamics: factoryBaseDynamics(limiterReleaseMs: 90.0)
            )
        ),
        ContentPreset(
            id: classicPopRockPresetID,
            name: "Classic Pop/Rock",
            origin: .factory,
            state: factoryState(
                bands: [
                    factoryBand(.lowShelf, 50, 0.6, 0.70),
                    factoryBand(.peaking, 220, -0.5, 1.00),
                    factoryBand(.peaking, 750, 0.5, 0.90),
                    factoryBand(.peaking, 2_000, 0.9, 0.90),
                    factoryBand(.peaking, 4_500, -0.4, 1.10),
                    factoryBand(.highShelf, 11_000, 0.6, 0.70),
                ],
                inputPreampDB: -1.5,
                headroomAttenuationDB: -0.8,
                dynamics: factoryBaseDynamics(limiterReleaseMs: 90.0)
            )
        ),
        ContentPreset(
            id: modernPopPresetID,
            name: "Modern Pop",
            origin: .factory,
            state: factoryState(
                bands: [
                    factoryBand(.lowShelf, 45, 0.4, 0.70),
                    factoryBand(.peaking, 70, 0.8, 0.90),
                    factoryBand(.peaking, 180, -0.5, 1.00),
                    factoryBand(.peaking, 900, 0.3, 1.00),
                    factoryBand(.peaking, 2_500, 0.6, 0.90),
                    factoryBand(.peaking, 5_500, 0.4, 1.00),
                    factoryBand(.highShelf, 12_000, 1.2, 0.70),
                ],
                inputPreampDB: -2.0,
                headroomAttenuationDB: -1.0,
                dynamics: modernPopDynamics()
            )
        ),
        ContentPreset(
            id: hipHopClubPresetID,
            name: "Hip-Hop Club",
            origin: .factory,
            state: factoryState(
                bands: [
                    factoryBand(.lowShelf, 38, 1.4, 0.70),
                    factoryBand(.peaking, 60, 1.3, 0.90),
                    factoryBand(.peaking, 90, 0.6, 1.00),
                    factoryBand(.peaking, 220, -1.0, 1.10),
                    factoryBand(.peaking, 1_800, 0.4, 1.00),
                    factoryBand(.peaking, 4_000, -0.5, 1.10),
                    factoryBand(.highShelf, 10_000, 0.6, 0.70),
                ],
                inputPreampDB: -2.5,
                headroomAttenuationDB: -1.2,
                dynamics: hipHopClubDynamics()
            )
        ),
        ContentPreset(
            id: vocalStandardsPresetID,
            name: "Vocal Standards",
            origin: .factory,
            state: factoryState(
                bands: [
                    factoryBand(.lowShelf, 70, 0.2, 0.70),
                    factoryBand(.peaking, 150, 0.5, 0.85),
                    factoryBand(.peaking, 350, -0.5, 1.00),
                    factoryBand(.peaking, 1_700, 0.9, 0.90),
                    factoryBand(.peaking, 4_000, -0.5, 1.10),
                    factoryBand(.highShelf, 10_500, 0.3, 0.70),
                ],
                inputPreampDB: -1.3,
                headroomAttenuationDB: -0.7,
                dynamics: factoryBaseDynamics(limiterReleaseMs: 100.0)
            )
        ),
        ContentPreset(
            id: cinemaPresetID,
            name: "Cinema",
            origin: .factory,
            state: factoryState(
                bands: cinemaBands,
                inputPreampDB: -1.5,
                headroomAttenuationDB: -0.7,
                dynamics: cinemaDynamics()
            )
        ),
        ContentPreset(
            id: cinemaNightPresetID,
            name: "Cinema Night",
            origin: .factory,
            state: factoryState(
                bands: cinemaBands,
                inputPreampDB: -1.5,
                headroomAttenuationDB: -0.7,
                dynamics: cinemaNightDynamics()
            )
        ),
        ContentPreset(
            id: streamingPresetID,
            name: "Streaming",
            origin: .factory,
            state: factoryState(
                bands: [
                    factoryBand(.lowShelf, 60, 0.3, 0.70),
                    factoryBand(.peaking, 180, -0.5, 1.00),
                    factoryBand(.peaking, 500, -0.4, 1.00),
                    factoryBand(.peaking, 2_200, 0.8, 0.90),
                    factoryBand(.peaking, 4_500, -0.6, 1.10),
                    factoryBand(.highShelf, 10_000, 0.8, 0.70),
                ],
                inputPreampDB: -1.8,
                headroomAttenuationDB: -0.8,
                dynamics: streamingDynamics()
            )
        ),
    ]

    let engine: AudioIOEngine
    /// E13 S12: the Headphones page's bypass switches; session-only, never saved.
    let headphoneBypass = HeadphoneBypassState()
    let audioUnitHost: AudioUnitHostController
    /// E27 S3a: auto preamp for the Equalizer page.
    let autoPreamp: EQAutoPreampController
    /// E27 S3b: EQ A/B slots and the Listen audition.
    /// The profile saves the live EQ, which is the active slot; slot B is session-only.
    let eqAudition: EQAuditionController
    let eqComparison: EQComparisonController
    /// E27 S2b: program spectrum overlay on the Equalizer graph.
    let eqProgramAnalyser: EQProgramAnalyserController
    let storageURL: URL
    private(set) var didRestoreSelection = false
    private var didLoadArchive = false
    private var audioUnitHostObservation: AnyCancellable?
    private var workingStateObservation: ObservationSubscription?
    private var workingStateHostObservation: AnyCancellable?
    private var workingContentState: ContentPresetState?
    private var workingContentPresetID: UUID?

    @Published private(set) var userContentPresets: [ContentPreset] = []
    @Published private(set) var systemProfiles: [PlaybackSystemProfile] = []
    @Published private(set) var selectedContentPresetID: UUID?
    @Published private(set) var selectedSystemProfileID: UUID?
    @Published private(set) var hardwareMappingRequirements:
        [PlaybackSystemHardwareMappingRequirement] = []
    /// E15 S1: which Playback System each output endpoint recalls. Inert until Follow macOS output is on (S3).
    @Published private(set) var outputBindings = OutputProfileBindings()
    /// E15 S3: true while Follow macOS output is on, so picking a Playback System never moves the output (the output
    /// follows macOS; the profile is applied to whatever is selected).
    var ignoresAssociatedOutput: () -> Bool = { false }
    @Published private(set) var lastErrorDescription: String?

    /// E36 G67: a system switch that could not begin says why, as any refused switch does.
    func noteSystemSwitchRefused(_ reason: String) { lastErrorDescription = reason }
    /// E39 S6d: why the last attempt to apply a Playback System was refused; nil once one applies.
    private(set) var systemRestoreFailure: String?
    /// E39 S6f (G90): the parts of the setup the engine does not hold as they were, after a setup change that could not be
    /// put back completely. Every start is refused until a system, or another setup, is applied whole.
    @Published var missingSetupParts: [String] = []
    /// E39 S6f (G76, G78): saved data was left out or came back without its crossover. Shown on every page until dismissed.
    @Published private(set) var storageNotice: String?
    /// What the load had to say, so a later restore, or its rollback, does not hide it.
    private var loadNotice: String?
    func dismissStorageNotice() { loadNotice = nil; storageNotice = nil }
    /// E39 S6f (G87): what each tweeter's high-pass is compared with, for the system changed last, with what an undo
    /// needs. The part a relaunch needs is stored with each system (`PlaybackSystemProfile.highPassReferences`).
    private(set) var highPassReferences: (systemID: UUID?, corners: HighPassReferences) = (nil, [:])

    init(
        engine: AudioIOEngine,
        audioUnitHost: AudioUnitHostController? = nil,
        storageURL: URL? = nil
    ) {
        self.engine = engine
        self.autoPreamp = EQAutoPreampController(engine: engine)
        self.eqAudition = EQAuditionController(engine: engine)
        self.eqComparison = EQComparisonController(
            engine: engine, autoPreamp: self.autoPreamp, audition: self.eqAudition
        )
        self.eqProgramAnalyser = EQProgramAnalyserController(source: engine)
        self.audioUnitHost = audioUnitHost ?? AudioUnitHostController()
        self.storageURL = storageURL ?? Self.defaultStorageURL()
        audioUnitHostObservation = self.audioUnitHost.objectWillChange.sink {
            [weak self] _ in
            self?.objectWillChange.send()
        }
        loadArchive()
        preloadStoredMeasuredSpeaker3D()
        convertLegacyRoutings()
        loadWorkingContentState()
        loadEQComparisonState()
        eqComparison.onStateChange = { [weak self] in self?.persistEQComparisonState() }
        ensureContentPresetsSeeded()
        ensureDefaultSystemProfile()
        reconcileSelections()
        // E39 S6d (G44): the engine asks on every way to start whether the stored crossover is in place.
        engine.transport.storedCrossoverBlock = { [weak self] in self?.storedCrossoverBlock }
        // E20 S9: the engine is `@Observable`; track exactly the properties the working-state capture reads.
        workingStateObservation = ObservationSubscription(
            debounce: .seconds(1),
            track: { [engine] in
                _ = engine.stereoEQConfiguration
                _ = engine.gainConfiguration
                _ = engine.dynamicsConfiguration
            },
            onChange: { [weak self] in self?.recordWorkingContentStateIfNeeded() }
        )
        workingStateHostObservation = self.audioUnitHost.objectWillChange
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recordWorkingContentStateIfNeeded()
                }
            }
    }

    /// Persists the live content state while it differs from the selected
    /// preset, and clears it once it matches again. Nothing is recorded before
    /// the launch restore, so default engine state never overwrites saved work.
    func recordWorkingContentStateIfNeeded() {
        guard didRestoreSelection else { return }
        let working: ContentPresetState? = selectedContentPresetIsDirty
            ? captureContentState()
            : nil
        guard working != workingContentState
                || (working != nil && workingContentPresetID != selectedContentPresetID) else {
            return
        }
        workingContentState = working
        workingContentPresetID = working == nil ? nil : selectedContentPresetID
        persistWorkingContentState()
    }

    private var workingContentURL: URL {
        storageURL.deletingLastPathComponent().appendingPathComponent(
            storageURL.deletingPathExtension().lastPathComponent + "-working.json"
        )
    }

    private func loadWorkingContentState() {
        guard let data = try? Data(contentsOf: workingContentURL),
              let file = try? JSONDecoder().decode(WorkingContentFile.self, from: data),
              file.state.schemaVersion == ContentPresetState.currentSchemaVersion else {
            return
        }
        workingContentState = file.state
        workingContentPresetID = file.presetID
    }

    private func persistWorkingContentState() {
        do {
            if let workingContentState {
                try FileManager.default.createDirectory(
                    at: workingContentURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(
                    WorkingContentFile(presetID: workingContentPresetID, state: workingContentState)
                )
                try data.write(to: workingContentURL, options: .atomic)
            } else if FileManager.default.fileExists(atPath: workingContentURL.path) {
                try FileManager.default.removeItem(at: workingContentURL)
            }
        } catch {
            lastErrorDescription = error.localizedDescription
        }
    }

    // E33 S18 (G38, behind `e33.page-enhancements`): EQ slot B is kept with the working state across a relaunch. It is
    // still not stored in the profile: this sidecar is dropped when the comparison ends or the preset changes.
    private struct EQComparisonFile: Codable {
        var presetID: UUID?
        var state: EQComparisonController.PersistedState
    }

    private var pendingEQComparison: EQComparisonFile?
    /// Reads `e33.page-enhancements`; tests replace it.
    var eqEnhancementsEnabled: () -> Bool = { FeatureFlags().isEnabled(.eqPageEnhancements) }

    private var eqComparisonURL: URL {
        storageURL.deletingLastPathComponent().appendingPathComponent(
            storageURL.deletingPathExtension().lastPathComponent + "-eqcompare.json"
        )
    }

    private func loadEQComparisonState() {
        guard let data = try? Data(contentsOf: eqComparisonURL),
              let file = try? JSONDecoder().decode(EQComparisonFile.self, from: data) else { return }
        pendingEQComparison = file
    }

    private func persistEQComparisonState() {
        guard didRestoreSelection, eqEnhancementsEnabled() else { return }
        if let state = eqComparison.persistedState {
            let file = EQComparisonFile(presetID: selectedContentPresetID, state: state)
            guard let data = try? JSONEncoder().encode(file) else { return }
            try? FileManager.default.createDirectory(
                at: eqComparisonURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: eqComparisonURL, options: .atomic)
        } else if FileManager.default.fileExists(atPath: eqComparisonURL.path) {
            try? FileManager.default.removeItem(at: eqComparisonURL)
        }
    }

    /// Re-enters the saved comparison once the launch restore has put the working EQ back (the same preset only).
    private func restoreEQComparison() {
        defer { pendingEQComparison = nil }
        guard let file = pendingEQComparison else { return }
        guard eqEnhancementsEnabled(), file.presetID == selectedContentPresetID else {
            persistEQComparisonState()
            return
        }
        eqComparison.restore(file.state)
        persistEQComparisonState()
    }

    /// Called before a content preset is applied. Throws when slot B differs from A and no slot was chosen; with a
    /// choice it keeps that slot (so the preset switch discards nothing the user did not pick).
    func resolveEQSlotsBeforePresetSwitch(keeping slot: EQComparisonSlot?) throws {
        guard eqEnhancementsEnabled(), eqComparison.needsSlotChoice else { return }
        guard let slot else { throw EQSlotChoiceError.choiceRequired }
        try eqComparison.keep(slot, history: nil)
    }

    private func clearWorkingContentState() {
        guard workingContentState != nil || workingContentPresetID != nil else { return }
        workingContentState = nil
        workingContentPresetID = nil
        persistWorkingContentState()
    }

    var contentPresets: [ContentPreset] { userContentPresets }

    var selectedContentPreset: ContentPreset? {
        guard let selectedContentPresetID else { return nil }
        return contentPresets.first { $0.id == selectedContentPresetID }
    }

    var selectedSystemProfile: PlaybackSystemProfile? {
        guard let selectedSystemProfileID else { return nil }
        return systemProfiles.first { $0.id == selectedSystemProfileID }
    }

    var selectedContentPresetName: String { selectedContentPreset?.name ?? "Custom" }
    var selectedSystemProfileName: String { selectedSystemProfile?.name ?? "System" }
    var selectedSystemOutputRouting: MultiOutputRoutingConfiguration {
        selectedSystemProfile?.state.outputRouting ?? MultiOutputRoutingConfiguration()
    }
    var selectedSystemOutputDeviceProfile: OutputDeviceProfileConfiguration? {
        selectedSystemProfile?.state.outputDeviceProfile
    }
    var selectedSystemHeadphoneDeviceProfile: HeadphoneDeviceProfileConfiguration? {
        selectedSystemProfile?.state.headphoneDeviceProfile
    }
    var selectedSystemHeadphoneList: HeadphoneList? { selectedSystemProfile?.state.headphoneList }
    var canOverwriteSelectedContentPreset: Bool { selectedContentPreset != nil }

    var selectedSystemHardwareMappingRequirement:
        PlaybackSystemHardwareMappingRequirement? {
        guard let selectedSystemProfileID else { return nil }
        return hardwareMappingRequirement(for: selectedSystemProfileID)
    }

    func hardwareMappingRequirement(
        for systemProfileID: UUID
    ) -> PlaybackSystemHardwareMappingRequirement? {
        hardwareMappingRequirements.first {
            $0.systemProfileID == systemProfileID
        }
    }

    var selectedContentPresetIsDirty: Bool {
        guard let preset = selectedContentPreset else { return true }
        var current = captureContentState()
        current.dynamics = current.dynamics.takingTrackedHum(from: preset.state.dynamics)  // E38 S49: following the hum is no edit
        return preset.state != current
    }

    var selectedSystemProfileIsDirty: Bool {
        guard let profile = selectedSystemProfile else { return true }
        var current = captureSystemState()
        current.associatedOutputUID = profile.state.associatedOutputUID
        return profile.state != current
    }

    var selectedSystemOutputMatches: Bool {
        guard let associated = selectedSystemProfile?.state.associatedOutputUID else { return true }
        return associated == engine.routeConfiguration.selectedOutputUID
    }

    func restoreSelectedLayers() {
        guard !didRestoreSelection else { return }
        didRestoreSelection = true
        do {
            try applySelectedLayersNow()
        } catch {
            lastErrorDescription = error.localizedDescription
            pendingEQComparison = nil
            return
        }
        if let working = workingContentState, workingContentPresetID == selectedContentPresetID {
            do {
                try applyContentState(working)
            } catch {
                // A stale working state must never block launch; the saved preset
                // is already applied.
                clearWorkingContentState()
                pendingEQComparison = nil
            }
        }
        restoreEQComparison()
    }

    /// Explicitly applies the currently selected saved layers even after the
    /// one-time launch restore has been consumed. Safe Launch calls this only
    /// after an explicit recovery choice. The apply is transactional across
    /// Playback-System and Content-Preset domains.
    func applySelectedLayersNow() throws {
        // E31 S7 part 2b (G28): system and content together are one faded publish. A batch whose publish fails left the old
        // graph rendering with the new state committed: the previous state is put back (which publishes nothing).
        let previousSystem = captureSystemState()
        let previousContent = captureContentState()
        let previousRestored = didRestoreSelection
        do {
            // E39 S6d: a changed crossover stops playback before anything of the new system is set.
            let system = selectedSystemProfile.flatMap { hardwareMappingRequirement(for: $0.id) == nil ? $0.state : nil }
            // An output change is refused while playing, so it must not be what a stop makes possible.
            if let associated = system.flatMap(outputToSelect), !ignoresAssociatedOutput(),
               associated != engine.routeConfiguration.selectedOutputUID, engine.lifecycleState != .idle {
                try applySelectedLayersInBatch()
                return
            }
            try engine.stoppingForCrossoverChange(
                to: system.map(\.activeSpeakerRouting) ?? engine.speakerRoutingConfiguration,
                groupChanges: system.map(changesOutputGroup) ?? false
            ) { try engine.batchingGraphPublishes { try applySelectedLayersInBatch() } }
        } catch let failure as GraphPublishBatchFailure {
            try? engine.batchingGraphPublishes {
                try? applySystemState(previousSystem, profileName: "Recovery rollback")
                try? applyContentState(previousContent)
            }
            didRestoreSelection = previousRestored
            lastErrorDescription = failure.localizedDescription
            throw failure
        }
    }

    private func applySelectedLayersInBatch() throws {
        let previousSystem = captureSystemState()
        let previousContent = captureContentState()

        do {
            if let system = selectedSystemProfile {
                guard hardwareMappingRequirement(for: system.id) == nil else {
                    throw ProductProfileError.hardwareMappingRequired(
                        profile: system.name
                    )
                }
                try applySystemState(
                    system.state,
                    profileName: system.name
                )
            }
            if let preset = selectedContentPreset {
                try applyContentState(preset.state)
            }
            didRestoreSelection = true
            lastErrorDescription = nil
        } catch {
            try? applySystemState(
                previousSystem,
                profileName: "Recovery rollback"
            )
            try? applyContentState(previousContent)
            systemRestoreFailure = error.localizedDescription  // the rollback above applied, so it cleared this
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    /// E38 S30 (G127): the preset's EQ FIR is designed off the main actor first (the production selects use
    /// `ProductController.selectContentPreset`; this one is the profile-only path tests and previews use). A newer EQ
    /// request made while it designs supersedes it.
    func selectContentPreset(_ id: UUID) async {
        guard let preset = contentPresets.first(where: { $0.id == id }) else { return }
        let request = engine.beginEQOffMainRequest(editBase: nil)
        await engine.prepareEQFIRForStateApplyOffMain(content: preset.state.stereoEQ, playback: nil)
        let current = engine.isCurrentEQOffMainRequest(request)
        engine.endEQOffMainRequest(request)
        guard current else { return }
        do {
            try applyContentState(preset.state)
            selectedContentPresetID = preset.id
            clearWorkingContentState()
            lastErrorDescription = nil
            persist()
        } catch {
            lastErrorDescription = error.localizedDescription
        }
    }

    @discardableResult
    func saveCurrentContentPreset(named proposedName: String) -> UUID {
        let preset = ContentPreset(
            name: uniqueContentName(proposedName),
            origin: .user,
            state: captureContentState()
        )
        userContentPresets.append(preset)
        selectedContentPresetID = preset.id
        clearWorkingContentState()
        lastErrorDescription = nil
        persist()
        return preset.id
    }

    func overwriteSelectedContentPreset() {
        guard let selectedContentPresetID,
              let index = userContentPresets.firstIndex(where: { $0.id == selectedContentPresetID }) else { return }
        userContentPresets[index].state = captureContentState()
        clearWorkingContentState()
        lastErrorDescription = nil
        persist()
    }

    func renameSelectedContentPreset(to proposedName: String) {
        guard let selectedContentPresetID,
              let index = userContentPresets.firstIndex(where: { $0.id == selectedContentPresetID }) else { return }
        let existing = Set(
            contentPresets
                .filter { $0.id != selectedContentPresetID }
                .map { $0.name.lowercased() }
        )
        userContentPresets[index].name = uniqueName(
            proposedName,
            existing: existing,
            fallback: "My Preset"
        )
        lastErrorDescription = nil
        persist()
    }

    func deleteSelectedContentPreset() {
        guard let selectedContentPresetID,
              selectedContentPreset != nil else { return }
        userContentPresets.removeAll { $0.id == selectedContentPresetID }
        if let fallback = userContentPresets.first {
            self.selectedContentPresetID = fallback.id
            try? applyContentState(fallback.state)
        } else {
            self.selectedContentPresetID = nil
        }
        lastErrorDescription = nil
        persist()
    }

    /// E35 S3 part 8 (G20): the stored in-ear measurements of every System profile are read and designed off the main
    /// actor at launch, so the graph build (and the 3D sound card's status read) that follows hits the design cache
    /// instead of reading a 384 kHz file on the main actor. A measurement that cannot be used is remembered as a refusal.
    /// With the flag off nothing is read. Tests await `measuredSpeaker3DPreload`.
    private(set) var measuredSpeaker3DPreload: Task<Void, Never>?
    private func preloadStoredMeasuredSpeaker3D() {
        guard FeatureFlags().isEnabled(.speaker3D) else { return }
        var seen = Set<UUID>()
        let references = systemProfiles.compactMap { profile -> Speaker3DMeasurementReference? in
            guard let settings = profile.state.systemArrangement?.speaker3D, settings.source == .measured,
                  let reference = settings.measurement, seen.insert(reference.id).inserted else { return nil }
            return reference
        }
        guard !references.isEmpty else { return }
        let engine = engine
        measuredSpeaker3DPreload = Task { @MainActor in
            for reference in references { await engine.prepareMeasuredDesign(reference) }
        }
    }

    @discardableResult
    func selectSystemProfile(_ id: UUID) -> SystemSwitchOutcome {
        systemSwitchRevision &+= 1  // E38 S29: a switch still designing off the main actor is superseded by this one
        guard let profile = systemProfiles.first(where: { $0.id == id }) else {
            return .notFound
        }
        if let refusal = setupChangeRefusal() { return .refused(refusal) }
        // E36 S10: the output is being switched with other apps held silent; a system applied now would be built on it.
        if engine.transport.outputSwitchInProgress { return .refused("An output switch is already in progress.") }
        if hardwareMappingRequirement(for: profile.id) != nil {
            // Safe-select the restored profile so the user can inspect/remap
            // it, but do not activate any imported hardware-domain state.
            selectedSystemProfileID = profile.id
            lastErrorDescription =
                ProductProfileError.hardwareMappingRequired(
                    profile: profile.name
                ).localizedDescription
            persist()
            return .refused(lastErrorDescription ?? ControlRefusal.unknownSystem)
        }
        rememberSystemVolume()  // E30 S5
        let previousID = selectedSystemProfileID
        do {
            try requireSeparateDriversKept(by: profile.state)
            try applySystemState(profile.state, profileName: profile.name)
            selectedSystemProfileID = profile.id
            lastErrorDescription = nil
            persist()
            restoreSystemVolume(switchingFrom: previousID)
            return .applied
        } catch {
            lastErrorDescription = error.localizedDescription
            return .refused(error.localizedDescription)
        }
    }

    @discardableResult
    func saveCurrentSystemProfile(named proposedName: String) -> UUID {
        if let selectedSystemProfileID, setupChangeRefusal() != nil { return selectedSystemProfileID }
        let profile = PlaybackSystemProfile(
            name: uniqueSystemName(proposedName),
            state: systemStateForSaving(),
            highPassReferences: selectedSystemProfile?.highPassReferences
        )
        // E39 S6d (G67): a system the next launch would drop is not added; the selected one stays.
        do { try Self.requireReloadable([profile]) } catch {
            lastErrorDescription = error.localizedDescription
            return selectedSystemProfileID ?? profile.id
        }
        systemProfiles.append(profile)
        // E39 S6f (G80): a copy of a system whose devices are not reviewed yet needs the same review.
        if let selectedSystemProfileID, let open = hardwareMappingRequirement(for: selectedSystemProfileID),
           profile.state == selectedSystemProfile?.state {
            hardwareMappingRequirements.append(PlaybackSystemHardwareMappingRequirement(
                systemProfileID: profile.id, importedDeviceUIDs: open.importedDeviceUIDs, createdAt: open.createdAt))
        }
        selectedSystemProfileID = profile.id
        lastErrorDescription = nil
        persist()
        return profile.id
    }

    func overwriteSelectedSystemProfile() {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }), setupChangeRefusal() == nil else { return }
        // E39 S6d (G67): the engine holds none of this system while its crossover is not loaded, so there is nothing to save.
        if let block = storedCrossoverBlock {
            lastErrorDescription = block.localizedDescription
            return
        }
        let association = systemProfiles[index].state.associatedOutputUID
        var state = systemStateForSaving()
        state.associatedOutputUID = association
        var saved = systemProfiles[index]
        saved.state = state
        do { try Self.requireReloadable([saved]) } catch {
            lastErrorDescription = error.localizedDescription
            return
        }
        systemProfiles[index] = saved
        hardwareMappingRequirements.removeAll {
            $0.systemProfileID == selectedSystemProfileID
        }
        lastErrorDescription = nil
        persist()
    }

    /// E29 S7 part 2: the selected system keeps only the ID of its room model (the model lives in `RoomModelStore`).
    func setSelectedRoomModelID(_ id: UUID) {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }),
              systemProfiles[index].roomModelID != id else { return }
        systemProfiles[index].roomModelID = id
        persist()
    }

    func renameSelectedSystemProfile(to proposedName: String) {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else { return }
        let existing = Set(
            systemProfiles
                .filter { $0.id != selectedSystemProfileID }
                .map { $0.name.lowercased() }
        )
        systemProfiles[index].name = uniqueName(
            proposedName,
            existing: existing,
            fallback: "My System"
        )
        lastErrorDescription = nil
        persist()
    }

    func associateSelectedSystemWithCurrentOutput() {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }), setupChangeRefusal() == nil else { return }
        systemProfiles[index].state.associatedOutputUID =
            engine.routeConfiguration.selectedOutputUID
        lastErrorDescription = nil
        persist()
    }

    /// E15 "Use for <device>": binds the selected system to `key` and records the device as its associated output.
    func useSelectedSystem(for key: OutputKey) {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }), setupChangeRefusal() == nil else { return }
        systemProfiles[index].state.associatedOutputUID = key.deviceUID
        outputBindings.bind(key, to: selectedSystemProfileID)
        lastErrorDescription = nil
        persist()
    }

    /// E15 S4 (G7): binds a chosen Playback System (not necessarily the selected one) to `key`.
    func useSystem(_ id: UUID, for key: OutputKey) {
        guard let index = systemProfiles.firstIndex(where: { $0.id == id }), setupChangeRefusal() == nil else { return }
        systemProfiles[index].state.associatedOutputUID = key.deviceUID
        outputBindings.bind(key, to: id)
        lastErrorDescription = nil
        persist()
    }

    func unbindOutput(_ key: OutputKey) {
        outputBindings.unbind(key)
        persist()
    }

    /// One-time seed on first enable of Follow macOS output (`OutputProfileBindings.seed`). Returns the device UIDs that
    /// more than one profile names, which stay unbound for the user to resolve.
    @discardableResult
    func seedOutputBindingsFromAssociations() -> [String] {
        let associations = systemProfiles.map { (profileID: $0.id, outputUID: $0.state.associatedOutputUID) }
        outputBindings.seed(from: associations)
        persist()
        return OutputProfileBindings.ambiguousUIDs(associations: associations, bindings: outputBindings)
    }

    /// E15 S3 (design note 5 step d): applies a bound Playback System to the output Follow macOS output just selected,
    /// through the same transactional `applySystemState` (a failure rolls the previous system back). The stored
    /// `associatedOutputUID` is ignored: the engine is already on the followed output and must stay there. Never arms
    /// anything; arming stays the user's action.
    func applyBoundSystem(_ id: UUID) throws {
        guard let profile = systemProfiles.first(where: { $0.id == id }) else {
            throw ProductProfileError.hardwareMappingRequired(profile: "Missing Playback System")
        }
        if hardwareMappingRequirement(for: id) != nil {
            throw ProductProfileError.hardwareMappingRequired(profile: profile.name)
        }
        var state = profile.state
        state.associatedOutputUID = nil
        // E30 S5: Follow stored the outgoing volume before it moved the engine to this output.
        let previousID = selectedSystemProfileID
        try requireSeparateDriversKept(by: state)
        try applySystemState(state, profileName: profile.name)
        selectedSystemProfileID = id
        lastErrorDescription = nil
        persist()
        restoreSystemVolume(switchingFrom: previousID)
    }

    /// Profile ids that exist, and those restored without a hardware mapping (never activated by Follow).
    var systemProfileIDs: Set<UUID> { Set(systemProfiles.map(\.id)) }
    var systemProfileIDsNeedingMapping: Set<UUID> { Set(hardwareMappingRequirements.map(\.systemProfileID)) }

    func systemProfileName(for id: UUID) -> String? { systemProfiles.first { $0.id == id }?.name }

    /// E36 S12: the confirmed "Turn off old routing". The old crossover mode and driver settings go with it, as the
    /// confirmation says, so that what the user sets up next is not refused for them. All or nothing.
    func turnOffOldRoutingOfSelectedSystem() throws {
        guard var legacy = engine.multiOutputRoutingConfiguration, legacy.enabled,
              let id = selectedSystemProfileID, let index = systemProfiles.firstIndex(where: { $0.id == id }) else { return }
        let previousState = systemProfiles[index].state
        let previousLegacy = legacy
        let previousBass = engine.bassManagementConfiguration
        let previousDriver = engine.speakerDriverProcessingConfiguration
        let previousRouting = engine.speakerRoutingConfiguration
        legacy.enabled = false
        var bass = previousBass
        bass.releaseOldPhysicalRouting()
        do {
            try replaceSelectedSystemOutputRouting(legacy)
            try engine.replaceBassManagementConfiguration(bass)
            try engine.replaceSpeakerDriverProcessingConfiguration(SpeakerDriverProcessingConfiguration())
            systemProfiles[index].state.bassManagement = bass
            systemProfiles[index].state.speakerDriverProcessing = nil
            try persistThrowing()
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceSpeakerDriverProcessingConfiguration(previousDriver)
            try? engine.replaceBassManagementConfiguration(previousBass)
            try? engine.replaceMultiOutputRoutingConfiguration(previousLegacy)
            try? engine.replaceSpeakerRoutingConfiguration(previousRouting)
            try? persistThrowing()
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    func replaceSelectedSystemOutputRouting(
        _ configuration: MultiOutputRoutingConfiguration?, removingMissingCrossover: Bool = false
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        // E39 S6d (G68): refused whole while the stored crossover is not loaded; see `storedCrossoverBlock`.
        if !removingMissingCrossover, let block = storedCrossoverBlock { throw block }
        if let configuration { try configuration.validateStructure() }
        if configuration?.enabled == true,
           systemProfiles[index].state.outputDeviceProfile?.enabled == true {
            throw OutputDeviceProfileError.legacyPhysicalRoutingConflict
        }
        if configuration?.enabled == true,
           systemProfiles[index].state.headphoneDeviceProfile?.enabled == true {
            throw HeadphoneDeviceProfileError.legacyPhysicalRoutingConflict
        }

        let previousEngineConfiguration = engine.multiOutputRoutingConfiguration
        let previousState = systemProfiles[index].state
        do {
            try engine.replaceMultiOutputRoutingConfiguration(configuration)
            systemProfiles[index].state.outputRouting = configuration
            // E39 S6d: with the legacy routing off, the routing migrated from it no longer describes this system. One that
            // was stored on its own is not touched (E39 S6f, G81): it is the crossover, and Start waits until it is loaded.
            if previousState.outputRouting?.enabled == true, configuration?.enabled != true,
               removingMissingCrossover || previousState.speakerRouting == nil || previousState.speakerRoutingMirrorsLegacy {
                systemProfiles[index].state.speakerRouting = engine.speakerRoutingConfiguration
            }
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceMultiOutputRoutingConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    /// E39 S6d (G44): sets the speaker routing and stores it with the selected Playback System, so an active crossover
    /// comes back at the next launch. Every writer of the routing uses this. Both are put back when either refuses.
    /// `removingMissingCrossover` lets the caller leave no crossover while the stored one is not loaded: the user's own
    /// removal. `lowerHighPass` (G87): whether a tweeter's high-pass may go down by more than an octave: `.ask` refuses it
    /// with `SpeakerSetupRefusal.highPassLowered`, `.confirmed` is the user's answer, and `.goingBack` an undo or a rollback.
    func replaceSelectedSystemSpeakerRouting(
        _ configuration: SpeakerRoutingConfiguration?, removingMissingCrossover: Bool = false,
        lowerHighPass: HighPassConsent = .ask
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        if !removingMissingCrossover {
            try requireCrossoverKept(by: configuration)
            // Before the first write, and against what the system stores while its crossover is not loaded.
            try requireHighPassKept(by: configuration, consent: lowerHighPass)
            try loadStoredSystemBeforeEdit()
        }
        let previousEngineConfiguration = engine.speakerRoutingConfiguration
        let previousState = systemProfiles[index].state
        let previousReferences = notedHighPasses
        let previousBass = engine.bassManagementConfiguration
        let previousDriver = engine.speakerDriverProcessingConfiguration
        // E36 S14 (G84): a new speaker setup removes what a turned-off old routing left, which would refuse its start.
        let dropsOldRouting = configuration?.enabled == true && engine.multiOutputRoutingConfiguration?.enabled != true
            && (previousBass.physicalOutputMode != nil || !previousDriver.isNeutral)
        do {
            if dropsOldRouting {
                var bass = previousBass
                bass.releaseOldPhysicalRouting()
                try engine.replaceBassManagementConfiguration(bass)
                try engine.replaceSpeakerDriverProcessingConfiguration(SpeakerDriverProcessingConfiguration())
                systemProfiles[index].state.bassManagement = bass
                systemProfiles[index].state.speakerDriverProcessing = nil
            }
            try engine.replaceSpeakerRoutingConfiguration(configuration)
            if engine.speakerRoutingConfiguration == configuration {
                noteHighPasses(from: previousEngineConfiguration, to: configuration, references: selectedHighPassReferences,
                               consent: lowerHighPass)
            }
            // An enabled legacy routing owns the outputs; the routing migrated from it stays stored beside it.
            guard engine.multiOutputRoutingConfiguration?.enabled != true,
                  previousState.speakerRouting != configuration || dropsOldRouting else {
                return saveNotedHighPasses(since: previousReferences)
            }
            systemProfiles[index].state.speakerRouting = configuration
            try persistThrowing()
            lastErrorDescription = nil
            if removingMissingCrossover || lowerHighPass == .confirmed {
                // While the stored crossover is not loaded the engine holds none: what was removed is the stored one.
                noteCrossoverRemoval(
                    from: removingMissingCrossover ? previousState.activeSpeakerRouting : previousEngineConfiguration,
                    to: configuration)
            }
        } catch {
            systemProfiles[index].state = previousState
            putBack(previousReferences)
            if dropsOldRouting {
                try? engine.replaceBassManagementConfiguration(previousBass)
                try? engine.replaceSpeakerDriverProcessingConfiguration(previousDriver)
            }
            try? engine.replaceSpeakerRoutingConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    /// G87: throws `highPassLowered` when `configuration` needs the user's confirmation and `consent` is not one.
    func requireHighPassKept(by configuration: SpeakerRoutingConfiguration?, consent: HighPassConsent) throws {
        guard consent == .ask, let lowering = HighPassLoweringCheck.lowered(
            from: speakerRoutingForEditing, to: configuration, references: selectedHighPassReferences) else { return }
        throw SpeakerSetupRefusal.highPassLowered(lowering)
    }

    func noteCrossoverRemoval(from old: SpeakerRoutingConfiguration?, to new: SpeakerRoutingConfiguration?) {
        if SpeakerSetupPlanner.unfilteredDriver(from: old, to: new) != nil { crossoverRemovedByUser.send() }
    }

    var selectedHighPassReferences: HighPassReferences {
        if highPassReferences.systemID == selectedSystemProfileID { return highPassReferences.corners }
        return StoredHighPassReference.references(selectedSystemProfile?.highPassReferences ?? [])
    }

    func noteHighPasses(
        from old: SpeakerRoutingConfiguration?, to new: SpeakerRoutingConfiguration?, references: HighPassReferences,
        consent: HighPassConsent
    ) {
        highPassReferences = (selectedSystemProfileID, HighPassLoweringCheck.updated(
            references, from: old, to: new, consent: consent))
        guard let index = selectedSystemProfileIndex else { return }
        let stored = StoredHighPassReference.stored(highPassReferences.corners, with: new)
        systemProfiles[index].highPassReferences = stored.isEmpty ? nil : stored
    }

    /// The references as they are noted now, to go back to when the change they belong to is undone.
    struct NotedHighPasses {
        var systemID: UUID?
        var corners: HighPassReferences
        var stored: [StoredHighPassReference]?
        fileprivate var memory: (systemID: UUID?, corners: HighPassReferences)
    }

    var notedHighPasses: NotedHighPasses {
        NotedHighPasses(
            systemID: selectedSystemProfileID, corners: selectedHighPassReferences,
            stored: selectedSystemProfile?.highPassReferences, memory: highPassReferences)
    }

    func putBack(_ noted: NotedHighPasses) {
        highPassReferences = noted.memory
        guard let index = systemProfiles.firstIndex(where: { $0.id == noted.systemID }) else { return }
        systemProfiles[index].highPassReferences = noted.stored
    }

    /// For a change that wrote no state of its own, so the references did not go to the file with it.
    func saveNotedHighPasses(since noted: NotedHighPasses) {
        if selectedSystemProfile?.highPassReferences != noted.stored { persist() }
    }

    /// E39 S6b: an output group's calibration and its room lanes in one store write; both are put back when anything refuses.
    /// The caller has checked that the stored crossover is loaded.
    func replaceSelectedSystemGroupCalibration(
        routing: SpeakerRoutingConfiguration, roomCorrection: RoomCorrectionConfiguration,
        summary: RoomCorrectionCalibrationSummary? = nil
    ) throws {
        guard let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        if !roomCorrection.enabled { roomCorrectionOffCount += 1 }  // as in `replaceSelectedSystemRoomCorrection`
        try engine.requireNoSetupChange()  // E39 S6f: a rollback would drop this edit
        try requireCrossoverKept(by: routing)
        let previousRouting = engine.speakerRoutingConfiguration
        let previousRoomCorrection = engine.roomCorrectionConfiguration
        let previousState = systemProfiles[index].state
        do {
            try engine.replaceSpeakerRoutingConfiguration(routing)
            try engine.replaceRoomCorrectionConfiguration(roomCorrection)
            // As in `replaceSelectedSystemSpeakerRouting`: an enabled legacy routing owns the outputs.
            if engine.multiOutputRoutingConfiguration?.enabled != true { systemProfiles[index].state.speakerRouting = routing }
            systemProfiles[index].state.roomCorrection = roomCorrection
            systemProfiles[index].state.roomCorrectionCalibration = summary
            if previousState.roomCorrectionCalibration != summary { restampCalibration(at: index, summary: summary) }
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceRoomCorrectionConfiguration(previousRoomCorrection)
            try? engine.replaceSpeakerRoutingConfiguration(previousRouting)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    /// E39 S6f: the one profile write of a setup change (`commit`). A failed write puts the earlier state back in memory,
    /// unless `keepOnFailure` (an undo, where the file could not follow what the engine already holds).
    /// `highPassReferencesChanged`: the references go to the file in this write, so it is made with an equal state too.
    func storeSelectedSystemState(
        _ state: PlaybackSystemState, keepOnFailure: Bool = false, highPassReferencesChanged: Bool = false
    ) throws {
        try storeSystemState(state, for: selectedSystemProfileID, keepOnFailure: keepOnFailure,
                             highPassReferencesChanged: highPassReferencesChanged)
    }

    func storeSystemState(
        _ state: PlaybackSystemState, for id: UUID?, keepOnFailure: Bool, highPassReferencesChanged: Bool = false
    ) throws {
        guard let index = systemProfiles.firstIndex(where: { $0.id == id }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        let previous = systemProfiles[index].state
        guard previous != state || highPassReferencesChanged else { return }
        systemProfiles[index].state = state
        do {
            try engine.observeSetupWrite("profile file")
            try persistThrowing()
        } catch {
            if !keepOnFailure { systemProfiles[index].state = previous }
            throw error
        }
    }

    func replaceSelectedSystemOutputDeviceProfile(
        _ configuration: OutputDeviceProfileConfiguration?
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        // E39 S6d (G68): refused whole while the stored crossover is not loaded; see `storedCrossoverBlock`.
        if let block = storedCrossoverBlock { throw block }
        if configuration?.enabled == true {
            try configuration?.validateStructure(
                bassManagementEnabled: systemProfiles[index].state.bassManagement.enabled
            )
            if systemProfiles[index].state.outputRouting?.enabled == true {
                throw OutputDeviceProfileError.legacyPhysicalRoutingConflict
            }
            if systemProfiles[index].state.headphoneDeviceProfile?.enabled == true {
                throw HeadphoneDeviceProfileError.speakerProfileConflict
            }
        }

        let previousEngineConfiguration = engine.outputDeviceProfileConfiguration
        let previousState = systemProfiles[index].state
        do {
            try engine.replaceOutputDeviceProfileConfiguration(configuration)
            systemProfiles[index].state.outputDeviceProfile = configuration
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceOutputDeviceProfileConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    /// E37 S4b (G20): saves a measured device-offset table into the selected Playback System. The running engine already holds
    /// it (the measurement committed it), so this only updates the stored profile and writes the archive.
    func storeDeviceOffsets(_ table: DeviceOffsetTable?) {
        guard setupChangeRefusal() == nil, let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }),
              var profile = systemProfiles[index].state.outputDeviceProfile else { return }
        let previous = systemProfiles[index].state
        profile.deviceOffsets = table
        systemProfiles[index].state.outputDeviceProfile = profile
        do {
            try persistThrowing()
        } catch {
            systemProfiles[index].state = previous
            lastErrorDescription = error.localizedDescription
        }
    }

    func replaceSelectedSystemHeadphoneDeviceProfile(
        _ configuration: HeadphoneDeviceProfileConfiguration?,
        fittedResponseID: UUID? = nil,
        targetShaping: HeadphoneTargetShaping? = nil,
        autoHeadroom: Bool? = nil
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        // E39 S6d (G68): refused whole while the stored crossover is not loaded; see `storedCrossoverBlock`.
        if let block = storedCrossoverBlock { throw block }
        if configuration?.enabled == true {
            if systemProfiles[index].state.outputDeviceProfile?.enabled == true {
                throw HeadphoneDeviceProfileError.speakerProfileConflict
            }
            if systemProfiles[index].state.outputRouting?.enabled == true {
                throw HeadphoneDeviceProfileError.legacyPhysicalRoutingConflict
            }
        }
        let previousEngineConfiguration = engine.headphoneDeviceProfileConfiguration
        let previousState = systemProfiles[index].state
        do {
            try engine.replaceHeadphoneDeviceProfileConfiguration(configuration)
            systemProfiles[index].state.headphoneDeviceProfile = configuration
            if let configuration, FeatureFlags().isEnabled(.headphonesPage) {
                var list = systemProfiles[index].state.headphoneList ?? HeadphoneList()
                list.updateSelected(
                    profile: configuration, fittedResponseID: fittedResponseID, targetShaping: targetShaping, autoHeadroom: autoHeadroom)
                systemProfiles[index].state.headphoneList = list
            }
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceHeadphoneDeviceProfileConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    /// E13 S10: today's single saved headphone profile becomes the first entry of the list. Idempotent; a system
    /// with no saved headphones gets no list until one is added or applied.
    func ensureSelectedSystemHeadphoneList() {
        guard FeatureFlags().isEnabled(.headphonesPage),
              let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }),
              systemProfiles[index].state.headphoneList == nil,
              let migrated = HeadphoneList.migrating(systemProfiles[index].state.headphoneDeviceProfile) else { return }
        systemProfiles[index].state.headphoneList = migrated
        try? persistThrowing()
    }

    /// Edits the list of the selected Playback System and, when the selection (or the selected entry's correction)
    /// changed, plays the new selected entry through the same engine path as Apply: a live edit where the planner
    /// allows it, a faded reconfigure otherwise. The engine and the stored state roll back together on failure.
    func editSelectedSystemHeadphoneList(
        _ change: (inout HeadphoneList) throws -> Void
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        // E39 S6d (G68): refused whole while the stored crossover is not loaded; see `storedCrossoverBlock`.
        if let block = storedCrossoverBlock { throw block }
        let previousState = systemProfiles[index].state
        var list = previousState.headphoneList
            ?? HeadphoneList.migrating(previousState.headphoneDeviceProfile) ?? HeadphoneList()
        try change(&list)
        var active = list.selected?.profile
        if var next = active {
            // The mode (headphone correction on or off) belongs to the listener, not the pair.
            next.enabled = previousState.headphoneDeviceProfile?.enabled ?? next.enabled
            // E39 S6d: a pair added with no output selected names none, and the next launch would drop a system whose
            // enabled correction has no output. It plays where the pair before it did.
            if next.enabled, next.outputDeviceUID == nil {
                guard let uid = previousState.headphoneDeviceProfile?.outputDeviceUID ?? engine.selectedOutputDevice?.uid
                else { throw HeadphoneDeviceProfileError.outputDeviceRequired }
                next.outputDeviceUID = uid
            }
            active = next
            if let id = list.selectedID, let i = list.entries.firstIndex(where: { $0.id == id }) {
                list.entries[i].profile = next
            }
        }
        if active?.enabled == true {
            if previousState.outputDeviceProfile?.enabled == true { throw HeadphoneDeviceProfileError.speakerProfileConflict }
            if previousState.outputRouting?.enabled == true { throw HeadphoneDeviceProfileError.legacyPhysicalRoutingConflict }
        }
        let previousEngineConfiguration = engine.headphoneDeviceProfileConfiguration
        do {
            if active != previousState.headphoneDeviceProfile {
                try engine.replaceHeadphoneDeviceProfileConfiguration(active)
            }
            systemProfiles[index].state.headphoneList = list
            systemProfiles[index].state.headphoneDeviceProfile = active
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceHeadphoneDeviceProfileConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    func replaceSelectedSystemSpeakerDriverProcessing(
        _ configuration: SpeakerDriverProcessingConfiguration
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        // E39 S6d (G68): refused whole while the stored crossover is not loaded; see `storedCrossoverBlock`.
        if let block = storedCrossoverBlock { throw block }
        try configuration.validateStructure()

        let previousEngineConfiguration = engine.speakerDriverProcessingConfiguration
        let previousState = systemProfiles[index].state
        do {
            try engine.replaceSpeakerDriverProcessingConfiguration(configuration)
            systemProfiles[index].state.speakerDriverProcessing = configuration.isNeutral ? nil : configuration
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceSpeakerDriverProcessingConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    func replaceSelectedSystemBassManagement(
        _ configuration: BassManagementConfiguration
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        // E39 S6d: the stored bass management belongs to the crossover that is not loaded; the engine's does not.
        if let block = storedCrossoverBlock { throw block }
        if let outputDeviceProfile = systemProfiles[index].state.outputDeviceProfile,
           outputDeviceProfile.enabled {
            try outputDeviceProfile.validateStructure(bassManagementEnabled: configuration.enabled)
        }

        let previousEngineConfiguration = engine.bassManagementConfiguration
        let previousState = systemProfiles[index].state
        do {
            try engine.replaceBassManagementConfiguration(configuration)
            systemProfiles[index].state.bassManagement = configuration
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceBassManagementConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    func setSelectedSystemBassManagementEnabled(_ enabled: Bool) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        var configuration = systemProfiles[index].state.bassManagement
        configuration.enabled = enabled
        try replaceSelectedSystemBassManagement(configuration)
    }

    func replaceSelectedSystemActiveQuietZone(
        _ configuration: ActiveQuietZoneConfiguration
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(
                where: { $0.id == selectedSystemProfileID }
              ) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        _ = try configuration.validated()
        let previousState = systemProfiles[index].state
        do {
            systemProfiles[index].state.activeQuietZone =
                configuration
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    func replaceSelectedSystemAmbientCompensation(
        _ configuration: AmbientCompensationConfiguration
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(
                where: { $0.id == selectedSystemProfileID }
              ) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        _ = try configuration.validated()
        let previousState = systemProfiles[index].state
        do {
            systemProfiles[index].state.ambientCompensation = configuration
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    func replaceSelectedSystemRoomCorrection(
        _ configuration: RoomCorrectionConfiguration,
        calibrationSummary summary: RoomCorrectionCalibrationSummary?
    ) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        if !configuration.enabled { roomCorrectionOffCount += 1 }  // every Off: the switch, an undo, a revert (E30 G44)
        try engine.requireNoSetupChange()
        if let block = storedCrossoverBlock { throw block }  // E39 S6f (G53): as for the output device profile
        if let summary, summary.schemaVersion != RoomCorrectionCalibrationSummary.currentSchemaVersion {
            throw ProductProfileError.roomCorrectionCalibrationVersion(summary.schemaVersion)
        }

        let previousEngineConfiguration = engine.roomCorrectionConfiguration
        let previousState = systemProfiles[index].state
        do {
            try engine.replaceRoomCorrectionConfiguration(configuration)
            systemProfiles[index].state.roomCorrection = configuration
            systemProfiles[index].state.roomCorrectionCalibration = summary
            if previousState.roomCorrectionCalibration != summary { restampCalibration(at: index, summary: summary) }
            try persistThrowing()
            lastErrorDescription = nil
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceRoomCorrectionConfiguration(previousEngineConfiguration)
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    func setSelectedSystemRoomCorrectionEnabled(_ enabled: Bool) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        // E10 S11: a snapshot restore can leave another preset playing than the stored correction; switch what plays.
        let restored = restoredSeatPresetCorrection
        var configuration = restored?.correction ?? systemProfiles[index].state.roomCorrection
        configuration.enabled = enabled
        try replaceSelectedSystemRoomCorrection(
            configuration,
            calibrationSummary: restored?.summary ?? systemProfiles[index].state.roomCorrectionCalibration
        )
    }

    func setSelectedSystemRoomCorrectionCalibration(_ summary: RoomCorrectionCalibrationSummary?) {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }), setupChangeRefusal() == nil else { return }
        if let summary, summary.schemaVersion != RoomCorrectionCalibrationSummary.currentSchemaVersion {
            lastErrorDescription = ProductProfileError
                .roomCorrectionCalibrationVersion(summary.schemaVersion)
                .localizedDescription
            return
        }
        systemProfiles[index].state.roomCorrectionCalibration = summary
        lastErrorDescription = nil
        persist()
    }

    /// E39 S6f (G62): the next system is applied before the selected one goes, so the engine never keeps a deleted system's
    /// setup under another one's name. When it is refused nothing is deleted. The last system is replaced by a default one
    /// that keeps what plays now.
    func deleteSelectedSystemProfile() {
        guard let selectedSystemProfileID, setupChangeRefusal() == nil else { return }
        let name = selectedSystemProfileName
        let others = systemProfiles.filter { $0.id != selectedSystemProfileID }
        let playing = captureSystemState()
        if others.isEmpty {
            if let block = storedCrossoverBlock {
                lastErrorDescription = "“\(name)” was not deleted. \(block.localizedDescription)"
                return
            }
        } else if let next = others.first(where: { hardwareMappingRequirement(for: $0.id) == nil }) {
            if case .refused(let reason) = selectSystemProfile(next.id) {
                lastErrorDescription = "“\(name)” was not deleted because “\(next.name)” could not be applied. \(reason)"
                return
            }
        } else {
            lastErrorDescription = "“\(name)” was not deleted: the devices of the other Playback Systems need to be reviewed first."
            return
        }
        systemProfiles.removeAll { $0.id == selectedSystemProfileID }
        hardwareMappingRequirements.removeAll {
            $0.systemProfileID == selectedSystemProfileID
        }
        outputBindings.removeProfile(selectedSystemProfileID)
        ensureDefaultSystemProfile(keeping: playing)
        persist()
    }

    func clearError() { lastErrorDescription = nil }

    /// E39 S6d: playback did not start again after a system switch stopped it.
    func reportRestartFailure(_ error: Error) {
        undoSystemVolumeAfterRefusedStart()  // E30 S5
        lastErrorDescription = error.localizedDescription
    }

    /// E39 S6f: a setup change was refused or undone. No start is involved, so a restored volume stays (E30 S5).
    func reportSetupFailure(_ error: Error) { lastErrorDescription = error.localizedDescription }

    /// Shows and returns why the selected system cannot be changed while a setup change starts playback again.
    private func setupChangeRefusal() -> String? {
        guard engine.transport.setupChangeRunning else { return nil }
        reportSetupFailure(SpeakerSetupRefusal.changeRunning)
        return lastErrorDescription
    }

    func captureContentState() -> ContentPresetState {
        var eq = engine.stereoEQConfiguration
        switch eq.channelMode {
        case .linked: eq.setEditChannel(.linked)
        case .independent: eq.setEditChannel(.left)
        case .midSide: eq.setEditChannel(.mid)
        }
        let gain = engine.gainConfiguration
        var dynamics = engine.dynamicsConfiguration
        dynamics.spectralDenoiser.profileCommand = .none
        return ContentPresetState(
            stereoEQ: eq,
            // The A/B loudness-match trim is a session aid, not part of the profile.
            inputPreampDB: min(
                max(gain.inputPreampDB - eqComparison.matchTrimDB, DSPGainConfiguration.inputPreampRange.lowerBound),
                DSPGainConfiguration.inputPreampRange.upperBound
            ),
            headroomAttenuationDB: gain.headroomAttenuationDB,
            dynamics: dynamics,
            audioUnitRack: audioUnitHost.presetRackConfiguration,
            autoPreampEnabled: autoPreamp.isOn,
            preampTrimDB: autoPreamp.trimDB
        )
    }

    /// E36 S12 (G77): the Output Routing page's rebuild of a system whose old routing was not converted. Turns the old
    /// routing off and stores the rebuilt speakers as one change; a refusal puts both back. Only while stopped.
    func rebuildSelectedSystemFromLegacyRouting(_ document: OutputSetupDocument, groupsEnabled: Bool? = nil) throws {
        guard var legacy = engine.multiOutputRoutingConfiguration, legacy.enabled,
              let id = selectedSystemProfileID, let index = systemProfiles.firstIndex(where: { $0.id == id }) else {
            return try replaceSelectedOutputSetupDocument(document, groupsEnabled: groupsEnabled)
        }
        guard engine.lifecycleState == .idle else { throw MultiOutputRoutingError.routingChangeRequiresIdle }
        try engine.requireNoSetupChange()
        try requireHighOutputsFiltered(
            by: document.routing, from: legacy, mainsSub: engine.bassManagementConfiguration.physicalOutputMode == .mainsSub)
        let previousState = systemProfiles[index].state
        let previousLegacy = legacy
        let previousBass = engine.bassManagementConfiguration
        let previousDriver = engine.speakerDriverProcessingConfiguration
        legacy.enabled = false
        var bass = previousBass
        bass.releaseOldPhysicalRouting()
        do {
            // Stored first: with the old routing still stored, its crossover would read as not loaded and refuse the write.
            systemProfiles[index].state.outputRouting = legacy
            systemProfiles[index].state.speakerRouting = nil
            systemProfiles[index].state.bassManagement = bass
            systemProfiles[index].state.speakerDriverProcessing = nil  // carried into the rebuilt ways
            try engine.replaceMultiOutputRoutingConfiguration(legacy)
            try engine.replaceBassManagementConfiguration(bass)
            try engine.replaceSpeakerDriverProcessingConfiguration(SpeakerDriverProcessingConfiguration())
            // Last, so nothing can fail after the new speakers are in place; it stores the fields above with them.
            try replaceSelectedOutputSetupDocument(document, groupsEnabled: groupsEnabled)
        } catch {
            systemProfiles[index].state = previousState
            try? engine.replaceSpeakerDriverProcessingConfiguration(previousDriver)
            try? engine.replaceBassManagementConfiguration(previousBass)
            try? engine.replaceMultiOutputRoutingConfiguration(previousLegacy)
            try? persistThrowing()
            lastErrorDescription = error.localizedDescription
            throw error
        }
    }

    /// An old mid or high output may drive a tweeter. Without an old crossover to copy, a rebuild can make it a full-range
    /// speaker, which is refused.
    private func requireHighOutputsFiltered(
        by routing: SpeakerRoutingConfiguration?, from legacy: MultiOutputRoutingConfiguration, mainsSub: Bool
    ) throws {
        let ways = routing?.speakers.flatMap(\.ways) ?? []
        // Only an old mains-and-sub split leaves the mains to bass management.
        let bassSplits = mainsSub && routing?.speakers.contains { $0.source.kind == .sub } == true
        for route in legacy.enabledRoutes {
            guard [.leftMid, .rightMid, .leftHigh, .rightHigh].contains(route.bus), !bassSplits,
                  let way = ways.first(where: { $0.endpoint == route.destination }), way.highPass == nil else { continue }
            throw SpeakerSetupRefusal.crossoverLost(speaker: route.name.isEmpty ? route.bus.displayName : route.name)
        }
    }

    func captureSystemState() -> PlaybackSystemState {
        let gain = engine.gainConfiguration
        return PlaybackSystemState(
            associatedOutputUID: engine.routeConfiguration.selectedOutputUID,
            outputGainDB: gain.outputGainDB,
            playback: PlaybackSystemControlState(engine.playbackControlConfiguration),
            bassManagement: engine.bassManagementConfiguration,
            roomCorrection: engine.roomCorrectionConfiguration,
            roomCorrectionCalibration: playingCorrectionCalibration,
            outputRouting: engine.multiOutputRoutingConfiguration,
            outputDeviceProfile: engine.outputDeviceProfileConfiguration,
            headphoneDeviceProfile: engine.headphoneDeviceProfileConfiguration,
            headphoneList: selectedSystemProfile?.state.headphoneList,
            speakerDriverProcessing: engine.speakerDriverProcessingConfiguration.isNeutral
                ? nil
                : engine.speakerDriverProcessingConfiguration,
            speakerIR: engine.speakerIRConfiguration,
            ambientCompensation:
                selectedSystemProfile?.state.ambientCompensation,
            activeQuietZone:
                selectedSystemProfile?.state.activeQuietZone,
            // E39 S6d: with a legacy routing on the engine holds none; the stored one was migrated from it.
            speakerRouting: engine.multiOutputRoutingConfiguration?.enabled == true
                ? selectedSystemProfile?.state.speakerRouting : engine.speakerRoutingConfiguration,
            systemArrangement: selectedSystemProfile?.state.systemArrangement,
            calibrationRecord: selectedSystemProfile?.state.calibrationRecord,
            correctionStrength: selectedSystemProfile?.state.correctionStrength
        )
    }

    // MARK: Calibration record (E12 S15)

    /// The stamp of the live system: engine routing, bass and trims, with the selected profile's arrangement.
    func currentCalibrationStamp() -> SystemCalibrationStamp {
        SystemCalibrationStamp(
            outputUID: engine.routeConfiguration.selectedOutputUID,
            arrangement: selectedSystemProfile?.state.systemArrangement,
            outputRouting: engine.multiOutputRoutingConfiguration,
            speakerRouting: engine.speakerRoutingConfiguration,
            bass: engine.bassManagementConfiguration)
    }

    /// E30 S2: stores the correction strength (clamped to 0...1; 1 is stored as nil) on the selected system.
    func setSelectedSystemCorrectionStrength(_ strength: Double) {
        guard let index = selectedSystemProfileIndex, strength.isFinite else { return }
        let clamped = min(max(strength, 0), 1)
        systemProfiles[index].state.correctionStrength = clamped == 1 ? nil : clamped
        persist()
    }

    /// E30 G43: `strength` again on system `systemID`, unless something else than `changed` is stored there by now.
    func putBackCorrectionStrength(_ strength: Double, over changed: Double, systemID: UUID) {
        guard let index = systemProfiles.firstIndex(where: { $0.id == systemID }),
              systemProfiles[index].state.effectiveCorrectionStrength == changed else { return }
        systemProfiles[index].state.correctionStrength = strength == 1 ? nil : strength
        persist()
    }

    /// E39 S6i (G109): what a setup run stored beside the speakers goes back to what it was in `earlier`.
    func putBackSetupRecords(from earlier: PlaybackSystemState) throws {
        guard var state = selectedSystemProfile?.state else { return }
        state.takeSetupRecords(from: earlier)
        try storeSelectedSystemState(state)
    }

    /// Stores a passing verification of `designID` on the selected system, stamped with the live system. A new
    /// verification clears the "I moved something" mark.
    func recordSystemVerification(designID: UUID, date: Date = Date()) {
        guard let index = selectedSystemProfileIndex else { return }
        var record = systemProfiles[index].state.calibrationRecord ?? SystemCalibrationRecord()
        record.verifiedDesignID = designID
        record.verifiedDate = date
        record.stamp = currentCalibrationStamp()
        record.stampDate = date
        record.movedDate = nil
        record.measuredDrivers = SpeakerDriverTable.measuredBaseline(routing: engine.speakerRoutingConfiguration)
        systemProfiles[index].state.calibrationRecord = record
        persist()
    }

    /// "I moved something": the speakers or the seat moved, so the calibration is out of date until it is redone.
    func markSystemMoved(date: Date = Date()) {
        guard let index = selectedSystemProfileIndex else { return }
        var record = systemProfiles[index].state.calibrationRecord ?? SystemCalibrationRecord()
        record.movedDate = date
        systemProfiles[index].state.calibrationRecord = record
        persist()
    }

    /// E12 S16 (G18): remembers the speaker feeds the alignment measured.
    func recordMeasuredFeeds(left: SpeakerFeedCalibration, right: SpeakerFeedCalibration) {
        guard let index = selectedSystemProfileIndex else { return }
        var record = systemProfiles[index].state.calibrationRecord ?? SystemCalibrationRecord()
        record.measuredFeeds = MeasuredFeedCalibration(left: left, right: right)
        systemProfiles[index].state.calibrationRecord = record
        persist()
    }

    /// E12 S16 (G91): called before a manual change to a system that already has alignment or bass set. A system with
    /// no stamp (nothing deployed or verified) takes one of its state before the change, so the change reads as "out of
    /// date" afterwards. A stamp already there is left alone.
    func stampBeforeManualChange(hadConfiguration: Bool) {
        store(manualChangeStamp: manualChangeStamp(hadConfiguration: hadConfiguration))
    }

    /// The stamp a manual change needs, taken before it; nil when it needs none. `store` keeps it once the change is made.
    func manualChangeStamp(hadConfiguration: Bool) -> SystemCalibrationStamp? {
        guard hadConfiguration, let index = selectedSystemProfileIndex,
              systemProfiles[index].state.calibrationRecord?.stamp == nil else { return nil }
        return currentCalibrationStamp()
    }

    func store(manualChangeStamp stamp: SystemCalibrationStamp?) {
        guard let stamp, let index = selectedSystemProfileIndex else { return }
        var record = systemProfiles[index].state.calibrationRecord ?? SystemCalibrationRecord()
        record.stamp = stamp
        record.stampDate = Date()
        systemProfiles[index].state.calibrationRecord = record
        persist()
    }

    private var selectedSystemProfileIndex: Int? {
        guard let selectedSystemProfileID else { return nil }
        return systemProfiles.firstIndex { $0.id == selectedSystemProfileID }
    }

    /// Re-stamps after a correction is deployed: the verification stays only when it names the new design.
    private func restampCalibration(at index: Int, summary: RoomCorrectionCalibrationSummary?) {
        guard let summary else { return }
        var record = systemProfiles[index].state.calibrationRecord ?? SystemCalibrationRecord()
        if record.verifiedDesignID != summary.activeDesignID {
            record.verifiedDesignID = nil
            record.verifiedDate = nil
        }
        record.stamp = currentCalibrationStamp()
        record.stampDate = Date()
        record.movedDate = nil
        systemProfiles[index].state.calibrationRecord = record
    }

    /// E25 S3: stores the outputs and speaker arrangement on the selected system. Stored state only; the wizard
    /// applies the compiled configuration separately. nil clears it.
    func replaceSelectedSystemArrangement(_ arrangement: SystemArrangement?) throws {
        guard let selectedSystemProfileID,
              let index = systemProfiles.firstIndex(where: { $0.id == selectedSystemProfileID }) else {
            throw ProductProfileError.selectedSystemProfileRequired
        }
        try engine.requireNoSetupChange()
        let previous = systemProfiles[index].state.systemArrangement
        systemProfiles[index].state.systemArrangement = arrangement
        do { try persistThrowing() } catch {
            systemProfiles[index].state.systemArrangement = previous
            throw error
        }
    }

    func applyContentStateWithoutAudioUnitRack(
        _ state: ContentPresetState
    ) throws {
        eqAudition.stop()
        eqComparison.reset()
        let previous = captureContentState()
        do {
            autoPreamp.restore(isOn: state.autoPreampEnabled, trimDB: state.preampTrimDB)
            let gain = state.composingGain(over: engine.gainConfiguration)
            try engine.replaceStereoEQConfiguration(state.stereoEQ)
            try engine.replaceDynamicsConfiguration(state.dynamics)
            try engine.replaceGainConfiguration(gain)
            // E33 S3: the profile's preamp becomes the model's manual term (or, with auto on, the rule re-applies).
            autoPreamp.reconcile()
        } catch {
            let rollbackGain = previous.composingGain(over: engine.gainConfiguration)
            autoPreamp.restore(isOn: previous.autoPreampEnabled, trimDB: previous.preampTrimDB)
            try? engine.replaceStereoEQConfiguration(previous.stereoEQ)
            try? engine.replaceDynamicsConfiguration(previous.dynamics)
            try? engine.replaceGainConfiguration(rollbackGain)
            autoPreamp.reconcile()
            throw error
        }
    }

    func commitContentPresetSelection(_ id: UUID) {
        guard contentPresets.contains(where: { $0.id == id }) else { return }
        selectedContentPresetID = id
        clearWorkingContentState()
        lastErrorDescription = nil
        persist()
    }

    /// E31 S7 (G18): internal so a configuration snapshot restore applies content the same way a preset switch does.
    func applyContentState(_ state: ContentPresetState) throws {
        let previous = captureContentState()
        do {
            try applyContentStateWithoutAudioUnitRack(state)
            try audioUnitHost.replaceRackConfiguration(state.audioUnitRack)
        } catch {
            try? applyContentStateWithoutAudioUnitRack(previous)
            try? audioUnitHost.replaceRackConfiguration(previous.audioUnitRack)
            throw error
        }
    }

    private func applySystemState(_ state: PlaybackSystemState, profileName: String) throws {
        try engine.requireNoSetupChange()
        let previous = captureSystemState()
        let previousOutputUID = engine.routeConfiguration.selectedOutputUID
        do {
            if !ignoresAssociatedOutput(), let associated = outputToSelect(state),
               associated != engine.routeConfiguration.selectedOutputUID {
                guard engine.lifecycleState == .idle else {
                    throw ProductProfileError.outputChangeRequiresIdle(profile: profileName)
                }
                try engine.selectOutput(uid: associated)
            }
            // E31 S7 part 2b (G28): the whole switch, and a refusal's rollback, is one faded publish. E39 S6d: a changed
            // crossover stops playback first and starts it again once the new system, or the rollback, is in place.
            try engine.stoppingForCrossoverChange(
                to: state.activeSpeakerRouting, groupChanges: changesOutputGroup(state)
            ) {
                try engine.batchingGraphPublishes {
                    do { try applySystemEngineState(state) } catch {
                        _ = try? applySystemEngineState(previous, bestEffort: true)
                        throw error
                    }
                }
            }
            systemRestoreFailure = nil
            missingSetupParts = []
        } catch {
            systemRestoreFailure = error.localizedDescription
            if engine.lifecycleState == .idle,
               engine.routeConfiguration.selectedOutputUID != previousOutputUID {
                try? engine.selectOutput(uid: previousOutputUID)
            }
            // A refused output, or a batch whose publish failed (the old graph still renders): put the engine state back.
            // After an in-batch rollback this is a no-op.
            let lost = (try? engine.batchingGraphPublishes {
                try applySystemEngineState(previous, bestEffort: true)
            }) ?? []
            throw namingPartsNotRestored(lost, after: error)
        }
    }

    /// The one engine setter order for a playback system (a profile switch, the launch restore and, E31 S7 G18, a
    /// configuration snapshot restore). Validates first, then sets each domain through its validated setter. Its callers
    /// run it inside `AudioIOEngine.batchingGraphPublishes` (E31 S7 part 2b, G28), so the setters' publishes become one
    /// faded publish of the final graph. `bestEffort` is the rollback: no validation, and a refused setter
    /// does not stop the ones after it; the names of the refused ones are returned. Never selects an output and never reads
    /// or sets an arm. `setupChange` (E39 S6f) is `commit`: the profile and headphone parts that stay are not taken out on
    /// the way, the bass switch goes on before the routing and off after it, and a routing change on a running session is
    /// set live.
    @discardableResult
    func applySystemEngineState(
        _ state: PlaybackSystemState, bestEffort: Bool = false, setupChange: Bool = false
    ) throws -> [String] {
        // E39 S5 (G7): the stored group (arrangement, else routing) is the transport's; the engine ignores it with the flag off.
        engine.setOutputGroup(state.systemArrangement?.outputs.group ?? state.speakerRouting?.outputGroup)
        if !bestEffort {
            if state.outputRouting?.enabled == true, state.outputDeviceProfile?.enabled == true {
                throw OutputDeviceProfileError.legacyPhysicalRoutingConflict
            }
            if state.headphoneDeviceProfile?.enabled == true {
                if state.outputRouting?.enabled == true {
                    throw HeadphoneDeviceProfileError.legacyPhysicalRoutingConflict
                }
                if state.outputDeviceProfile?.enabled == true {
                    throw HeadphoneDeviceProfileError.speakerProfileConflict
                }
            }
            if let outputDeviceProfile = state.outputDeviceProfile, outputDeviceProfile.enabled {
                try outputDeviceProfile.validateStructure(
                    bassManagementEnabled: state.bassManagement.enabled
                )
            }
        }
        var refused: [String] = []
        func step(_ name: String, _ body: () throws -> Void) throws {
            do {
                try engine.observeSetupWrite(name)
                try body()
                refused.removeAll { $0 == name }
            } catch {
                guard bestEffort else { throw error }
                if !refused.contains(name) { refused.append(name) }
            }
        }
        let playback = state.playback.applying(to: engine.playbackControlConfiguration)
        let gain = state.composingGain(over: engine.gainConfiguration)
        // Remove the previous system's semantic routing contract before
        // applying bass/routing state owned by the target system. The target
        // profile is reinstalled only after its bass-management dependency.
        if !setupChange || state.headphoneDeviceProfile != engine.headphoneDeviceProfileConfiguration {
            try step("headphone profile") { try engine.replaceHeadphoneDeviceProfileConfiguration(nil) }
        }
        // E38 S52 (G201): a change of speaker trims alone leaves the playing layout in place; it is set live below.
        if !setupChange || (state.outputDeviceProfile != engine.outputDeviceProfileConfiguration
                            && !engine.takesLiveSpeakerTrims(from: state.outputDeviceProfile)) {
            try step("speaker output profile") { try engine.replaceOutputDeviceProfileConfiguration(nil) }
        }
        // E39 S6d: the routing goes from the old one to the new one in one step, after the bass switch it depends on; a
        // legacy routing needs it out of the way first. A changed crossover never gets here with its session running.
        let legacyOwnsOutputs = state.outputRouting?.enabled == true
        if legacyOwnsOutputs { engine.restoreSpeakerRoutingConfiguration(nil) }
        try step("physical output routing") { try engine.replaceMultiOutputRoutingConfiguration(state.outputRouting) }
        try step("driver processing") {
            try engine.replaceSpeakerDriverProcessingConfiguration(
                state.speakerDriverProcessing ?? SpeakerDriverProcessingConfiguration()
            )
        }
        try step("playback controls") { try engine.replacePlaybackControlConfiguration(playback) }
        let bassOffLast = setupChange && !state.bassManagement.enabled
        let bassBefore = engine.bassManagementConfiguration.enabled
        if !bassOffLast {
            try step("bass management") { try engine.replaceBassManagementConfiguration(state.bassManagement) }
        }
        if !legacyOwnsOutputs {
            try step("speaker wiring and crossover") {
                let changes = state.speakerRouting != engine.speakerRoutingConfiguration
                    || bassBefore != state.bassManagement.enabled
                if setupChange, changes, engine.transportSessionBuilt || !bestEffort {
                    try engine.setSetupRouting(state.speakerRouting, bassOn: state.bassManagement.enabled)
                } else {
                    engine.restoreSpeakerRoutingConfiguration(state.speakerRouting)
                }
            }
        }
        if bassOffLast {
            try step("bass management") { try engine.replaceBassManagementConfiguration(state.bassManagement) }
        }
        try step("speaker output profile") { try engine.replaceOutputDeviceProfileConfiguration(state.outputDeviceProfile) }
        try step("gain") { try engine.replaceGainConfiguration(gain) }
        try step("room correction") { try engine.replaceRoomCorrectionConfiguration(state.roomCorrection) }
        try step("speaker impulse response") { try engine.replaceSpeakerIRConfiguration(state.speakerIR) }
        try step("headphone profile") {
            try engine.replaceHeadphoneDeviceProfileConfiguration(state.headphoneDeviceProfile)
        }
        try step("speaker arrangement") { try applyStoredArrangement(state) }
        return refused
    }

    /// E25 S8c: the stored arrangement (migrated from older profiles) is compiled
    /// and its stereo alignment and program fold-down are applied, so a profile load and the launch restore give the
    /// same graph as the setup wizard. Stereo programs have no fold, so the plan is nil.
    private func applyStoredArrangement(_ state: PlaybackSystemState) throws {
        let detected = Int(engine.selectedOutputDevice?.outputChannelCount ?? 0)
        guard let arrangement = SystemArrangementMigration.migrated(state, detectedChannelCount: detected)
            .systemArrangement else {
            try engine.applyStereoAlignment(nil)
            try engine.applyProgramFoldDown(nil)
            try engine.applySpeaker3D(Speaker3DSettings())
            return
        }
        let compiled: CompiledArrangement
        switch SystemArrangementCompiler.compile(
            arrangement, preserving: state.outputDeviceProfile, allowsOutputGroups: FeatureFlags().isEnabled(.multiDAC)) {
        case .success(let value): compiled = value
        case .failure(let issue): throw issue
        }
        try engine.applyStereoAlignment(compiled.stereoAlignment)
        let plan = arrangement.foldDown.flatMap { ProgramFoldDownPlan(layout: arrangement.layout, foldDown: $0) }
        try engine.applyProgramFoldDown(plan)
        // E35 S3: the canceller follows the profile; with the flag off it stays off whatever the file says.
        try engine.applySpeaker3D(FeatureFlags().isEnabled(.speaker3D) ? arrangement.speaker3D ?? Speaker3DSettings() : Speaker3DSettings())
    }

    /// E33 S15 (decision 14, v1 not shipped): a stored Cinema whose Dynamics are still the old factory ones gets the new ones, and
    /// Cinema Night is added once. A Cinema the user edited, a user copy of Cinema and every other preset are never rewritten.
    /// Runs once per archive (`factoryRefreshRevision`), so deleting Cinema Night keeps it deleted.
    func refreshFactoryContentPresets() {
        if let index = userContentPresets.firstIndex(where: {
            $0.id == Self.cinemaPresetID && $0.origin == .factory && $0.state.dynamics == Self.legacyCinemaDynamics()
        }) {
            userContentPresets[index].state.dynamics = Self.cinemaDynamics()
        }
        if !userContentPresets.contains(where: { $0.id == Self.cinemaNightPresetID }),
           let night = Self.factoryContentPresets.first(where: { $0.id == Self.cinemaNightPresetID }) {
            let at = userContentPresets.firstIndex { $0.id == Self.cinemaPresetID }.map { $0 + 1 } ?? userContentPresets.count
            userContentPresets.insert(night, at: at)
        }
    }

    private func ensureContentPresetsSeeded() {
        guard !didLoadArchive, userContentPresets.isEmpty else { return }
        userContentPresets = Self.factoryContentPresets
        selectedContentPresetID = Self.referencePresetID
        persist()
    }

    private func ensureDefaultSystemProfile(keeping playing: PlaybackSystemState? = nil) {
        guard systemProfiles.isEmpty else { return }
        var state = playing ?? captureSystemState()
        // A first launch never has settings that do not fit together; start plain rather than store what cannot reload.
        if !Self.storedSystemTopologyIsValid(state) { state = PlaybackSystemState() }
        systemProfiles = [
            PlaybackSystemProfile(
                id: Self.defaultSystemID,
                name: "Default System",
                state: state
            ),
        ]
        selectedSystemProfileID = Self.defaultSystemID
        persist()
    }

    func makeBackupSnapshot() -> ProductProfileBackupSnapshot {
        ProductProfileBackupSnapshot(
            contentPresets: userContentPresets,
            systemProfiles: systemProfiles,
            selectedContentPresetID: selectedContentPresetID,
            selectedSystemProfileID: selectedSystemProfileID,
            hardwareMappingRequirements: hardwareMappingRequirements,
            outputBindings: outputBindings.isEmpty && !outputBindings.seeded ? nil : outputBindings,
            storesCrossovers: true,
            deviceOffsets: engine.deviceOffsetsForBackup
        )
    }

    /// Restores portable product state without giving the backup authority to
    /// bind unavailable hardware. Exact stable UIDs are retained for review;
    /// systems whose referenced devices are not present are persisted as
    /// Needs Mapping and cannot auto-activate.
    func restoreBackupSnapshot(
        _ snapshot: ProductProfileBackupSnapshot,
        availableOutputUIDs: Set<String>? = nil,
        recomputeHardwareRequirements: Bool = true,
        now: Date = Date()
    ) throws -> ProductProfileRestoreReport {
        guard engine.lifecycleState == .idle else {
            throw ProductProfileError.backupRestoreRequiresIdle
        }
        try engine.requireNoSetupChange()
        try snapshot.validate()
        guard snapshot.systemProfiles.allSatisfy({
            Self.storedSystemTopologyIsValid($0.state)
        }) else {
            throw ProductProfileError.invalidBackupSnapshot
        }

        let previousContent = userContentPresets
        let previousSystems = systemProfiles
        let previousContentID = selectedContentPresetID
        let previousSystemID = selectedSystemProfileID
        let previousRequirements = hardwareMappingRequirements
        let previousBindings = outputBindings

        do {
            outputBindings = (snapshot.outputBindings ?? OutputProfileBindings())
                .pruned(validProfileIDs: Set(snapshot.systemProfiles.map(\.id)))
            userContentPresets = snapshot.contentPresets
            systemProfiles = snapshot.systemProfiles.map(\.numberingLanesWithLFE)
            let notSaved = snapshot.storesCrossovers == true ? [] : dropLeftoverSpeakerRouting()
            convertLegacyRoutings()
            // Told either way: the speakers may still be wired for a crossover nothing here applies (E39 S6f, G78).
            let hadCrossover = previousSystems.filter { !$0.state.crossoverDeviceUIDs.isEmpty }.map(\.name)
            let crossoverNotice = ProfileStoreRecovery.restoredWithoutCrossoverNotice(
                notSaved: notSaved,
                replaced: systemProfiles.isEmpty || systemProfiles.contains { !$0.state.crossoverDeviceUIDs.isEmpty } ? [] : hadCrossover)

            if recomputeHardwareRequirements {
                let available = availableOutputUIDs
                    ?? Set(engine.outputDevices.map(\.uid))
                hardwareMappingRequirements = systemProfiles
                    .compactMap { profile in
                        let referenced =
                            profile.state.referencedHardwareDeviceUIDs
                        let missing =
                            referenced.subtracting(available)
                        guard !missing.isEmpty else { return nil }
                        return PlaybackSystemHardwareMappingRequirement(
                            systemProfileID: profile.id,
                            importedDeviceUIDs: Array(referenced),
                            createdAt: now
                        )
                    }
            } else {
                hardwareMappingRequirements =
                    snapshot.hardwareMappingRequirements.filter {
                        requirement in
                        snapshot.systemProfiles.contains {
                            $0.id == requirement.systemProfileID
                        }
                    }
            }

            selectedContentPresetID =
                snapshot.selectedContentPresetID.flatMap { id in
                    userContentPresets.contains { $0.id == id }
                        ? id : nil
                }

            selectedSystemProfileID =
                snapshot.selectedSystemProfileID.flatMap { id in
                    guard systemProfiles.contains(where: {
                        $0.id == id
                    }),
                    hardwareMappingRequirement(for: id) == nil else {
                        return nil
                    }
                    return id
                }

            reconcileSelections()
            // The restore transaction itself never applies imported state.
            // A subsequent explicit user selection may activate a system only
            // after its Needs Mapping gate has cleared.
            didRestoreSelection = true
            try persistThrowing()
            // Last, because it cannot fail. The rollback (no recompute) never got here, so it has nothing to put back.
            if recomputeHardwareRequirements { engine.restoreDeviceOffsets(fromBackup: snapshot.deviceOffsets) }
            lastErrorDescription = nil
            storageNotice = crossoverNotice ?? loadNotice
            return ProductProfileRestoreReport(
                hardwareMappingRequiredSystemIDs:
                    hardwareMappingRequirements.map(\.systemProfileID)
                        .sorted {
                            $0.uuidString < $1.uuidString
                        },
                crossoverNotice: crossoverNotice
            )
        } catch {
            userContentPresets = previousContent
            systemProfiles = previousSystems
            selectedContentPresetID = previousContentID
            selectedSystemProfileID = previousSystemID
            hardwareMappingRequirements = previousRequirements
            outputBindings = previousBindings
            try? persistThrowing()
            throw error
        }
    }

    func confirmSelectedSystemHardwareMapping() {
        guard let selectedSystemProfile else { return }
        let referenced =
            selectedSystemProfile.state.referencedHardwareDeviceUIDs
        let available = Set(engine.outputDevices.map(\.uid))
        let missing = referenced.subtracting(available)
        guard missing.isEmpty else {
            lastErrorDescription =
                "\(selectedSystemProfile.name) still needs mapping for: "
                + missing.sorted().joined(separator: ", ")
            return
        }

        hardwareMappingRequirements.removeAll {
            $0.systemProfileID == selectedSystemProfile.id
        }
        lastErrorDescription = nil
        persist()
    }

    private func reconcileSelections() {
        if let selectedContentPresetID,
           !contentPresets.contains(where: { $0.id == selectedContentPresetID }) {
            self.selectedContentPresetID = nil
        }
        if selectedContentPresetID == nil,
           let fallback = contentPresets.first(where: { $0.id == Self.referencePresetID }) ?? contentPresets.first {
            selectedContentPresetID = fallback.id
        }
        if let selectedSystemProfileID,
           !systemProfiles.contains(where: { $0.id == selectedSystemProfileID }) {
            self.selectedSystemProfileID = systemProfiles.first?.id
        }
    }

    private func uniqueContentName(_ proposed: String) -> String {
        uniqueName(
            proposed,
            existing: Set(contentPresets.map { $0.name.lowercased() }),
            fallback: "My Preset"
        )
    }

    private func uniqueSystemName(_ proposed: String) -> String {
        uniqueName(
            proposed,
            existing: Set(systemProfiles.map { $0.name.lowercased() }),
            fallback: "My System"
        )
    }

    private func uniqueName(_ proposed: String, existing: Set<String>, fallback: String) -> String {
        let trimmed = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? fallback : trimmed
        guard existing.contains(base.lowercased()) else { return base }
        var suffix = 2
        while existing.contains("\(base) \(suffix)".lowercased()) {
            suffix += 1
        }
        return "\(base) \(suffix)"
    }

    private static func requireReloadable(_ profiles: [PlaybackSystemProfile]) throws {
        if let profile = profiles.first(where: { !storedSystemTopologyIsValid($0.state) }) {
            throw ProductProfileError.systemCannotReload(profile: profile.name)
        }
    }

    private static func storedSystemTopologyIsValid(_ state: PlaybackSystemState) -> Bool {
        do {
            if let routing = state.outputRouting {
                try routing.validateStructure()
            }
            if state.outputRouting?.enabled == true, state.outputDeviceProfile?.enabled == true {
                return false
            }
            if state.outputRouting?.enabled == true, state.headphoneDeviceProfile?.enabled == true {
                return false
            }
            if state.outputDeviceProfile?.enabled == true, state.headphoneDeviceProfile?.enabled == true {
                return false
            }
            if let profile = state.outputDeviceProfile, profile.enabled {
                try profile.validateStructure(bassManagementEnabled: state.bassManagement.enabled)
            }
            if let ambient = state.ambientCompensation {
                _ = try ambient.validated()
            }
            if let quietZone = state.activeQuietZone {
                _ = try quietZone.validated()
            }
            if let headphone = state.headphoneDeviceProfile, headphone.enabled {
                guard headphone.outputDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                      !headphone.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      headphone.headroomAttenuationDB.isFinite,
                      (0.0...30.0).contains(headphone.headroomAttenuationDB) else {
                    return false
                }
                if headphone.spatialMode == .virtualSpeakers {
                    guard let profile = headphone.binauralProfile else { return false }
                    try profile.validate()
                }
                if let headTracking = headphone.headTracking {
                    try headTracking.validate()
                    if headTracking.enabled && headphone.spatialMode != .virtualSpeakers {
                        return false
                    }
                }
            }
            if let speakerProcessing = state.speakerDriverProcessing {
                try speakerProcessing.validateStructure()
            }
            return true
        } catch {
            return false
        }
    }


    /// E36 S12 part 2 (G77): a system on the old physical routing is converted before anything plays it. One that
    /// cannot be carried exactly keeps its stored settings. Pure and idempotent.
    private func convertLegacyRoutings() {
        for index in systemProfiles.indices {
            if case .converted(let state) = LegacyRoutingConversion.convert(systemProfiles[index].state) {
                systemProfiles[index].state = state
            }
        }
    }

    /// Returns the names of the systems that lost a routing with a crossover in it. `keeping`: the ones known to be the
    /// user's own although the file does not say so (G71).
    @discardableResult
    private func dropLeftoverSpeakerRouting(keeping kept: Set<UUID> = []) -> [String] {
        var lost: [String] = []
        for index in systemProfiles.indices where !kept.contains(systemProfiles[index].id) {
            let state = systemProfiles[index].state.droppingLeftoverSpeakerRouting()
            if state.crossoverDeviceUIDs != systemProfiles[index].state.crossoverDeviceUIDs { lost.append(systemProfiles[index].name) }
            systemProfiles[index].state = state
        }
        return lost
    }

    private func loadArchive() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            let storedContent: [ContentPreset]
            switch archive.schemaVersion {
            case 1:
                storedContent = Self.factoryContentPresets + (archive.userContentPresets ?? [])
            case 2, Archive.currentSchemaVersion:
                storedContent = archive.contentPresets ?? []
            default:
                throw ProductProfileError.persistenceVersion(archive.schemaVersion)
            }
            userContentPresets = storedContent.filter {
                $0.schemaVersion == ContentPreset.currentSchemaVersion
                    && $0.state.schemaVersion == ContentPresetState.currentSchemaVersion
            }
            systemProfiles = archive.systemProfiles.filter {
                $0.schemaVersion == PlaybackSystemProfile.currentSchemaVersion
                    && $0.state.schemaVersion == PlaybackSystemState.currentSchemaVersion
                    && ($0.state.roomCorrectionCalibration == nil
                        || $0.state.roomCorrectionCalibration?.schemaVersion
                            == RoomCorrectionCalibrationSummary.currentSchemaVersion)
                    && Self.storedSystemTopologyIsValid($0.state)
            }.map(\.numberingLanesWithLFE)
            // E39 S6f (G76): what is left out is gone from the next save, so the file is copied first and the user told.
            let used = Set(systemProfiles.map(\.id))
            let leftOut = archive.systemProfiles.filter { !used.contains($0.id) }.map(\.name)
            let presetsLeftOut = storedContent.count - userContentPresets.count
            if !leftOut.isEmpty || presetsLeftOut > 0 {
                loadNotice = ProfileStoreRecovery.leftOutNotice(
                    systems: leftOut, presets: presetsLeftOut, copy: ProfileStoreRecovery.keepCopy(of: storageURL))
                storageNotice = loadNotice
            }
            if archive.storesCrossovers != true {
                dropLeftoverSpeakerRouting(keeping: ProfileStoreRecovery.keptCrossoverIDs(for: storageURL))
            }
            if (archive.factoryRefreshRevision ?? 0) < Self.factoryRefreshRevision, archive.schemaVersion >= 2 {
                refreshFactoryContentPresets()
            }
            selectedContentPresetID = archive.selectedContentPresetID
            selectedSystemProfileID = archive.selectedSystemProfileID
            hardwareMappingRequirements =
                (archive.hardwareMappingRequirements ?? []).filter {
                    requirement in
                    systemProfiles.contains {
                        $0.id == requirement.systemProfileID
                    }
                }
            if let selectedSystemProfileID,
               hardwareMappingRequirement(
                    for: selectedSystemProfileID
               ) != nil {
                self.selectedSystemProfileID = nil
            }
            outputBindings = (archive.outputBindings ?? OutputProfileBindings())
                .pruned(validProfileIDs: Set(systemProfiles.map(\.id)))
            didLoadArchive = true
            if archive.schemaVersion < Archive.currentSchemaVersion {
                persist()
            }
        } catch {
            // E39 S6f (G76): the defaults are saved over this file in a moment, so it is copied first.
            loadNotice = ProfileStoreRecovery.unreadableNotice(copy: ProfileStoreRecovery.keepCopy(of: storageURL))
            storageNotice = loadNotice
            lastErrorDescription = error.localizedDescription
        }
    }

    private func persist() {
        do {
            try persistThrowing()
        } catch {
            lastErrorDescription = error.localizedDescription
        }
    }

    private func persistThrowing() throws {
        let signpost = AppSignposts.signposter.beginInterval("profileSave")
        defer { AppSignposts.signposter.endInterval("profileSave", signpost) }
        // Every write of the store goes through here (E39 S6d): what a launch would drop is refused, not stored.
        try Self.requireReloadable(systemProfiles)
        let directory = storageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archive = Archive(
            contentPresets: userContentPresets,
            userContentPresets: nil,
            systemProfiles: systemProfiles,
            selectedContentPresetID: selectedContentPresetID,
            selectedSystemProfileID: selectedSystemProfileID,
            hardwareMappingRequirements:
                hardwareMappingRequirements,
            factoryRefreshRevision: Self.factoryRefreshRevision,
            outputBindings: outputBindings.isEmpty && !outputBindings.seeded ? nil : outputBindings,
            storesCrossovers: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(archive)
        try data.write(to: storageURL, options: .atomic)
        ProfileStoreRecovery.storeKeptCrossoverIDs(ProfileStoreRecovery.crossoverIDsToKeep(systemProfiles), for: storageURL)
    }

    private static func defaultStorageURL() -> URL {
        let root = ProductProcessEnvironment.applicationSupport
        return root
            .appendingPathComponent("Notch Sixty", isDirectory: true)
            .appendingPathComponent("profiles-v1.json", isDirectory: false)
    }
}

struct RoomCorrectionCalibrationSummary: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var projectID: UUID
    var activeDesignID: UUID
    var measurementDate: Date?
    var designDate: Date
    var positionCount: Int
    var correctionLowHz: Double
    var correctionHighHz: Double
    var targetName: String
    var smoothingOctaves: Double
    var maximumBoostDB: Double
    var maximumCutDB: Double
    var recommendedHeadroomDB: Double
    var algorithmVersion: String
    /// E30 S3: the system when the design was made; nil for designs made before (age only).
    var measurementContext: MeasurementContext? = nil
    /// E10 S11: the seat preset this design belongs to; nil for any other design.
    var seatPresetID: UUID? = nil
    var seatPresetName: String? = nil
    /// E30 G49: the correction strength of the design; nil when it was not recorded, or for a timing-only design.
    var designStrength: Double? = nil

    init(
        schemaVersion: Int = RoomCorrectionCalibrationSummary.currentSchemaVersion,
        projectID: UUID,
        activeDesignID: UUID,
        measurementDate: Date? = nil,
        designDate: Date,
        positionCount: Int,
        correctionLowHz: Double,
        correctionHighHz: Double,
        targetName: String,
        smoothingOctaves: Double,
        maximumBoostDB: Double,
        maximumCutDB: Double,
        recommendedHeadroomDB: Double,
        algorithmVersion: String,
        measurementContext: MeasurementContext? = nil
    ) {
        self.measurementContext = measurementContext
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.activeDesignID = activeDesignID
        self.measurementDate = measurementDate
        self.designDate = designDate
        self.positionCount = positionCount
        self.correctionLowHz = correctionLowHz
        self.correctionHighHz = correctionHighHz
        self.targetName = targetName
        self.smoothingOctaves = smoothingOctaves
        self.maximumBoostDB = maximumBoostDB
        self.maximumCutDB = maximumCutDB
        self.recommendedHeadroomDB = recommendedHeadroomDB
        self.algorithmVersion = algorithmVersion
    }
}

struct RoomCorrectionCalibrationPoint: Codable, Equatable, Sendable {
    var frequencyHz: Double
    var gainDB: Double
}

struct RoomCorrectionMicrophoneCalibration: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var sourceName: String?
    var points: [RoomCorrectionCalibrationPoint] = []
    /// E30 S4: the level the microphone gives at 94 dB SPL, from the file's `Sensitivity` line; nil when it has none.
    var sensitivityDBFS: Double?
}

struct RoomCorrectionMicrophone: Codable, Equatable, Sendable {
    var stableID: String?
    var displayName: String
    var manufacturer: String?
    var inputChannelIndex: Int = 0
    var calibration: RoomCorrectionMicrophoneCalibration?
}

struct RoomCorrectionSweepSettings: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var sampleRate: Double
    var startFrequencyHz: Double = 20
    var endFrequencyHz: Double = 20_000
    var durationSeconds: Double = 5
    var levelDBFS: Double = -18
    var leadInSeconds: Double = 0.5
    var tailSeconds: Double = 1.0
    var fadeSeconds: Double = 0.02
    /// E24 S4: sweeps played back to back and averaged with rejection. Absent in stored data decodes as 1.
    var repeatCount: Int = 1

    static let allowedRepeatCounts = [1, 2, 3, 4, 6, 8]
}

extension RoomCorrectionSweepSettings {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, sampleRate, startFrequencyHz, endFrequencyHz, durationSeconds, levelDBFS
        case leadInSeconds, tailSeconds, fadeSeconds, repeatCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        sampleRate = try c.decode(Double.self, forKey: .sampleRate)
        startFrequencyHz = try c.decode(Double.self, forKey: .startFrequencyHz)
        endFrequencyHz = try c.decode(Double.self, forKey: .endFrequencyHz)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        levelDBFS = try c.decode(Double.self, forKey: .levelDBFS)
        leadInSeconds = try c.decode(Double.self, forKey: .leadInSeconds)
        tailSeconds = try c.decode(Double.self, forKey: .tailSeconds)
        fadeSeconds = try c.decode(Double.self, forKey: .fadeSeconds)
        repeatCount = try c.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1
    }
}

struct RoomCorrectionFrequencyResponse: Codable, Equatable, Sendable {
    var frequenciesHz: [Double]
    var magnitudeDB: [Double]
    var phaseRadians: [Double]?
}

struct RoomCorrectionMeasurementQuality: Codable, Equatable, Sendable {
    var clipped: Bool = false
    var playbackPeakDBFS: Double?
    var capturePeakDBFS: Double?
    var estimatedNoiseFloorDBFS: Double?
    var estimatedSNRDB: Double?
    var sweepComplete: Bool = false
    var directArrivalSeconds: Double?
    var usableLowHz: Double?
    var usableHighHz: Double?
    var warnings: [String] = []
    /// E24 S4: set when the capture was a train of repeats (absent for a single sweep).
    var repeatCount: Int?
    var rejectedRepeats: [Int]?
    /// One short reason per rejected repeat, in the same order as `rejectedRepeats`.
    var rejectedRepeatReasons: [String]?
    var driftPPM: Double?

    /// "3 of 4 repeats kept; repeat 2 rejected (low coherence)", or nil for a single sweep.
    var repeatSummary: String? {
        guard let total = repeatCount, total > 1 else { return nil }
        let rejected = rejectedRepeats ?? []
        var text = "\(total - rejected.count) of \(total) repeats kept"
        if !rejected.isEmpty {
            let reasons = rejectedRepeatReasons ?? []
            let parts = rejected.enumerated().map { index, repeatIndex in
                let reason = index < reasons.count ? " (\(reasons[index]))" : ""
                return "repeat \(repeatIndex + 1) rejected\(reason)"
            }
            text += "; " + parts.joined(separator: ", ")
        }
        return text
    }
}

struct RoomCorrectionChannelMeasurement: Codable, Equatable, Sendable {
    var capturedAt: Date
    var rawCapture: [Float]
    var impulseResponse: [Float]
    var transferFunction: RoomCorrectionFrequencyResponse?
    var quality: RoomCorrectionMeasurementQuality
}

struct RoomCorrectionMeasurementPosition: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var included: Bool = true
    var weight: Double = 1
    var sampleRate: Double
    var left: RoomCorrectionChannelMeasurement
    var right: RoomCorrectionChannelMeasurement
    /// E26 S2c: the bass path the secondary path was measured under (under `e26.sub-aware-anc` only). Nil for a
    /// position made before the stamp existed, which reads as stale when a sub is in the path. Optional, so stored
    /// projects decode unchanged.
    var ancBassFingerprint: AncBassPathFingerprint? = nil
    /// E26 S7b2 (G17): the output gain (volume plus headroom, dB) when the path was measured. Nil for older records,
    /// which skip the device-volume check. Optional, so stored projects decode unchanged.
    var outputGainDBAtMeasurement: Double? = nil
    /// E29 S7: output device, arrangement revision and timing when the position was retained (under `e29.room-model`).
    /// Nil for older positions, which skip those staleness checks. Optional, so stored projects decode unchanged.
    var captureStamp: RoomCaptureStamp? = nil
}

struct RoomCorrectionAggregateResponse: Codable, Equatable, Sendable {
    var generatedAt: Date
    var includedPositionIDs: [UUID]
    var leftResponse: RoomCorrectionFrequencyResponse
    var rightResponse: RoomCorrectionFrequencyResponse
}

struct RoomCorrectionTargetPoint: Codable, Equatable, Sendable {
    var frequencyHz: Double
    var gainDB: Double
}

struct RoomCorrectionTargetCurve: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var points: [RoomCorrectionTargetPoint]
}

struct RoomCorrectionDesignParameters: Codable, Equatable, Sendable {
    var correctionLowHz: Double
    var correctionHighHz: Double
    var smoothingOctaves: Double
    var maximumBoostDB: Double
    var maximumCutDB: Double
    var requestedTapCount: Int
    /// E30 S2: correction strength, 0...1. Nil (older designs) is 1, the full design. The core scales the correction.
    var strength: Double? = nil

    var effectiveStrength: Double { strength ?? 1 }
}

struct RoomCorrectionDesignSourcePosition: Codable, Equatable, Sendable {
    var id: UUID
    var weight: Double
}

struct RoomCorrectionDesign: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var createdAt: Date
    var sampleRate: Double
    var parameters: RoomCorrectionDesignParameters
    var target: RoomCorrectionTargetCurve? = nil
    var sourcePositions: [RoomCorrectionDesignSourcePosition]? = nil
    var effectiveCorrectionLowHz: Double? = nil
    var effectiveCorrectionHighHz: Double? = nil
    var filter: RoomCorrectionFilter
    var predictedLeftResponse: RoomCorrectionFrequencyResponse?
    var predictedRightResponse: RoomCorrectionFrequencyResponse?
    var recommendedHeadroomDB: Double
    var algorithmVersion: String
    /// E38 S6 (I3): what the design corrects. Nil is level only, the design every project had before; the stereo
    /// `filter` then carries it. A lane kind carries its lanes in `laneInstall` and a one-tap placeholder `filter`.
    var kind: RoomCorrectionDesignKind? = nil
    var laneInstall: RoomCorrectionLaneInstall? = nil
    /// E30 S3: the output, routing and arrangement when this design was made. Nil for older designs.
    var measurementContext: MeasurementContext? = nil
}

struct RoomCorrectionProject: Identifiable, Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int = currentSchemaVersion
    var id: UUID = UUID()
    var playbackSystemID: UUID
    var name: String
    var createdAt: Date
    var modifiedAt: Date
    var microphone: RoomCorrectionMicrophone?
    var sweep: RoomCorrectionSweepSettings?
    var measurements: [RoomCorrectionMeasurementPosition] = []
    var aggregate: RoomCorrectionAggregateResponse?
    var target: RoomCorrectionTargetCurve?
    /// E24 S5: per-channel target shaping, saved with the project (absent in older files).
    var targetShaping: ChannelTargetShaping?
    var designs: [RoomCorrectionDesign] = []
    var selectedDesignID: UUID?
    /// E10 S11: named seat weightings with their designs (absent in older files).
    var seatPresets: [RoomCorrectionSeatPreset]?
    /// E30 G41: designs kept only because a configuration snapshot names them (absent in older files).
    var snapshotDesigns: [RoomCorrectionSnapshotDesign]?

    init(
        id: UUID = UUID(),
        playbackSystemID: UUID,
        name: String,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        self.id = id
        self.playbackSystemID = playbackSystemID
        self.name = name
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }

    func validateForPersistence() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw RoomCorrectionProjectError.unsupportedVersion(schemaVersion)
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RoomCorrectionProjectError.invalidProject("Project name is empty.")
        }
        guard Set(measurements.map(\.id)).count == measurements.count else {
            throw RoomCorrectionProjectError.invalidProject("Measurement position identifiers must be unique.")
        }
        guard Set(designs.map(\.id)).count == designs.count else {
            throw RoomCorrectionProjectError.invalidProject("Design identifiers must be unique.")
        }
        if let selectedDesignID, !designs.contains(where: { $0.id == selectedDesignID }) {
            throw RoomCorrectionProjectError.invalidProject("Selected design does not exist in this project.")
        }
        if let microphone { try Self.validateMicrophone(microphone) }
        if let sweep { try Self.validateSweep(sweep) }
        for measurement in measurements { try Self.validateMeasurementPosition(measurement) }
        if let aggregate {
            guard Set(aggregate.includedPositionIDs).count == aggregate.includedPositionIDs.count,
                  aggregate.includedPositionIDs.allSatisfy({ id in measurements.contains(where: { $0.id == id }) }) else {
                throw RoomCorrectionProjectError.invalidProject("Aggregate response references invalid measurement positions.")
            }
            try Self.validateResponse(aggregate.leftResponse)
            try Self.validateResponse(aggregate.rightResponse)
        }
        if let target { try Self.validateTarget(target) }
        for design in designs { try Self.validateDesign(design) }
    }

    private static func validateMicrophone(_ microphone: RoomCorrectionMicrophone) throws {
        guard !microphone.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              microphone.inputChannelIndex >= 0 else {
            throw RoomCorrectionProjectError.invalidProject("Microphone identity or selected input channel is invalid.")
        }
        guard let calibration = microphone.calibration else { return }
        guard calibration.schemaVersion == RoomCorrectionMicrophoneCalibration.currentSchemaVersion else {
            throw RoomCorrectionProjectError.unsupportedVersion(calibration.schemaVersion)
        }
        var previous = 0.0
        for point in calibration.points {
            guard point.frequencyHz.isFinite, point.frequencyHz > previous, point.gainDB.isFinite else {
                throw RoomCorrectionProjectError.invalidProject(
                    "Microphone calibration points must be finite and strictly increasing in frequency."
                )
            }
            previous = point.frequencyHz
        }
    }

    private static func validateSweep(_ sweep: RoomCorrectionSweepSettings) throws {
        guard sweep.schemaVersion == RoomCorrectionSweepSettings.currentSchemaVersion else {
            throw RoomCorrectionProjectError.unsupportedVersion(sweep.schemaVersion)
        }
        guard sweep.sampleRate.isFinite, sweep.sampleRate > 0,
              sweep.startFrequencyHz.isFinite, sweep.startFrequencyHz > 0,
              sweep.endFrequencyHz.isFinite, sweep.endFrequencyHz > sweep.startFrequencyHz,
              sweep.endFrequencyHz < sweep.sampleRate * 0.5,
              sweep.durationSeconds.isFinite, sweep.durationSeconds > 0,
              sweep.levelDBFS.isFinite, sweep.levelDBFS <= 0,
              sweep.leadInSeconds.isFinite, sweep.leadInSeconds >= 0,
              sweep.tailSeconds.isFinite, sweep.tailSeconds >= 0,
              sweep.fadeSeconds.isFinite, sweep.fadeSeconds >= 0,
              RoomCorrectionSweepSettings.allowedRepeatCounts.contains(sweep.repeatCount) else {
            throw RoomCorrectionProjectError.invalidProject("Sweep settings are invalid for their sample rate.")
        }
    }

    private static func validateMeasurementPosition(_ measurement: RoomCorrectionMeasurementPosition) throws {
        guard !measurement.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              measurement.sampleRate.isFinite, measurement.sampleRate > 0,
              measurement.weight.isFinite, measurement.weight >= 0 else {
            throw RoomCorrectionProjectError.invalidProject("Measurement position metadata is invalid.")
        }
        try validateChannelMeasurement(measurement.left)
        try validateChannelMeasurement(measurement.right)
    }

    private static func validateChannelMeasurement(_ measurement: RoomCorrectionChannelMeasurement) throws {
        guard measurement.rawCapture.allSatisfy(\.isFinite),
              measurement.impulseResponse.allSatisfy(\.isFinite) else {
            throw RoomCorrectionProjectError.invalidProject("Measurement data is invalid or non-finite.")
        }
        if let response = measurement.transferFunction { try validateResponse(response) }
        let metrics: [Double?] = [
            measurement.quality.playbackPeakDBFS,
            measurement.quality.capturePeakDBFS,
            measurement.quality.estimatedNoiseFloorDBFS,
            measurement.quality.estimatedSNRDB,
            measurement.quality.directArrivalSeconds,
            measurement.quality.usableLowHz,
            measurement.quality.usableHighHz,
        ]
        guard metrics.compactMap({ $0 }).allSatisfy(\.isFinite) else {
            throw RoomCorrectionProjectError.invalidProject("Measurement quality metrics must be finite.")
        }
    }

    private static func validateResponse(_ response: RoomCorrectionFrequencyResponse) throws {
        guard response.frequenciesHz.count == response.magnitudeDB.count,
              response.phaseRadians == nil || response.phaseRadians?.count == response.frequenciesHz.count else {
            throw RoomCorrectionProjectError.invalidProject("Frequency-response arrays have mismatched lengths.")
        }
        var previous = 0.0
        for index in response.frequenciesHz.indices {
            let frequency = response.frequenciesHz[index]
            guard frequency.isFinite, frequency > previous, response.magnitudeDB[index].isFinite else {
                throw RoomCorrectionProjectError.invalidProject(
                    "Frequency-response data must be finite and strictly increasing in frequency."
                )
            }
            if let phase = response.phaseRadians, !phase[index].isFinite {
                throw RoomCorrectionProjectError.invalidProject("Frequency-response phase must be finite.")
            }
            previous = frequency
        }
    }

    private static func validateTarget(_ target: RoomCorrectionTargetCurve) throws {
        guard !target.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              target.points.count >= 2 else {
            throw RoomCorrectionProjectError.invalidProject("Target curve must have a name and at least two points.")
        }
        var previous = 0.0
        for point in target.points {
            guard point.frequencyHz.isFinite, point.frequencyHz > previous, point.gainDB.isFinite else {
                throw RoomCorrectionProjectError.invalidProject(
                    "Target points must be finite and strictly increasing in frequency."
                )
            }
            previous = point.frequencyHz
        }
    }

    private static func validateDesign(_ design: RoomCorrectionDesign) throws {
        let parameters = design.parameters
        guard design.sampleRate.isFinite, design.sampleRate > 0,
              parameters.correctionLowHz.isFinite, parameters.correctionLowHz > 0,
              parameters.correctionHighHz.isFinite,
              parameters.correctionHighHz > parameters.correctionLowHz,
              parameters.correctionHighHz < design.sampleRate * 0.5,
              parameters.smoothingOctaves.isFinite, parameters.smoothingOctaves >= 0,
              parameters.maximumBoostDB.isFinite, parameters.maximumBoostDB >= 0,
              parameters.maximumCutDB.isFinite, parameters.maximumCutDB >= 0,
              parameters.requestedTapCount > 0,
              parameters.requestedTapCount <= Int(N60_CONVOLUTION_MAX_TAPS),
              parameters.effectiveStrength.isFinite, (0...1).contains(parameters.effectiveStrength),
              design.recommendedHeadroomDB.isFinite, design.recommendedHeadroomDB >= 0,
              !design.algorithmVersion.isEmpty else {
            throw RoomCorrectionProjectError.invalidProject("Correction design metadata is invalid.")
        }
        if let target = design.target { try validateTarget(target) }
        switch (design.effectiveKind.isLaneKind, design.laneInstall) {
        case (false, nil): break
        case (true, let install?):
            do { try install.validate() } catch { throw RoomCorrectionProjectError.invalidProject("Lane correction design is invalid.") }
        default:
            throw RoomCorrectionProjectError.invalidProject("Correction design kind and lanes do not match.")
        }
        if let sourcePositions = design.sourcePositions {
            guard !sourcePositions.isEmpty,
                  Set(sourcePositions.map(\.id)).count == sourcePositions.count,
                  sourcePositions.allSatisfy({ $0.weight.isFinite && $0.weight > 0 }) else {
                throw RoomCorrectionProjectError.invalidProject("Correction design source positions are invalid.")
            }
        }
        switch (design.effectiveCorrectionLowHz, design.effectiveCorrectionHighHz) {
        case (nil, nil):
            break
        case let (low?, high?) where low.isFinite && high.isFinite && low > 0 && high > low:
            break
        default:
            throw RoomCorrectionProjectError.invalidProject("Correction design effective range is invalid.")
        }
        let filter = design.filter
        let tapCount = filter.leftTaps.count
        guard tapCount > 0, tapCount <= Int(N60_CONVOLUTION_MAX_TAPS),
              filter.leftTaps.allSatisfy(\.isFinite),
              filter.rightTaps?.allSatisfy(\.isFinite) ?? true,
              filter.rightTaps == nil || filter.rightTaps?.count == tapCount,
              filter.declaredLatencyFrames < UInt32(tapCount),
              filter.sampleRate == nil
                || abs((filter.sampleRate ?? design.sampleRate) - design.sampleRate) < 0.5 else {
            throw RoomCorrectionProjectError.invalidProject("Generated correction filter metadata is invalid.")
        }
        if let response = design.predictedLeftResponse { try validateResponse(response) }
        if let response = design.predictedRightResponse { try validateResponse(response) }
    }
}

enum RoomCorrectionProjectError: Error, LocalizedError, Equatable {
    case unsupportedVersion(Int)
    case projectNotFound(UUID)
    case corruptProject(UUID)
    case identityMismatch(expected: UUID, decoded: UUID)
    case invalidProject(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "Room-correction project uses unsupported schema version \(version)."
        case .projectNotFound(let id):
            return "Room-correction project \(id.uuidString) was not found."
        case .corruptProject(let id):
            return "Room-correction project \(id.uuidString) is unreadable or corrupt. The stored file was left unchanged."
        case .identityMismatch(let expected, let decoded):
            return "Room-correction project identity mismatch: expected \(expected.uuidString), found \(decoded.uuidString)."
        case .invalidProject(let message):
            return message
        }
    }
}

/// On-disk room-correction project.
///
/// `project-v3.json` is a compact container holding the project with its bulky
/// sample arrays (raw captures, impulse responses, design filter taps) moved to
/// content-addressed little-endian Float32 sidecars under `samples/`. The JSON
/// is the single atomic commit point: sidecars are written before it and
/// unreferenced ones are removed after it. Legacy `project-v2.json` files with
/// inline arrays still load and are migrated on the next save.
struct RoomCorrectionProjectStore: Sendable {
    static let projectFileName = "project-v3.json"
    static let legacyProjectFileName = "project-v2.json"
    static let sampleDirectoryName = "samples"

    private struct Container: Codable {
        static let currentFormatVersion = 3
        var formatVersion: Int
        var project: RoomCorrectionProject
        /// "<owner-id>.<role>" → sidecar file name in `samples/`.
        var sidecars: [String: String]
    }

    let rootDirectory: URL

    init(rootDirectory: URL? = nil) {
        self.rootDirectory = rootDirectory ?? Self.defaultRootDirectory()
    }

    func projectDirectory(for id: UUID) -> URL {
        rootDirectory.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    func projectURL(for id: UUID) -> URL {
        projectDirectory(for: id).appendingPathComponent(Self.projectFileName, isDirectory: false)
    }

    func legacyProjectURL(for id: UUID) -> URL {
        projectDirectory(for: id).appendingPathComponent(Self.legacyProjectFileName, isDirectory: false)
    }

    private func sampleDirectory(for id: UUID) -> URL {
        projectDirectory(for: id).appendingPathComponent(Self.sampleDirectoryName, isDirectory: true)
    }

    @discardableResult
    func save(_ project: RoomCorrectionProject) throws -> URL {
        try project.validateForPersistence()
        let directory = projectDirectory(for: project.id)
        let samples = sampleDirectory(for: project.id)
        try FileManager.default.createDirectory(at: samples, withIntermediateDirectories: true)

        var stripped = project
        var sidecars: [String: String] = [:]
        func externalize(_ values: [Float], key: String) throws {
            guard !values.isEmpty else { return }
            sidecars[key] = try Self.writeSidecar(values, key: key, in: samples)
        }
        for index in stripped.measurements.indices {
            let id = stripped.measurements[index].id.uuidString.lowercased()
            try externalize(stripped.measurements[index].left.rawCapture, key: "\(id).left.capture")
            try externalize(stripped.measurements[index].left.impulseResponse, key: "\(id).left.impulse")
            try externalize(stripped.measurements[index].right.rawCapture, key: "\(id).right.capture")
            try externalize(stripped.measurements[index].right.impulseResponse, key: "\(id).right.impulse")
            stripped.measurements[index].left.rawCapture = []
            stripped.measurements[index].left.impulseResponse = []
            stripped.measurements[index].right.rawCapture = []
            stripped.measurements[index].right.impulseResponse = []
        }
        for index in stripped.designs.indices {
            let id = stripped.designs[index].id.uuidString.lowercased()
            try externalize(stripped.designs[index].filter.leftTaps, key: "\(id).filter.left")
            stripped.designs[index].filter.leftTaps = []
            if let right = stripped.designs[index].filter.rightTaps {
                try externalize(right, key: "\(id).filter.right")
                stripped.designs[index].filter.rightTaps = []
            }
        }

        let data = try JSONEncoder().encode(
            Container(
                formatVersion: Container.currentFormatVersion,
                project: stripped,
                sidecars: sidecars
            )
        )
        let url = projectURL(for: project.id)
        try data.write(to: url, options: .atomic)

        // Commit point passed: drop superseded sidecars and the legacy file.
        let referenced = Set(sidecars.values)
        if let existing = try? FileManager.default.contentsOfDirectory(atPath: samples.path) {
            for name in existing where !referenced.contains(name) {
                try? FileManager.default.removeItem(at: samples.appendingPathComponent(name))
            }
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.legacyProjectFileName))
        return url
    }

    func load(_ id: UUID) throws -> RoomCorrectionProject {
        let url = projectURL(for: id)
        let project: RoomCorrectionProject
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            let container: Container
            do {
                container = try JSONDecoder().decode(Container.self, from: data)
            } catch {
                throw RoomCorrectionProjectError.corruptProject(id)
            }
            guard container.formatVersion == Container.currentFormatVersion else {
                throw RoomCorrectionProjectError.corruptProject(id)
            }
            project = try internalize(container.project, sidecars: container.sidecars, projectID: id)
        } else {
            let legacy = legacyProjectURL(for: id)
            guard FileManager.default.fileExists(atPath: legacy.path) else {
                throw RoomCorrectionProjectError.projectNotFound(id)
            }
            let data = try Data(contentsOf: legacy)
            do {
                project = try JSONDecoder().decode(RoomCorrectionProject.self, from: data)
            } catch {
                throw RoomCorrectionProjectError.corruptProject(id)
            }
        }
        guard project.id == id else {
            throw RoomCorrectionProjectError.identityMismatch(expected: id, decoded: project.id)
        }
        try project.validateForPersistence()
        return project
    }

    private func internalize(
        _ stripped: RoomCorrectionProject,
        sidecars: [String: String],
        projectID: UUID
    ) throws -> RoomCorrectionProject {
        let samples = sampleDirectory(for: projectID)
        func read(_ key: String) throws -> [Float]? {
            guard let name = sidecars[key] else { return nil }
            guard !name.contains("/"),
                  let values = Self.readSidecar(at: samples.appendingPathComponent(name)) else {
                throw RoomCorrectionProjectError.corruptProject(projectID)
            }
            return values
        }
        var project = stripped
        for index in project.measurements.indices {
            let id = project.measurements[index].id.uuidString.lowercased()
            if let values = try read("\(id).left.capture") { project.measurements[index].left.rawCapture = values }
            if let values = try read("\(id).left.impulse") { project.measurements[index].left.impulseResponse = values }
            if let values = try read("\(id).right.capture") { project.measurements[index].right.rawCapture = values }
            if let values = try read("\(id).right.impulse") { project.measurements[index].right.impulseResponse = values }
        }
        for index in project.designs.indices {
            let id = project.designs[index].id.uuidString.lowercased()
            if let values = try read("\(id).filter.left") { project.designs[index].filter.leftTaps = values }
            if let values = try read("\(id).filter.right") { project.designs[index].filter.rightTaps = values }
        }
        return project
    }

    /// Writes `values` once under a content-addressed name; identical content
    /// from a later save reuses the existing file.
    private static func writeSidecar(_ values: [Float], key: String, in directory: URL) throws -> String {
        // Float32 little-endian; Apple Silicon is little-endian, so this is the
        // in-memory representation.
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        let name = "\(key)-\(String(hash, radix: 16)).f32"
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
        }
        return name
    }

    private static func readSidecar(at url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url),
              data.count % MemoryLayout<Float>.size == 0 else { return nil }
        var values = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return values
    }

    func delete(_ id: UUID) throws {
        let directory = projectDirectory(for: id)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    func existingProjectIDs() throws -> [UUID] {
        guard FileManager.default.fileExists(atPath: rootDirectory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        return urls
            .compactMap { UUID(uuidString: $0.lastPathComponent) }
            .sorted { $0.uuidString < $1.uuidString }
    }

    private static func defaultRootDirectory() -> URL {
        let root = ProductProcessEnvironment.applicationSupport
        return root
            .appendingPathComponent("Notch Sixty", isDirectory: true)
            .appendingPathComponent("Room Correction", isDirectory: true)
    }
}
