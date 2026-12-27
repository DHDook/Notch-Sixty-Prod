import Combine
import CoreAudio
import Foundation

protocol MultichannelCalibrationTransporting: AnyObject {
    func start() throws
    func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot?
    func finishAndMaterialize() throws -> MultichannelCalibrationCapture
    func cancel()
    /// E24 S13: the device the measurement IOProc runs on, for the dropout watch; nil when unknown. E24 S13b (G7): known
    /// once the transport is built, because the watch begins before `start()`.
    var ioDeviceID: AudioObjectID? { get }
}

extension MultichannelCalibrationTransporting {
    var ioDeviceID: AudioObjectID? { nil }
}

extension MultichannelCalibrationTransport: MultichannelCalibrationTransporting {}

typealias MultichannelCalibrationTransportFactory = (
    LiveNChannelOutputRoutePlan,
    [AudioOutputDevice],
    AudioInputDevice,
    Int,
    RoomCorrectionSweepProgram,
    UInt32
) throws -> any MultichannelCalibrationTransporting

typealias MultichannelCalibrationAnalysisOperation = @Sendable (
    MultichannelCalibrationCapture,
    RoomCorrectionSweepProgram,
    RoomCorrectionMicrophoneCalibration?
) async throws -> RoomCorrectionChannelMeasurement

enum MultichannelCalibrationCampaignState: String, Equatable, Sendable {
    case idle
    case ready
    case measuring
    case analyzing
    case reviewing
    case failed
}

struct MultichannelCalibrationTarget: Equatable, Sendable {
    var seat: MultichannelCalibrationSeat
    var source: MultichannelCalibrationSource
    var physicalOutputChannelIndex: UInt32

    var displayName: String { "\(seat.name) · \(source.displayName)" }
}

enum MultichannelCalibrationCampaignError: Error, Equatable, LocalizedError {
    case playbackSystemRequired
    case outputDeviceProfileRequired
    case playbackMustBeIdle(AudioLifecycleState)
    case microphonePermissionRequired
    case measurementInputRequired
    case outputRequired
    case campaignComplete
    case measurementAlreadyActive
    case measurementNotActive
    case invalidSeat
    case maximumSeatCount
    case staleCampaign
    case physicalRouteUnavailable(String)
    case designRequired
    case predictionRequired
    case predictionRejected([String])
    case intelligentTargetRequiresCompleteCampaign
    /// E38 S23 (I9, G88): the campaign (seats, measurements, routing, rate or target) changed while a target or design
    /// ran off the main actor, so its result was not kept.
    case campaignChangedDuringDesign

    var errorDescription: String? {
        switch self {
        case .playbackSystemRequired:
            return "Select a Playback System before speaker calibration."
        case .outputDeviceProfileRequired:
            return "Enable and configure an Output Device Profile before speaker calibration."
        case .playbackMustBeIdle(let state):
            return "Stop normal DSP playback before speaker calibration. The playback engine is currently \(state.rawValue)."
        case .microphonePermissionRequired:
            return "Microphone access is required before speaker calibration can begin."
        case .measurementInputRequired:
            return "Select a measurement microphone before speaker calibration."
        case .outputRequired:
            return "Select the Playback System output before speaker calibration."
        case .campaignComplete:
            return "Every included seat and physical source has already been measured."
        case .measurementAlreadyActive:
            return "A speaker measurement is already active."
        case .measurementNotActive:
            return "No speaker measurement is active."
        case .invalidSeat:
            return "Calibration seat metadata is invalid."
        case .maximumSeatCount:
            return "Speaker calibration supports up to \(Int(N60_CALIBRATION_MAX_SEATS)) listening seats."
        case .staleCampaign:
            return "The saved calibration campaign no longer matches this Playback System routing."
        case .physicalRouteUnavailable(let source):
            return "No unique physical output route is available for \(source)."
        case .designRequired:
            return "Generate a calibration design before deployment."
        case .predictionRequired:
            return "Run calibration prediction verification before deployment."
        case .predictionRejected(let reasons):
            return "Calibration prediction blocked deployment: " + reasons.joined(separator: " ")
        case .intelligentTargetRequiresCompleteCampaign:
            return "Complete all included speaker measurements before generating an adaptive calibration target."
        case .campaignChangedDuringDesign:
            return "The speaker calibration changed while the target or design was being made, so it was not kept. Make it again."
        }
    }
}

/// E24 S5b1: one microphone moved between seats (today's way), or one microphone per seat captured together.
enum SeatMicrophoneMode: String, Codable, Equatable, Sendable {
    case movedMicrophone
    case perSeat
}

/// What a multi-microphone pass needs from the campaign: the route, the sweep and the source's output channel.
struct MultichannelSeatPass {
    var source: MultichannelCalibrationSource
    var routePlan: LiveNChannelOutputRoutePlan
    var outputs: [AudioOutputDevice]
    var program: RoomCorrectionSweepProgram
    var physicalOutputChannel: UInt32
    var sampleRate: Double
    /// E24 S5b2: separate-device timing. The chirp that plays ahead of the sweep, on its own channel.
    var referenceProgram: MultichannelReferenceProgram? = nil
    /// E24 S5b2: the output when it differs from `program.sweepSamples` (the reference speaker's own chirp, then the sweep).
    var outputSweepSamples: [Float]? = nil
    /// E39 S6b: the offset of the source's device in an output group.
    var offset: MeasurementOffsetCorrection = .none

    /// `factory` with every capture marked with this pass's offset, for captures that no timing chirp aligns.
    func markingOffset(_ factory: @escaping MultiMicTransportFactory) -> MultiMicTransportFactory {
        offset.marking(factory, sampleRate: sampleRate)
    }
}

struct MultichannelCalibrationCampaignArchive: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var playbackSystemID: UUID
    var routingSignature: String
    var sampleRate: Double
    var seats: [MultichannelCalibrationSeat]
    var measurements: [MultichannelCalibrationMeasurement]
    var modifiedAt: Date = Date()
    /// E24 S5b1: absent in older archives, which decode as one moved microphone.
    var seatMicrophoneMode: SeatMicrophoneMode?
    /// E19 S10b (G36): per-way captures of a routed setup. Absent in older archives.
    var wayCaptures: [MultichannelWayCapture]?
}

struct MultichannelCalibrationCampaignStore: Sendable {
    let rootDirectory: URL

    init(rootDirectory: URL? = nil) {
        self.rootDirectory = rootDirectory ?? Self.defaultRootDirectory()
    }

    func url(for playbackSystemID: UUID) -> URL {
        rootDirectory.appendingPathComponent(
            "\(playbackSystemID.uuidString.lowercased()).json",
            isDirectory: false
        )
    }

    func load(_ playbackSystemID: UUID) throws -> MultichannelCalibrationCampaignArchive? {
        let url = url(for: playbackSystemID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let archive = try JSONDecoder().decode(MultichannelCalibrationCampaignArchive.self, from: data)
        guard archive.schemaVersion == MultichannelCalibrationCampaignArchive.currentSchemaVersion,
              archive.playbackSystemID == playbackSystemID else {
            throw MultichannelCalibrationCampaignError.staleCampaign
        }
        return archive
    }

    func save(_ archive: MultichannelCalibrationCampaignArchive) throws {
        guard archive.schemaVersion == MultichannelCalibrationCampaignArchive.currentSchemaVersion,
              archive.sampleRate.isFinite,
              archive.sampleRate > 0 else {
            throw MultichannelCalibrationCampaignError.staleCampaign
        }
        try FileManager.default.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(archive)
        try data.write(to: url(for: archive.playbackSystemID), options: .atomic)
    }

    func delete(_ playbackSystemID: UUID) throws {
        let url = url(for: playbackSystemID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private static func defaultRootDirectory() -> URL {
        let root = ProductProcessEnvironment.applicationSupport
        return root
            .appendingPathComponent("Notch Sixty", isDirectory: true)
            .appendingPathComponent("Multichannel Calibration", isDirectory: true)
    }
}

extension OutputDeviceProfileConfiguration {
    /// Identity of the physical acoustic topology only. Deployed calibration is
    /// deliberately excluded so applying a new design does not invalidate the
    /// measurements that produced it.
    var multichannelCalibrationRoutingSignature: String {
        let speakers = speakerAssignments
            .sorted { lhs, rhs in
                if lhs.role.rawValue != rhs.role.rawValue { return lhs.role.rawValue < rhs.role.rawValue }
                if lhs.destination.deviceUID != rhs.destination.deviceUID {
                    return lhs.destination.deviceUID < rhs.destination.deviceUID
                }
                return lhs.destination.channelIndex < rhs.destination.channelIndex
            }
            .map {
                "speaker:\($0.role.rawValue):\($0.destination.deviceUID):\($0.destination.channelIndex)"
            }
        let subs = subwooferAssignments
            .sorted { $0.index < $1.index }
            .map {
                "sub:\($0.index):\($0.destination.deviceUID):\($0.destination.channelIndex)"
            }
        return ([programLayout.rawValue, referenceDeviceUID ?? "auto"] + speakers + subs)
            .joined(separator: "|")
    }
}

@MainActor
final class MultichannelCalibrationController: ObservableObject {
    let engine: AudioIOEngine
    let profiles: ProductProfileController
    let microphone: RoomCorrectionCalibrationController

    private let store: MultichannelCalibrationCampaignStore
    private let transportFactory: MultichannelCalibrationTransportFactory
    private let analysisOperation: MultichannelCalibrationAnalysisOperation
    private let designer = MultichannelCalibrationDesigner()
    private let predictionVerifier =
        MultichannelCalibrationPredictionVerifier()
    private let sweepGenerator = RoomCorrectionSweepGenerator()
    private var activeTransport: (any MultichannelCalibrationTransporting)?
    private var sweepWatch: MeasurementSweepWatch?
    private var activeProgram: RoomCorrectionSweepProgram?
    private var activeTarget: MultichannelCalibrationTarget?
    private var analysisGeneration: UInt64 = 0
    /// E24 S13: the take being watched for dropouts (`microphone.dropoutWatcher`), its attempt, how to build its retake,
    /// and the dropouts of a take kept with a warning.
    private var activeWatch: MeasurementTakeWatch?
    private var takeAttempt = 0
    private var retakeTransport: (() throws -> any MultichannelCalibrationTransporting)?
    /// E39 S6b: the group-member offset of the measurement in progress.
    private var activeOffset = MeasurementOffsetCorrection.none
    private var keptTakeDropouts: UInt64 = 0
    private var campaignSystemID: UUID? { didSet { campaignRevision &+= 1 } }
    private var campaignSignature = "" { didSet { campaignRevision &+= 1 } }
    private var campaignSampleRate = 0.0 { didSet { campaignRevision &+= 1 } }
    /// E38 S23 (I9, G88): bumped on every change a target or design reads (seats, measurements, way captures, the
    /// campaign's system, routing and rate, and the target), so work made off the main actor is kept only when the
    /// campaign it read is still the current one.
    private(set) var campaignRevision = 0
    /// E38 S23 (I9): targets and designs running off the main actor; the page disables its buttons while > 0.
    @Published private(set) var designsInFlight = 0
    var isDesigning: Bool { designsInFlight > 0 }

    @Published private(set) var state: MultichannelCalibrationCampaignState = .idle
    @Published private(set) var seats: [MultichannelCalibrationSeat] = [] { didSet { campaignRevision &+= 1 } }
    @Published private(set) var measurements: [MultichannelCalibrationMeasurement] = [] { didSet { campaignRevision &+= 1 } }
    /// E19 S10b (G36): per-way captures at each seat (routed setups only); see `MultichannelWayCaptures.swift`.
    @Published private(set) var wayCaptures: [MultichannelWayCapture] = [] { didSet { campaignRevision &+= 1 } }
    @Published private(set) var latestDesign: MultichannelCalibrationDesign?
    @Published private(set) var latestPrediction:
        CalibrationPredictionReport?
    @Published private(set) var intelligentTargetReport:
        IntelligentTargetGenerationReport? { didSet { campaignRevision &+= 1 } }
    @Published private(set) var lastErrorDescription: String?
    /// Set when starting a measurement stopped normal playback (E24 S2).
    @Published private(set) var playbackNotice: String?
    /// E24 S5b1: how the microphones are used; persisted in the campaign.
    @Published private(set) var seatMicrophoneMode: SeatMicrophoneMode = .movedMicrophone
    /// A multi-microphone pass run by `CalibrationSeatMeasurer` is in flight.
    @Published private(set) var externalPassActive = false

    init(
        engine: AudioIOEngine,
        profiles: ProductProfileController,
        microphone: RoomCorrectionCalibrationController,
        store: MultichannelCalibrationCampaignStore = MultichannelCalibrationCampaignStore(),
        transportFactory: @escaping MultichannelCalibrationTransportFactory = {
            routePlan, outputs, input, inputChannel, program, physicalOutput in
            try MultichannelCalibrationTransport(
                routePlan: routePlan,
                availableOutputs: outputs,
                input: input,
                inputChannelIndex: inputChannel,
                program: program,
                physicalOutputChannelIndex: physicalOutput
            )
        },
        analysisOperation: @escaping MultichannelCalibrationAnalysisOperation = {
            capture, program, microphoneCalibration in
            try await Task.detached(priority: .userInitiated) {
                try RoomCorrectionMeasurementAnalyzer().analyzeSingleChannel(
                    rawCapture: capture.samples,
                    program: program,
                    microphoneCalibration: microphoneCalibration
                )
            }.value
        }
    ) {
        self.engine = engine
        self.profiles = profiles
        self.microphone = microphone
        self.store = store
        self.transportFactory = transportFactory
        self.analysisOperation = analysisOperation
    }

    /// E39 S6b: true when the output is a group, so measurement and correction go through its routing.
    var measuresOutputGroup: Bool { engine.activeOutputGroup != nil }

    /// E39 S6b: why the output group cannot be measured, or nil.
    var outputGroupRefusal: String? {
        do { _ = try engine.measurementGroupProfile(); return nil } catch { return error.localizedDescription }
    }

    /// Reads a group member's reported latency when no aggregate offset is stored. Replaced in tests.
    var groupLatencySeconds: (AudioOutputDevice) -> Double? = AudioIOEngine.reportedOutputLatencySeconds

    /// The enabled Output Device Profile that is stored on the selected system, if any.
    var storedProfile: OutputDeviceProfileConfiguration? {
        guard let profile = profiles.selectedSystemOutputDeviceProfile, profile.enabled else { return nil }
        return profile
    }

    /// The profile measurement runs on. With a two-channel arrangement (one DAC, no
    /// profile), the feeds in use are the measurement sources: a stereo measurement profile on outputs 0 and 1, built
    /// here and never stored. Otherwise the stored profile. An output group (E39 S6b) comes first: its profile is
    /// derived from its routing and never stored either.
    var profile: OutputDeviceProfileConfiguration? {
        if measuresOutputGroup { return (try? engine.measurementGroupProfile()) ?? nil }
        if let stored = storedProfile { return stored }
        guard let arrangement = profiles.selectedSystemProfile?.state.systemArrangement,
              arrangement.outputs.channelsInUse == 2, !arrangement.outputs.deviceUID.isEmpty else { return nil }
        let uid = arrangement.outputs.deviceUID
        return OutputDeviceProfileConfiguration(
            enabled: true, programLayout: .stereo,
            speakerAssignments: [
                SemanticSpeakerOutputAssignment(
                    role: .frontLeft, destination: PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0)),
                SemanticSpeakerOutputAssignment(
                    role: .frontRight, destination: PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 1)),
            ])
    }

    /// Bass management as the live route plan sees it: a derived feed profile is never bass managed.
    private var planBassEnabled: Bool {
        if measuresOutputGroup { return (profile?.physicalSubwooferCount ?? 0) > 0 }
        if storedProfile == nil, profile != nil { return false }
        return profiles.selectedSystemProfile?.state.bassManagement.enabled
            ?? engine.bassManagementConfiguration.enabled
    }

    var sources: [MultichannelCalibrationSource] {
        guard let profile else { return [] }
        let speakers = profile.programLayout.roles
            .filter { $0 != .lowFrequencyEffects }
            .map(MultichannelCalibrationSource.speaker)
        let subs = profile.subwooferAssignments
            .sorted { $0.index < $1.index }
            .map { MultichannelCalibrationSource.subwoofer($0.index) }
        let all = speakers + subs
        // A group keeps every lane it plays: its subs are separate outputs whatever the channel count.
        if measuresOutputGroup { return all }
        // E25 S6: two-channel arrangements offer only the two feeds as MIMO sources.
        return TwoChannelMimoSources.restrict(all, arrangement: profiles.selectedSystemProfile?.state.systemArrangement)
    }

    var includedSeats: [MultichannelCalibrationSeat] {
        seats.filter { $0.included && $0.weight > 0 }
    }

    var totalMeasurementCount: Int { includedSeats.count * sources.count }

    var completedMeasurementCount: Int {
        requiredTargets().filter { target in
            measurements.contains { $0.seatID == target.seat.id && $0.source == target.source }
        }.count
    }

    var measurementProgress: Double {
        guard totalMeasurementCount > 0 else { return 0 }
        return min(max(Double(completedMeasurementCount) / Double(totalMeasurementCount), 0), 1)
    }

    var currentTarget: MultichannelCalibrationTarget? { activeTarget ?? nextTarget() }

    var campaignComplete: Bool {
        totalMeasurementCount > 0 && completedMeasurementCount == totalMeasurementCount
    }

    /// Why the next measurement cannot start, or `.ready` (E24 S2). Playback is not a blocker.
    var readiness: MeasurementReadiness {
        let perSeat = seatMicrophoneMode == .perSeat
        let pending = seatsWithPendingWork()
        var bytes = engine.measurementOutputDevice.map {
            MeasurementReadiness.timelineBytes(for: microphone.sweepSettings(sampleRate: $0.nominalSampleRate))
        }
        // One playback timeline plus K capture buffers (design note 10).
        if perSeat, let single = bytes { bytes = single / 2 * (1 + max(1, pending.count)) }
        let base = MeasurementReadiness.evaluate(.init(
            permission: microphone.permissionStatus,
            hasInputDevice: perSeat || microphone.selectedInputDevice != nil,
            inputChannelIndex: microphone.selectedInputChannelIndex,
            inputChannelCount: perSeat ? nil : microphone.selectedInputDevice?.inputChannelCount,
            hasOutputDevice: engine.selectedOutputDevice != nil,
            outputIsWireless: WirelessOutputPolicy.applies(engine.selectedOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)),
            requiresProfile: true,
            hasProfile: profile != nil,
            profileReason: outputGroupRefusal ?? SystemCapabilityText.profileRequiredReason(
                profile: profiles.selectedSystemProfile,
                deviceChannelCount: Int(engine.selectedOutputDevice?.outputChannelCount ?? 0)),
            requiresWork: true,
            hasWork: nextTarget() != nil,
            transportActive: activeTransport != nil,
            busyDescription: state == .measuring ? "measuring" : (state == .analyzing ? "being analyzed" : nil),
            timelineBytes: bytes))
        guard perSeat, base.isReady,
              let blocker = MeasurementReadiness.perSeatBlocker(seats: pending, devices: microphone.inputDevices, sources: sources)
        else { return base }
        return .blocked(blocker)
    }

    var canMeasure: Bool { readiness.isReady }

    /// E39 S6f: the seats and measurements held now are `systemID`'s; a page can load the selected system's.
    func holdsCampaign(of systemID: UUID) -> Bool { campaignSystemID == systemID }

    /// E12 S29: the campaign as it is now, for the guided setup to keep aside while it is closed to continue later
    /// (restoring the earlier settings changes the routing, and a routing change drops the campaign). Nil with no campaign.
    func campaignArchiveForKeeping() -> MultichannelCalibrationCampaignArchive? {
        guard let systemID = campaignSystemID, campaignSampleRate.isFinite, campaignSampleRate > 0,
              !measurements.isEmpty else { return nil }
        return MultichannelCalibrationCampaignArchive(
            playbackSystemID: systemID, routingSignature: campaignSignature, sampleRate: campaignSampleRate,
            seats: seats, measurements: measurements, modifiedAt: Date(),
            seatMicrophoneMode: seatMicrophoneMode, wayCaptures: wayCaptures)
    }

    /// E39 S6f (G103): `systemID`'s campaign, also when a page holds another system's by now: then the one saved with it.
    func campaignArchiveForKeeping(of systemID: UUID?) -> MultichannelCalibrationCampaignArchive? {
        if let held = campaignArchiveForKeeping(), held.playbackSystemID == systemID { return held }
        guard let systemID, let saved = try? store.load(systemID), !saved.measurements.isEmpty else { return nil }
        return saved
    }

    /// E12 S29: puts a kept campaign back once the routing it was measured with is in place again. A campaign for a
    /// different system, routing or rate is refused (false) and nothing changes.
    @discardableResult
    func restoreKeptCampaign(_ archive: MultichannelCalibrationCampaignArchive) throws -> Bool {
        guard activeTransport == nil, let systemID = profiles.selectedSystemProfileID, archive.playbackSystemID == systemID,
              let profile, let output = engine.measurementOutputDevice,
              archive.routingSignature == profile.multichannelCalibrationRoutingSignature,
              abs(archive.sampleRate - output.nominalSampleRate) < 0.5 else { return false }
        try store.save(archive)
        campaignSystemID = nil
        try synchronizeCampaign()
        return true
    }

    func prepareForUse() {
        do {
            try synchronizeCampaign()
            lastErrorDescription = nil
        } catch {
            fail(error)
        }
    }

    func synchronizeCampaign() throws {
        guard activeTransport == nil else { return }
        guard let systemID = profiles.selectedSystemProfileID else {
            clearInMemory()
            state = .idle
            return
        }
        guard let profile, let output = engine.measurementOutputDevice else {
            clearInMemory()
            campaignSystemID = systemID
            state = .idle
            return
        }
        let signature = profile.multichannelCalibrationRoutingSignature
        let sampleRate = output.nominalSampleRate
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw MultichannelCalibrationCampaignError.outputRequired
        }

        if campaignSystemID == systemID,
           campaignSignature == signature,
           abs(campaignSampleRate - sampleRate) < 0.5,
           !seats.isEmpty {
            state = campaignComplete ? .reviewing : .ready
            return
        }

        campaignSystemID = systemID
        campaignSignature = signature
        campaignSampleRate = sampleRate
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        if let archive = try store.load(systemID),
           archive.routingSignature == signature,
           abs(archive.sampleRate - sampleRate) < 0.5 {
            seats = normalizedSeats(archive.seats)
            seatMicrophoneMode = archive.seatMicrophoneMode ?? .movedMicrophone
            measurements = archive.measurements.filter { measurement in
                abs(measurement.sampleRate - sampleRate) < 0.5
                    && sources.contains(measurement.source)
                    && seats.contains(where: { $0.id == measurement.seatID })
            }
            wayCaptures = (archive.wayCaptures ?? []).filter { capture in
                abs(capture.sampleRate - sampleRate) < 0.5 && seats.contains(where: { $0.id == capture.seatID })
            }
        } else {
            seats = [MultichannelCalibrationSeat(name: "Main Seat")]
            measurements = []
            wayCaptures = []
            seatMicrophoneMode = .movedMicrophone
            try persistCampaign()
        }
        state = campaignComplete ? .reviewing : .ready
    }

    func addSeat(named proposedName: String? = nil) throws {
        guard activeTransport == nil else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        guard seats.count < Int(N60_CALIBRATION_MAX_SEATS) else {
            throw MultichannelCalibrationCampaignError.maximumSeatCount
        }
        let index = seats.count + 1
        let trimmed = proposedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        seats.append(MultichannelCalibrationSeat(
            name: trimmed.isEmpty ? "Seat \(index)" : trimmed
        ))
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        state = .ready
        try persistCampaign()
    }

    func updateSeat(
        _ id: UUID,
        name: String,
        included: Bool,
        weight: Double
    ) throws {
        guard activeTransport == nil else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        guard let index = seats.firstIndex(where: { $0.id == id }),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              weight.isFinite,
              weight >= 0 else {
            throw MultichannelCalibrationCampaignError.invalidSeat
        }
        seats[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        seats[index].included = included
        seats[index].weight = weight
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        state = campaignComplete ? .reviewing : .ready
        try persistCampaign()
    }

    func removeSeat(_ id: UUID) throws {
        guard activeTransport == nil else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        guard seats.count > 1, seats.contains(where: { $0.id == id }) else {
            throw MultichannelCalibrationCampaignError.invalidSeat
        }
        seats.removeAll { $0.id == id }
        measurements.removeAll { $0.seatID == id }
        wayCaptures.removeAll { $0.seatID == id }
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        state = campaignComplete ? .reviewing : .ready
        try persistCampaign()
    }

    // MARK: Seat microphones and multi-microphone passes (E24 S5b1)

    func setSeatMicrophoneMode(_ mode: SeatMicrophoneMode) throws {
        guard activeTransport == nil, !externalPassActive else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        guard mode != seatMicrophoneMode else { return }
        seatMicrophoneMode = mode
        try persistCampaign()
    }

    /// Sets (or clears) the microphone at a seat. Its measurements stay: they were taken with the previous one, so
    /// the owner re-measures that seat to use the new calibration.
    func setSeatMicrophone(_ id: UUID, _ seatMicrophone: MultichannelSeatMicrophone?) throws {
        guard activeTransport == nil, !externalPassActive else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        guard let index = seats.firstIndex(where: { $0.id == id }) else {
            throw MultichannelCalibrationCampaignError.invalidSeat
        }
        if let calibration = seatMicrophone?.calibration { _ = try calibration.gainDB(at: 1.0) }
        seats[index].microphone = seatMicrophone
        try persistCampaign()
    }

    /// The route, sweep and output channel for one source. Stops normal playback (E24 S2) and says so in `playbackNotice`.
    func prepareSeatPass(for source: MultichannelCalibrationSource) throws -> MultichannelSeatPass {
        try engine.requireNoSetupChange()  // E39 S6f: playback is about to start again on these outputs
        _ = try engine.measurementGroupProfile()  // E39 S6b: a group that cannot be measured says why, before anything changes
        try synchronizeCampaign()
        guard microphone.permissionStatus == .authorized else {
            throw MultichannelCalibrationCampaignError.microphonePermissionRequired
        }
        guard let output = engine.measurementOutputDevice, engine.routeConfiguration.selectedOutputUID != nil else {
            throw MultichannelCalibrationCampaignError.outputRequired
        }
        guard let profile else { throw MultichannelCalibrationCampaignError.outputDeviceProfileRequired }
        try refuseUnsweepableDrivers(for: source, profile: profile, output: output)  // before playback stops
        playbackNotice = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(engine)
        let routePlan = try makeRoutePlan(profile: profile, output: output)
        let physicalOutput = try physicalOutputChannel(for: source, routePlan: routePlan)
        let program = try sweepGenerator.makeProgram(settings: microphone.sweepSettings(sampleRate: output.nominalSampleRate))
        return MultichannelSeatPass(
            source: source, routePlan: routePlan, outputs: engine.outputDevices, program: program,
            physicalOutputChannel: physicalOutput, sampleRate: output.nominalSampleRate,
            offset: offset(of: physicalOutput, routePlan: routePlan, sampleRate: output.nominalSampleRate))
    }

    /// A group's plan refuses here (G56); on one device the sweep of `source` asks the drivers behind its output (G153).
    private func refuseUnsweepableDrivers(
        for source: MultichannelCalibrationSource, profile: OutputDeviceProfileConfiguration, output: AudioOutputDevice
    ) throws {
        let plan = try makeRoutePlan(profile: profile, output: output)
        try engine.requireSweepableDrivers([try physicalOutputChannel(for: source, routePlan: plan)], of: plan)
    }

    /// The route a measurement plays through: the output group's (E39 S6b), else the profile's on the selected output.
    private func makeRoutePlan(
        profile: OutputDeviceProfileConfiguration, output: AudioOutputDevice
    ) throws -> LiveNChannelOutputRoutePlan {
        if let group = try engine.measurementRoutePlan() { return group }
        return try profile.makeLivePlan(
            availableDevices: engine.outputDevices, sampleRate: output.nominalSampleRate,
            selectedOutputUID: output.uid, bassManagementEnabled: planBassEnabled)
    }

    func offset(
        of channel: UInt32, routePlan: LiveNChannelOutputRoutePlan, sampleRate: Double, forDesign: Bool = true
    ) -> MeasurementOffsetCorrection {
        engine.measurementOffset(
            ofPhysicalChannel: channel, routePlan: routePlan, sampleRate: sampleRate, latencySeconds: groupLatencySeconds,
            forDesign: forDesign)
    }

    /// Marks a pass run outside the controller (the K-microphone pass) as the measurement in progress.
    func beginExternalPass() throws {
        guard activeTransport == nil, !externalPassActive, state != .measuring, state != .analyzing else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        externalPassActive = true
        state = .measuring
        lastErrorDescription = nil
    }

    /// Ends an external pass. Nothing is stored here: `storeSeatMeasurements` does that, so a failed or cancelled
    /// pass leaves the measurements exactly as they were.
    func endExternalPass() {
        externalPassActive = false
        state = profile == nil ? .idle : (campaignComplete ? .reviewing : .ready)
    }

    func failExternalPass(_ error: Error) {
        externalPassActive = false
        state = .failed
        lastErrorDescription = error.localizedDescription
    }

    /// E26 G33: the current output gain, stamped on each stored measurement. Wired in `ProductController` under the
    /// sub-aware flag.
    var outputGainStamp: (() -> Double?)?

    /// Stores a whole pass at once: the analysed measurement of every (seat, source) pair, or none.
    func storeSeatMeasurements(
        _ items: [(seatID: UUID, source: MultichannelCalibrationSource, channel: RoomCorrectionChannelMeasurement)],
        sampleRate: Double
    ) throws {
        for item in items {
            measurements.removeAll { $0.seatID == item.seatID && $0.source == item.source }
            measurements.append(MultichannelCalibrationMeasurement(
                seatID: item.seatID, source: item.source, sampleRate: sampleRate,
                channel: compactMeasurement(item.channel, sampleRate: sampleRate),
                outputGainDBAtMeasurement: outputGainStamp?()))
        }
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        try persistCampaign()
    }

    func resetMeasurements() throws {
        cancelMeasurement()
        measurements = []
        wayCaptures = []
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        state = profile == nil ? .idle : .ready
        try persistCampaign()
    }

    /// `seatID` limits the measurement to that seat (E24 S5b1: `measureSeats`); nil takes the next missing one.
    func beginNextMeasurement(seatID: UUID? = nil) throws {
        guard activeTransport == nil, !externalPassActive else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        try synchronizeCampaign()
        guard microphone.permissionStatus == .authorized else {
            throw MultichannelCalibrationCampaignError.microphonePermissionRequired
        }
        guard let input = microphone.selectedInputDevice else {
            throw MultichannelCalibrationCampaignError.measurementInputRequired
        }
        guard let output = engine.measurementOutputDevice, engine.routeConfiguration.selectedOutputUID != nil else {
            throw MultichannelCalibrationCampaignError.outputRequired
        }
        guard let profile else {
            throw MultichannelCalibrationCampaignError.outputDeviceProfileRequired
        }
        guard let target = nextTarget(seatID: seatID) else {
            throw MultichannelCalibrationCampaignError.campaignComplete
        }
        // A route that cannot be measured is refused before playback stops (E39 S6f, G56).
        try refuseUnsweepableDrivers(for: target.source, profile: profile, output: output)
        // E24 S2: measuring needs the output to itself; stop playback and say so.
        playbackNotice = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(engine)

        let routePlan = try makeRoutePlan(profile: profile, output: output)
        let physicalOutput = try physicalOutputChannel(for: target.source, routePlan: routePlan)

        let settings = microphone.sweepSettings(sampleRate: output.nominalSampleRate)
        let program = try sweepGenerator.makeProgram(settings: settings)
        let factory = transportFactory
        let outputs = engine.outputDevices
        let inputChannel = microphone.selectedInputChannelIndex
        let offset = offset(of: physicalOutput, routePlan: routePlan, sampleRate: output.nominalSampleRate)
        let rate = output.nominalSampleRate
        let makeTransport = {
            OffsetMarkingCalibrationTransport.wrapping(
                try factory(routePlan, outputs, input, inputChannel, program, physicalOutput),
                correction: offset, sampleRate: rate)
        }
        let transport = try makeTransport()
        activeOffset = offset
        retakeTransport = makeTransport
        takeAttempt = 0
        keptTakeDropouts = 0
        microphone.dropoutWatcher.clearNotice()
        analysisGeneration &+= 1
        activeProgram = program
        activeTarget = MultichannelCalibrationTarget(
            seat: target.seat,
            source: target.source,
            physicalOutputChannelIndex: physicalOutput
        )
        activeTransport = transport
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        do {
            // E24 S13b (G7): the watch begins before the IOProc starts, so start-up dropouts count.
            activeWatch = microphone.dropoutWatcher.begin(ioDevice: transport.ioDeviceID)
            try transport.start()
            sweepWatch = microphone.watchSweep(route: routePlan, output: output, inputs: [input])
            state = .measuring
            lastErrorDescription = nil
        } catch {
            activeWatch = nil
            transport.cancel()
            activeTransport = nil
            activeProgram = nil
            activeTarget = nil
            fail(error)
            throw error
        }
    }

    /// E38 S38 (design note I16, 5): a transport for one standalone take on `source` (a music take), built the same way a
    /// campaign measurement builds its own: the graph is bypassed, so the take measures speaker and room. It does not touch
    /// the campaign (no seat, no stored measurement); the caller owns the transport and the take's analysis.
    func makeStandaloneTransport(
        source: MultichannelCalibrationSource, program: RoomCorrectionSweepProgram
    ) throws -> (transport: any MultichannelCalibrationTransporting, notice: String?) {
        guard activeTransport == nil, !externalPassActive else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        guard microphone.permissionStatus == .authorized else {
            throw MultichannelCalibrationCampaignError.microphonePermissionRequired
        }
        guard let input = microphone.selectedInputDevice else {
            throw MultichannelCalibrationCampaignError.measurementInputRequired
        }
        guard let output = engine.measurementOutputDevice, engine.routeConfiguration.selectedOutputUID != nil else {
            throw MultichannelCalibrationCampaignError.outputRequired
        }
        guard let profile else { throw MultichannelCalibrationCampaignError.outputDeviceProfileRequired }
        try refuseUnsweepableDrivers(for: source, profile: profile, output: output)  // before playback stops
        let notice = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(engine)
        let routePlan = try makeRoutePlan(profile: profile, output: output)
        let physicalOutput = try physicalOutputChannel(for: source, routePlan: routePlan)
        let offset = offset(of: physicalOutput, routePlan: routePlan, sampleRate: output.nominalSampleRate)
        let transport = OffsetMarkingCalibrationTransport.wrapping(
            try transportFactory(
                routePlan, engine.outputDevices, input, microphone.selectedInputChannelIndex, program, physicalOutput),
            correction: offset, sampleRate: output.nominalSampleRate)
        let notices = [notice, offset.warning].compactMap { $0 }
        return (transport, notices.isEmpty ? nil : notices.joined(separator: " "))
    }

    func measurementSnapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? {
        activeTransport?.snapshot()
    }

    var activeMeasurementProgress: Double {
        guard let snapshot = measurementSnapshot(), snapshot.totalFrameCount > 0 else { return 0 }
        return min(max(Double(snapshot.frameCursor) / Double(snapshot.totalFrameCount), 0), 1)
    }

    @discardableResult
    func finishMeasurementIfComplete() async throws -> Bool {
        guard state == .measuring, let transport = activeTransport else { return false }
        guard let snapshot = transport.snapshot(), snapshot.complete else {
            // E39 S6c (G122): a device that went away ends the sweep with a reason.
            if let reason = sweepWatch?.interruption(cursor: UInt64(transport.snapshot()?.frameCursor ?? 0)) {
                fail(reason)
                throw reason
            }
            return false
        }
        // E24 S13: a take with dropouts is retaken once; a retake with dropouts too is kept with a warning.
        let dropouts = activeWatch.map { microphone.dropoutWatcher.finish($0) } ?? 0
        activeWatch = nil
        switch microphone.dropoutWatcher.decide(attempt: takeAttempt, dropouts: dropouts) {
        case .retake:
            try retake(replacing: transport)
            return false
        case .keepWithWarning(let count):
            keptTakeDropouts = count
        case .keep:
            keptTakeDropouts = 0
        }
        let capture: MultichannelCalibrationCapture
        do {
            capture = try transport.finishAndMaterialize()
        } catch {
            activeTransport = nil
            activeProgram = nil
            activeTarget = nil
            fail(error)
            throw error
        }
        activeTransport = nil
        guard let program = activeProgram, let target = activeTarget else {
            activeProgram = nil
            activeTarget = nil
            let error = MultichannelCalibrationCampaignError.measurementNotActive
            fail(error)
            throw error
        }
        activeProgram = nil
        state = .analyzing
        let generation = analysisGeneration

        do {
            let offsetWarning = activeOffset.warning
            let aligned = capture.pendingOffset == nil ? capture : try await Task.detached(priority: .userInitiated) {
                try capture.offsetCorrected()
            }.value
            guard generation == analysisGeneration, state == .analyzing else { return false }
            var analyzed = try await analysisOperation(
                aligned,
                program,
                microphone.microphoneCalibration
            )
            guard generation == analysisGeneration, state == .analyzing else { return false }
            if let offsetWarning { analyzed.quality.warnings.append(offsetWarning) }
            if keptTakeDropouts > 0 {
                analyzed.quality.warnings.append(MeasurementTakePolicy.warning(dropouts: keptTakeDropouts))
            }
            let compact = compactMeasurement(analyzed, sampleRate: program.sampleRate)
            measurements.removeAll {
                $0.seatID == target.seat.id && $0.source == target.source
            }
            measurements.append(MultichannelCalibrationMeasurement(
                seatID: target.seat.id,
                source: target.source,
                sampleRate: program.sampleRate,
                channel: compact,
                outputGainDBAtMeasurement: outputGainStamp?()
            ))
            latestDesign = nil
            latestPrediction = nil
            intelligentTargetReport = nil
            activeTarget = nil
            try persistCampaign()
            state = campaignComplete ? .reviewing : .ready
            lastErrorDescription = nil
            return true
        } catch {
            activeTarget = nil
            fail(error)
            throw error
        }
    }

    /// E24 S13: discards the finished take and plays the same sweep again on a fresh transport.
    private func retake(replacing transport: any MultichannelCalibrationTransporting) throws {
        transport.cancel()
        activeTransport = nil
        do {
            guard let retakeTransport else { throw MultichannelCalibrationCampaignError.measurementNotActive }
            let next = try retakeTransport()
            activeTransport = next
            takeAttempt += 1
            // E24 S13b (G7): the watch begins before the IOProc starts, so start-up dropouts count.
            activeWatch = microphone.dropoutWatcher.begin(ioDevice: next.ioDeviceID)
            try next.start()
            sweepWatch?.restart()
        } catch {
            activeWatch = nil
            activeTransport?.cancel()
            activeTransport = nil
            activeProgram = nil
            activeTarget = nil
            fail(error)
            throw error
        }
    }

    func cancelMeasurement() {
        externalPassActive = false
        analysisGeneration &+= 1
        activeWatch = nil
        microphone.dropoutWatcher.clearNotice()
        activeTransport?.cancel()
        activeTransport = nil
        activeProgram = nil
        activeTarget = nil
        state = profile == nil ? .idle : (campaignComplete ? .reviewing : .ready)
        lastErrorDescription = nil
    }

    func remeasure(seatID: UUID, source: MultichannelCalibrationSource) throws {
        guard activeTransport == nil else {
            throw MultichannelCalibrationCampaignError.measurementAlreadyActive
        }
        measurements.removeAll { $0.seatID == seatID && $0.source == source }
        latestDesign = nil
        latestPrediction = nil
        intelligentTargetReport = nil
        state = .ready
        try persistCampaign()
    }

    @discardableResult
    func generateIntelligentTarget(
        preference: IntelligentTargetPreference
    ) throws -> IntelligentTargetGenerationReport {
        let request = try intelligentTargetRequest()
        let report = try IntelligentRoomTargetGenerator().generate(
            samples: request.samples, parameters: request.parameters, preference: preference)
        publishIntelligentTarget(report)
        return report
    }

    /// E38 S22 (I9): `generateIntelligentTarget` with the generator off the main actor; the campaign evidence is
    /// gathered and the report published on the main actor. E38 S23 (G88): a campaign change in between throws
    /// `campaignChangedDuringDesign` and publishes nothing.
    @discardableResult
    func generateIntelligentTargetOffMain(
        preference: IntelligentTargetPreference
    ) async throws -> IntelligentTargetGenerationReport {
        let request = try intelligentTargetRequest()
        let revision = campaignRevision
        let generator = IntelligentRoomTargetGenerator()
        let report = try await offMain {
            try generator.generate(samples: request.samples, parameters: request.parameters, preference: preference)
        }
        guard revision == campaignRevision else { throw MultichannelCalibrationCampaignError.campaignChangedDuringDesign }
        publishIntelligentTarget(report)
        return report
    }

    /// E38 S23 (I9): runs `work` on a detached user-initiated task and counts it in `designsInFlight`.
    private func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        designsInFlight += 1
        defer { designsInFlight -= 1 }
        return try await Task.detached(priority: .userInitiated, operation: work).value
    }

    private func publishIntelligentTarget(_ report: IntelligentTargetGenerationReport) {
        intelligentTargetReport = report
        latestDesign = nil
        latestPrediction = nil
        lastErrorDescription = nil
    }

    /// The speaker evidence and design parameters the intelligent target reads, gathered on the main actor.
    private func intelligentTargetRequest() throws -> (
        samples: [IntelligentTargetEvidenceSample], parameters: RoomCorrectionDesignParameters
    ) {
        try synchronizeCampaign()
        guard campaignComplete else {
            throw MultichannelCalibrationCampaignError
                .intelligentTargetRequiresCompleteCampaign
        }
        guard let output = engine.measurementOutputDevice else {
            throw MultichannelCalibrationCampaignError.outputRequired
        }

        let included = includedSeats
        let seatByID = Dictionary(
            uniqueKeysWithValues: included.map { ($0.id, $0) }
        )
        let speakerSources = sources.compactMap {
            source -> MultichannelCalibrationSource? in
            if case .speaker = source { return source }
            return nil
        }
        let speakerCount = max(speakerSources.count, 1)
        let speakerSet = Set(speakerSources)

        let evidence = measurements.compactMap {
            measurement -> IntelligentTargetEvidenceSample? in
            guard speakerSet.contains(measurement.source),
                  let seat = seatByID[measurement.seatID],
                  let response = measurement.channel.transferFunction else {
                return nil
            }
            return IntelligentTargetEvidenceSample(
                label: "\(seat.name) \(measurement.source.displayName)",
                response: response,
                quality: measurement.channel.quality,
                weight: seat.weight / Double(speakerCount)
            )
        }

        let expectedEvidenceCount =
            included.count * speakerSources.count
        guard evidence.count == expectedEvidenceCount,
              expectedEvidenceCount > 0 else {
            throw IntelligentTargetGenerationError
                .invalidEvidence("speaker calibration campaign")
        }

        let parameters = RoomCorrectionDesignParameters(
            correctionLowHz:
                MultichannelCalibrationDesigner.minimumFrequencyHz,
            correctionHighHz: min(
                MultichannelCalibrationDesigner
                    .nominalMaximumFrequencyHz,
                output.nominalSampleRate * 0.48
            ),
            smoothingOctaves: 1.0 / 6.0,
            maximumBoostDB: 4.0,
            maximumCutDB: 8.0,
            requestedTapCount: 4_096
        )
        return (evidence, parameters)
    }

    func clearIntelligentTarget() {
        intelligentTargetReport = nil
        latestDesign = nil
        latestPrediction = nil
        state = campaignComplete ? .reviewing : .ready
    }

    @discardableResult
    func designCalibration(target: RoomCorrectionTargetCurve? = nil) async throws -> MultichannelCalibrationDesign {
        try synchronizeCampaign()
        let resolvedTarget = target ?? intelligentTargetReport?.target
        guard let profile, let output = engine.measurementOutputDevice else {
            throw MultichannelCalibrationCampaignError.outputDeviceProfileRequired
        }
        let seats = seats
        let measurements = measurements
        let bassEnabled = planBassEnabled
        let measuredAt = measurements.compactMap { $0.channel.capturedAt }.max() ?? Date()
        let revision = campaignRevision
        designsInFlight += 1
        defer { designsInFlight -= 1 }
        do {
            let result = try await Self.runOnLargeStack { [designer, predictionVerifier] in
                let design = try designer.design(
                    profile: profile,
                    bassManagementEnabled: bassEnabled,
                    seats: seats,
                    measurements: measurements,
                    sampleRate: output.nominalSampleRate,
                    target: resolvedTarget,
                    measuredAt: measuredAt,
                    deployedAt: Date()
                )
                let prediction = try predictionVerifier.verify(
                    design: design,
                    seats: seats,
                    measurements: measurements,
                    target: resolvedTarget
                )
                return (design, prediction)
            }
            // E38 S23 (G88): a design of a campaign that changed meanwhile is not kept.
            guard revision == campaignRevision else { throw MultichannelCalibrationCampaignError.campaignChangedDuringDesign }
            latestDesign = result.0
            latestPrediction = result.1
            state = .reviewing
            lastErrorDescription = nil
            return result.0
        } catch MultichannelCalibrationCampaignError.campaignChangedDuringDesign {
            // Not a failure of the campaign (a measurement may be running now): say why and keep its state.
            lastErrorDescription = MultichannelCalibrationCampaignError.campaignChangedDuringDesign.errorDescription
            throw MultichannelCalibrationCampaignError.campaignChangedDuringDesign
        } catch {
            fail(error)
            throw error
        }
    }

    /// The calibration matrix is a large by-value C struct (hundreds of KB), which overflows the
    /// default 512 KB stack of a concurrency-pool thread. Run the design on a dedicated thread with
    /// a generous stack instead; this is off the realtime path.
    nonisolated private static func runOnLargeStack<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                continuation.resume(with: Result { try work() })
            }
            thread.stackSize = 32 * 1024 * 1024
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    func deployLatestDesign() throws {
        guard engine.lifecycleState == .idle else {
            throw MultichannelCalibrationCampaignError.playbackMustBeIdle(engine.lifecycleState)
        }
        guard let design = latestDesign else {
            throw MultichannelCalibrationCampaignError.designRequired
        }
        guard let prediction = latestPrediction else {
            throw MultichannelCalibrationCampaignError.predictionRequired
        }
        guard prediction.accepted else {
            throw MultichannelCalibrationCampaignError.predictionRejected(
                prediction.blockingReasons
            )
        }
        guard let profile = try engine.measurementGroupProfile() ?? storedProfile else {
            throw MultichannelCalibrationCampaignError.outputDeviceProfileRequired
        }
        let updated = try design.applying(to: profile)
        try profiles.applyMeasurementProfile(updated)
        campaignSignature = updated.multichannelCalibrationRoutingSignature
        state = .reviewing
        lastErrorDescription = nil
    }

    func clearError() { lastErrorDescription = nil }

    private func nextTarget(seatID: UUID? = nil) -> MultichannelCalibrationTarget? {
        requiredTargets().first { target in
            (seatID == nil || target.seat.id == seatID)
                && !measurements.contains { $0.seatID == target.seat.id && $0.source == target.source }
        }
    }

    /// Included seats that still miss at least one source, in seat order.
    func seatsWithPendingWork() -> [MultichannelCalibrationSeat] {
        includedSeats.filter { seat in sources.contains { source in
            !measurements.contains { $0.seatID == seat.id && $0.source == source }
        } }
    }

    /// Sources a seat still misses, in source order.
    func missingSources(for seatID: UUID) -> [MultichannelCalibrationSource] {
        sources.filter { source in !measurements.contains { $0.seatID == seatID && $0.source == source } }
    }

    private func requiredTargets() -> [MultichannelCalibrationTarget] {
        includedSeats.flatMap { seat in
            sources.map { source in
                MultichannelCalibrationTarget(
                    seat: seat,
                    source: source,
                    physicalOutputChannelIndex: UInt32.max
                )
            }
        }
    }

    func physicalOutputChannel(
        for source: MultichannelCalibrationSource,
        routePlan: LiveNChannelOutputRoutePlan
    ) throws -> UInt32 {
        let channel: UInt32
        switch source {
        case .speaker(let role):
            guard role != .lowFrequencyEffects,
                  let index = routePlan.programLayout.roles.firstIndex(of: role),
                  index < routePlan.programPhysicalChannels.count else {
                throw MultichannelCalibrationCampaignError.physicalRouteUnavailable(source.displayName)
            }
            channel = routePlan.programPhysicalChannels[index]
        case .subwoofer(let index):
            guard Int(index) < routePlan.subwooferPhysicalChannels.count else {
                throw MultichannelCalibrationCampaignError.physicalRouteUnavailable(source.displayName)
            }
            channel = routePlan.subwooferPhysicalChannels[Int(index)]
        }
        guard channel != UInt32.max, channel < routePlan.physicalChannelCount else {
            throw MultichannelCalibrationCampaignError.physicalRouteUnavailable(source.displayName)
        }
        return channel
    }

    private func compactMeasurement(
        _ measurement: RoomCorrectionChannelMeasurement,
        sampleRate: Double
    ) -> RoomCorrectionChannelMeasurement {
        var compact = measurement
        compact.rawCapture = []
        if let arrival = measurement.quality.directArrivalSeconds,
           arrival.isFinite,
           arrival >= 0 {
            let arrivalFrame = max(0, Int((arrival * sampleRate).rounded()))
            let retainedTail = max(256, Int((sampleRate * 0.05).rounded()))
            let count = min(measurement.impulseResponse.count, arrivalFrame + retainedTail)
            compact.impulseResponse = Array(measurement.impulseResponse.prefix(max(count, 1)))
        }
        return compact
    }

    private func persistCampaign() throws {
        guard let systemID = campaignSystemID,
              campaignSampleRate.isFinite,
              campaignSampleRate > 0 else { return }
        let archive = MultichannelCalibrationCampaignArchive(
            playbackSystemID: systemID,
            routingSignature: campaignSignature,
            sampleRate: campaignSampleRate,
            seats: seats,
            measurements: measurements,
            modifiedAt: Date(),
            seatMicrophoneMode: seatMicrophoneMode,
            wayCaptures: wayCaptures
        )
        try store.save(archive)
    }

    func setPlaybackNotice(_ notice: String?) { playbackNotice = notice }

    /// E19 S10b (G36): the storing half of `storeWayCaptures` (kept here for the private persist and compact helpers).
    func replaceWayCaptures(
        _ items: [(speakerID: UUID, wayID: UUID, seatID: UUID, channel: RoomCorrectionChannelMeasurement)], sampleRate: Double
    ) throws {
        for item in items {
            wayCaptures.removeAll { $0.speakerID == item.speakerID && $0.wayID == item.wayID && $0.seatID == item.seatID }
            wayCaptures.append(MultichannelWayCapture(
                speakerID: item.speakerID, wayID: item.wayID, seatID: item.seatID, sampleRate: sampleRate,
                channel: compactMeasurement(item.channel, sampleRate: sampleRate)))
        }
        try persistCampaign()
    }

    private func normalizedSeats(_ stored: [MultichannelCalibrationSeat]) -> [MultichannelCalibrationSeat] {
        let valid = stored.filter {
            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.weight.isFinite
                && $0.weight >= 0
        }
        return Array(valid.prefix(Int(N60_CALIBRATION_MAX_SEATS))).isEmpty
            ? [MultichannelCalibrationSeat(name: "Main Seat")]
            : Array(valid.prefix(Int(N60_CALIBRATION_MAX_SEATS)))
    }

    private func clearInMemory() {
        activeWatch = nil
        analysisGeneration &+= 1
        activeTransport?.cancel()
        activeTransport = nil
        activeProgram = nil
        activeTarget = nil
        campaignSignature = ""
        campaignSampleRate = 0
        seats = []
        measurements = []
        wayCaptures = []
        latestDesign = nil
        latestPrediction = nil
        lastErrorDescription = nil
    }

    private func fail(_ error: Error) {
        activeWatch = nil
        activeTransport?.cancel()
        activeTransport = nil
        activeProgram = nil
        activeTarget = nil
        state = .failed
        lastErrorDescription = error.localizedDescription
    }
}
