import Combine
import Foundation

// E25 S8b (flag): the Speakers-tab control for a wider program source. It writes
// `SystemArrangement.foldDown` and calls `applyProgramFoldDown`. Control plane only (main actor); the capture-time
// fold itself is the S8a transport.

/// What the controller needs from the engine. `AudioIOEngine` conforms; tests inject a fake.
@MainActor
protocol ProgramFoldDownEngine: AnyObject {
    var programSourceCandidates: [AudioOutputDevice] { get }
    var programSourceSelectedOutput: AudioOutputDevice? { get }
    func applyProgramFoldDown(_ plan: ProgramFoldDownPlan?) throws
    /// E35 S3 part 5: what the running session does with a chosen surround render.
    var programSurroundStatus: ProgramSurroundStatus { get }
    /// E35 S3 part 5: the stored spatial profiles the surround render may use (never the generic head model).
    func loadProgramSurroundProfiles() -> [BinauralProfileReference]
}

extension ProgramFoldDownEngine {
    var programSurroundStatus: ProgramSurroundStatus { .fold }
    func loadProgramSurroundProfiles() -> [BinauralProfileReference] { [] }
}

extension AudioIOEngine: ProgramFoldDownEngine {
    var programSourceCandidates: [AudioOutputDevice] { outputDevices }
    var programSourceSelectedOutput: AudioOutputDevice? { selectedOutputDevice }

    func loadProgramSurroundProfiles() -> [BinauralProfileReference] {
        let store = binauralProfileAssetStore
        let ids = (try? store.existingAssetIDs()) ?? []
        return ids.compactMap { try? store.load(id: $0).reference }.filter { !GenericHRTF.isGeneric($0) }
    }
}

@MainActor
final class ProgramSourceController: ObservableObject {
    @Published private(set) var lastError: String?

    /// E35 S3 part 5: the stored spatial profiles, loaded by `refreshSurroundProfiles` (not on every redraw).
    @Published private(set) var surroundProfiles: [BinauralProfileReference] = []

    private let engine: any ProgramFoldDownEngine
    private let profiles: ProductProfileController
    private let flags: FeatureFlags

    init(engine: any ProgramFoldDownEngine, profiles: ProductProfileController, flags: FeatureFlags = FeatureFlags()) {
        self.engine = engine
        self.profiles = profiles
        self.flags = flags
    }

    /// E35 S3 part 5: "Surround from two speakers" is offered beside the fold while `e35.speaker-3d` is on.
    var surroundOffered: Bool { flags.isEnabled(.speaker3D) }

    var surround: ProgramSurroundRender { foldDown.surround ?? .fold }

    var surroundStatusText: String {
        guard surround == .virtualSpeakers else { return ProgramSurroundStatus.fold.text }
        if let reason = ProgramSurroundDecision.refusal(
            foldDown: foldDown, layout: arrangement?.layout ?? .stereo, cancellerActive: true),
           reason != ProgramSurroundStatus.cancellerOffReason {
            return ProgramSurroundStatus.folding(reason).text
        }
        if case .fold = engine.programSurroundStatus {
            return "Surround from two speakers starts with the next playback (it needs 3D sound from two speakers on)."
        }
        return engine.programSurroundStatus.text
    }

    func refreshSurroundProfiles() {
        guard surroundOffered else { return }
        surroundProfiles = engine.loadProgramSurroundProfiles()
    }

    var arrangement: SystemArrangement? { profiles.selectedSystemProfile?.state.systemArrangement }

    /// Shown for the two-channel classes (B to E). Direct multi-output (class A) has its own routing and no fold.
    var isVisible: Bool {
        guard let arrangement else { return false }
        return arrangement.arrangementClass != .a
    }

    /// A stereo program has nothing to fold: the choices are shown but disabled.
    var foldApplies: Bool { (arrangement?.layout ?? .stereo) != .stereo }

    var foldDown: ProgramFoldDown { arrangement?.foldDown ?? ProgramFoldDown() }

    /// Devices that can carry the program: every output except the selected speaker output (that one is the DAC).
    var candidates: [AudioOutputDevice] {
        let selected = engine.programSourceSelectedOutput?.uid
        return engine.programSourceCandidates.filter { $0.uid != selected }
    }

    var resolution: ProgramSourceResolution {
        guard let arrangement else { return .upstreamFold }
        return foldDown.resolveSource(
            layout: arrangement.layout, availableDevices: engine.programSourceCandidates,
            sampleRate: engine.programSourceSelectedOutput?.nominalSampleRate ?? 0)
    }

    /// The plain-language state of the source, and the advice that goes with it.
    var resolutionText: String {
        guard foldApplies else {
            return "Your program layout is stereo, so there is nothing to fold. Choose a 5.1 or 7.1 layout in the setup wizard to fold a wider source."
        }
        switch resolution {
        case .upstreamFold:
            return "No wider source is set, so your player or macOS folds the program to two channels before it reaches Notch Sixty."
        case .source(let uid) where uid == ProgramFoldDown.driverSourceUID:
            guard arrangement?.layout.driverLayout != nil else {
                return "The virtual audio driver has no \(arrangement?.layout.displayName ?? "") layout. It carries 5.1, 7.1, 5.1.4 and 7.1.4."
            }
            return "Folding the virtual audio driver's \(arrangement?.layout.displayName ?? "") programme onto your two speaker feeds."
        case .source(let uid):
            let name = engine.programSourceCandidates.first { $0.uid == uid }?.name ?? uid
            return "Folding \(name) onto your two speaker feeds. Set the macOS output to \(name) so the player sends the full program there."
        case .waitForDevice(let uid):
            return "Waiting for the program source (\(uid)) to return. Notch Sixty never switches to another device."
        case .channelCountMismatch(let expected, let actual):
            return "The program source has \(actual) channels but your \(arrangement?.layout.displayName ?? "layout") program needs \(expected)."
        case .sampleRateUnsupported(let rate):
            return "The program source does not offer \(Int(rate)) Hz, the speaker output's rate. The fold never resamples."
        }
    }

    static let driverSourceNote = "Needs the driver: the fold runs only while the virtual driver is the audio input path (Settings). With the driver path off, the player or macOS folds as before."

    static let rebuildNote = "Changing the source, LFE or headroom restarts audio briefly and turns Quiet Zone off."

    var lfeNote: String {
        switch foldDown.lfe {
        case .drop: return "The LFE channel is not folded (ITU default)."
        case .foldPlus10dBWithLimiter: return "The LFE channel joins both feeds at +10 dB, with an output limiter at -1 dBFS."
        }
    }

    // MARK: - Edits

    func setSource(uid: String?) { edit { $0.programSourceDeviceUID = uid } }
    func setLFE(_ mode: FoldDownLFEMode) { edit { $0.lfe = mode } }
    func setHeadroom(_ headroom: FoldDownHeadroom) { edit { $0.headroom = headroom } }
    func setSurround(_ render: ProgramSurroundRender) {
        guard surroundOffered else { return }
        edit { $0.surround = render == .fold ? nil : render }
    }
    func setSurroundProfile(_ reference: BinauralProfileReference?) {
        guard surroundOffered else { return }
        if let reference, GenericHRTF.isGeneric(reference) {
            lastError = ProgramSurroundStatus.genericProfileReason
            objectWillChange.send()
            return
        }
        edit { $0.virtualSpeakerProfile = reference }
    }

    private func edit(_ change: (inout ProgramFoldDown) -> Void) {
        guard isVisible, foldApplies, var arrangement else { return }
        let previous = arrangement
        var fold = arrangement.foldDown ?? ProgramFoldDown()
        change(&fold)
        if fold.usesDriverSource, arrangement.layout.driverLayout == nil {
            lastError = "The virtual audio driver has no \(arrangement.layout.displayName) layout. It carries 5.1, 7.1, 5.1.4 and 7.1.4."
            objectWillChange.send()
            return
        }
        arrangement.foldDown = fold == ProgramFoldDown() ? nil : fold
        guard arrangement != previous else { return }
        do {
            try profiles.replaceSelectedSystemArrangement(arrangement)
            try engine.applyProgramFoldDown(ProgramFoldDownPlan(layout: arrangement.layout, foldDown: fold))
            lastError = nil
            objectWillChange.send()
        } catch {
            // Stored state and the engine go back together.
            try? profiles.replaceSelectedSystemArrangement(previous)
            let priorFold = previous.foldDown ?? ProgramFoldDown()
            try? engine.applyProgramFoldDown(ProgramFoldDownPlan(layout: previous.layout, foldDown: priorFold))
            lastError = error.localizedDescription
            objectWillChange.send()
        }
    }
}
