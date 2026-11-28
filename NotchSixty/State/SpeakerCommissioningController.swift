import Combine
import Foundation

// E8 S14: mute, solo, Identify and the safe first start, for the routing editor and the Dashboard notice. Main actor;
// the engine does the work (`AudioIOEngine+Commissioning.swift`), this keeps the guided check's position and the words.

@MainActor
protocol SpeakerCommissioningHost: AnyObject {
    var commissioningState: SpeakerCommissioningState { get }
    var speakerRoutingConfiguration: SpeakerRoutingConfiguration? { get }
    var commissioningRunning: Bool { get }
    func setCommissioningState(_ state: SpeakerCommissioningState) throws
    func playIdentify(way wayID: UUID) throws
    func stopIdentify() throws
    func unconfirmedCommissioningWays(deviceUID: String?) -> [UUID]
    func confirmCommissioningWays(_ ids: [UUID]) throws
}

extension AudioIOEngine: SpeakerCommissioningHost {
    var commissioningRunning: Bool { lifecycleState == .running }
}

@MainActor
final class SpeakerCommissioningController: ObservableObject {
    @Published private(set) var state = SpeakerCommissioningState()
    @Published private(set) var unconfirmed: [UUID] = []
    @Published private(set) var message: String?
    /// The way the guided check is on, nil when no check is open.
    @Published private(set) var checkWay: UUID?

    private let host: SpeakerCommissioningHost
    private var identifyTask: Task<Void, Never>?
    /// How long after the noise starts the controller lets go of the silencing (the core stops the noise itself at the same time).
    var identifyHold: Duration = .seconds(SpeakerIdentify.durationSeconds + 0.3)

    init(host: SpeakerCommissioningHost) {
        self.host = host
        refresh()
    }

    deinit { MainActor.assumeIsolated { identifyTask?.cancel() } }

    func refresh() {
        state = host.commissioningState
        unconfirmed = host.unconfirmedCommissioningWays(deviceUID: nil)
    }

    func isMuted(_ id: UUID) -> Bool { state.muted.contains(id) }
    func isSoloed(_ id: UUID) -> Bool { state.soloed.contains(id) }
    func isIdentifying(_ id: UUID) -> Bool { state.identifying == id }
    func needsConfirmation(_ id: UUID) -> Bool { unconfirmed.contains(id) }

    // MARK: Mute and solo

    func toggleMute(_ id: UUID) {
        var next = host.commissioningState
        if !next.muted.insert(id).inserted { next.muted.remove(id) }
        apply(next)
    }

    func toggleSolo(_ id: UUID) {
        var next = host.commissioningState
        if !next.soloed.insert(id).inserted { next.soloed.remove(id) }
        apply(next)
    }

    func clearAll() {
        var next = host.commissioningState
        next.muted = []
        next.soloed = []
        apply(next)
    }

    /// Called when audio stops: solo and Identify never survive a Stop.
    func sessionStopped() {
        identifyTask?.cancel()
        checkWay = nil
        apply(host.commissioningState.clearingTransient())
    }

    // MARK: Identify

    /// Plays the Identify noise on one way with every other way silenced. Refused (with the reason) when the way has no
    /// protecting filter or limiter, or nothing is running.
    func identify(_ id: UUID) {
        guard host.commissioningRunning else { message = SpeakerIdentifyError.notRunning.localizedDescription; return }
        identifyTask?.cancel()
        var next = host.commissioningState
        next.identifying = id
        do {
            try host.setCommissioningState(next)   // the other ways go quiet first
            do { try host.playIdentify(way: id) } catch {
                var back = host.commissioningState
                back.identifying = nil
                try? host.setCommissioningState(back)
                throw error
            }
        } catch {
            message = error.localizedDescription
            refresh()
            return
        }
        message = nil
        refresh()
        identifyTask = Task { [weak self] in
            guard let hold = self?.identifyHold else { return }
            try? await Task.sleep(for: hold)
            guard !Task.isCancelled else { return }
            self?.endIdentify()
        }
    }

    func endIdentify() {
        identifyTask?.cancel()
        // Noise off first, then let the other ways back, so nothing but the identified driver ever sounds.
        do { try host.stopIdentify() } catch {
            message = "Identify could not be stopped (\(error.localizedDescription)). Stop playback from the main window."
            refresh()
            return
        }
        var next = host.commissioningState
        next.identifying = nil
        apply(next)
    }

    // MARK: Safe first start

    /// Opens the guided check on the first unconfirmed way.
    func beginCheck() {
        refresh()
        checkWay = unconfirmed.first
        if checkWay == nil { message = nil }
    }

    /// "Yes, the right driver sounded."
    func confirmCheckWay() {
        guard let id = checkWay else { return }
        do { try host.confirmCommissioningWays([id]) } catch { message = error.localizedDescription }
        refresh()
        checkWay = unconfirmed.first
    }

    /// "No, a different driver sounded": the way stays unconfirmed and programme audio stays held.
    func reportWrongDriver() {
        guard let id = checkWay else { return }
        message = "A different driver sounded for \(wayName(id)). Programme audio stays off. Check the amplifier cables, then reassign the output on the Speakers page."
        checkWay = nil
    }

    func closeCheck() { checkWay = nil }

    func wayName(_ id: UUID) -> String {
        let way = host.speakerRoutingConfiguration?.allWays.first { $0.id == id }
        return (way?.name.isEmpty ?? true) ? "this driver" : way!.name
    }

    // MARK: Dashboard notice

    var silencedWayCount: Int {
        guard let routing = host.speakerRoutingConfiguration else { return 0 }
        return routing.allWays.filter { state.isSilenced($0.id) }.count
    }

    private func apply(_ next: SpeakerCommissioningState) {
        do { try host.setCommissioningState(next) } catch { message = error.localizedDescription }
        refresh()
    }
}
