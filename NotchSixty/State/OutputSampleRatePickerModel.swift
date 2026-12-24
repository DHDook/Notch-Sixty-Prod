import CoreAudio
import Foundation
import Observation

/// E38 S27: state behind the Dashboard's output sample-rate picker. It shows the rates the selected output offers and the
/// current nominal rate, follows external changes, and sets a chosen rate off the main thread. A refused rate shows an
/// inline error and snaps back to the device's actual rate. It never picks a rate on its own.
@MainActor
@Observable
final class OutputSampleRatePickerModel {
    private(set) var rates: [Double] = []
    private(set) var current: Double?
    private(set) var error: String?
    private(set) var isSetting = false
    /// E30 G48: an undo refused because another change was still running. Kept when that change ends, unlike `error`.
    private(set) var undoNotice: String?
    /// What the Dashboard's row shows.
    var message: String? { error ?? undoNotice }

    @ObservationIgnored private let controller: any OutputSampleRateControlling
    @ObservationIgnored private var deviceID: AudioDeviceID?
    @ObservationIgnored private var observation: OutputSampleRateObservation?
    @ObservationIgnored private var generation = 0
    /// E30 G29: undo of a chosen rate. Only what the user chose here is a step; a rate that changed elsewhere, another output
    /// or a refused undo clears it. An undo goes through `route`, so every refusal and the fade apply. Never in a snapshot.
    @ObservationIgnored let history = EditHistory<Double?>()
    /// False while the Dashboard is not shown: a change that ends then is no step of the page that is.
    @ObservationIgnored private var joinsUndo = false
    @ObservationIgnored private let queue = DispatchQueue(label: "notchsixty.output-rate", qos: .userInitiated)
    @ObservationIgnored private var requested: Double?
    /// E30 S6: how a chosen rate reaches the device. nil writes it straight away; with `e30.everyday` on the Dashboard sets the
    /// engine's route (`AudioIOEngine.changeOutputDeviceRate`), which fades a playing session out first.
    @ObservationIgnored var route: Route?
    typealias Route = @MainActor (Double, AudioDeviceID, any OutputSampleRateControlling) async throws -> Void

    init(controller: any OutputSampleRateControlling = CoreAudioOutputSampleRateController()) {
        self.controller = controller
    }

    /// Follows the selected output (nil clears the picker). Reads the list and current rate and watches for external changes.
    func bind(deviceID newID: AudioDeviceID?) {
        if newID != deviceID { history.clear() }
        observation?.cancel()
        observation = nil
        deviceID = newID
        generation += 1  // a set still in flight for the old device is dropped when it finishes
        isSetting = false
        error = nil
        undoNotice = nil
        requested = nil
        defer { history.observeLiveChange() }
        guard let newID else { rates = []; current = nil; return }
        rates = (try? controller.availableRates(deviceID: newID)) ?? []
        refreshCurrent()
        observation = controller.observeNominalRate(deviceID: newID) { [weak self] in
            Task { @MainActor [weak self] in self?.refreshCurrent() }
        }
    }

    /// The list shown, including the current rate when the device reports one outside its standard list.
    var displayedRates: [Double] {
        guard let current, !rates.contains(current) else { return rates }
        return (rates + [current]).sorted()
    }

    func refreshCurrent() {
        readCurrent()
        if !isSetting { history.observeLiveChange() }
    }

    private func readCurrent() {
        guard let deviceID else { return }
        current = try? controller.nominalRate(deviceID: deviceID)
        if let requested, current == requested { error = nil }  // a slow DAC that settled after the wait
    }

    /// Joins the window's undo. Without a route (the flag off) there is none.
    func attachUndo(_ undoManager: UndoManager?) {
        guard route != nil else { return }
        joinsUndo = true
        history.configure(undoManager: undoManager, live: { [weak self] in self?.current ?? nil }, applyAsync: { [weak self] rate in
            guard let self, let rate, let route, let deviceID else { throw OutputSampleRateError.busy }
            guard !isSetting else {
                undoNotice = "The undo was not done, because the sample rate was still changing."
                throw OutputSampleRateError.busy
            }
            begin(rate)
            try await run(rate, deviceID: deviceID, through: route, undoingFrom: nil)
        })
    }

    /// The Dashboard went away: no step stays, and a change still in flight adds none.
    func detachUndo() {
        joinsUndo = false
        history.clear()
    }

    /// Sets `rate` on the device off the main thread, once. The engine's own rate listener rebuilds the graph. A rate above
    /// the supported maximum is never written. The current rate goes to the route too: the engine then writes nothing, but
    /// rebuilds a session that was built for another rate.
    func choose(_ rate: Double) {
        guard let deviceID, !isSetting, rate != current || route != nil, rate <= RateCapacity.supportedMaximumSampleRate else { return }
        let before = current
        begin(rate)
        if let route {
            Task { try? await run(rate, deviceID: deviceID, through: route, undoingFrom: before) }
            return
        }
        let controller = self.controller
        let stamp = generation
        queue.async { [weak self] in
            let failure: String?
            do { try controller.setNominalRate(rate, deviceID: deviceID); failure = nil } catch { failure = error.localizedDescription }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.finishSetting(failure: failure, generation: stamp) }
            }
        }
    }

    private func begin(_ rate: Double) {
        isSetting = true
        error = nil
        undoNotice = nil
        requested = rate
    }

    /// `undoingFrom` is the rate an undo step goes back to; nil records none (the change is itself an undo, or the device was
    /// at a rate that is not supported, which cannot be chosen again).
    private func run(_ rate: Double, deviceID: AudioDeviceID, through route: Route, undoingFrom before: Double?) async throws {
        let stamp = generation
        var failure: (any Error)?
        do { try await route(rate, deviceID, controller) } catch { failure = error }
        guard stamp == generation else { return }
        finishSetting(failure: failure?.localizedDescription, generation: stamp)
        if let failure { throw failure }
        if joinsUndo, let before, before <= RateCapacity.supportedMaximumSampleRate, current == rate {
            history.record(before: before, after: rate, name: "Sample Rate")
        }
        history.observeLiveChange()
    }

    private func finishSetting(failure: String?, generation stamp: Int) {
        guard stamp == generation else { return }
        isSetting = false
        error = failure
        readCurrent()  // on refusal this snaps back to the actual rate
    }
}
