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

    @ObservationIgnored private let controller: any OutputSampleRateControlling
    @ObservationIgnored private var deviceID: AudioDeviceID?
    @ObservationIgnored private var observation: OutputSampleRateObservation?
    @ObservationIgnored private var generation = 0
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
        observation?.cancel()
        observation = nil
        deviceID = newID
        generation += 1  // a set still in flight for the old device is dropped when it finishes
        isSetting = false
        error = nil
        requested = nil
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
        guard let deviceID else { return }
        current = try? controller.nominalRate(deviceID: deviceID)
        if let requested, current == requested { error = nil }  // a slow DAC that settled after the wait
    }

    /// Sets `rate` on the device off the main thread, once. The engine's own rate listener rebuilds the graph. A rate above
    /// the supported maximum is never written. The current rate goes to the route too: the engine then writes nothing, but
    /// rebuilds a session that was built for another rate.
    func choose(_ rate: Double) {
        guard let deviceID, !isSetting, rate != current || route != nil, rate <= RateCapacity.supportedMaximumSampleRate else { return }
        isSetting = true
        error = nil
        requested = rate
        let controller = self.controller
        let stamp = generation
        if let route {
            Task { [weak self] in
                let failure: String?
                do { try await route(rate, deviceID, controller); failure = nil } catch { failure = error.localizedDescription }
                self?.finishSetting(failure: failure, generation: stamp)
            }
            return
        }
        queue.async { [weak self] in
            let failure: String?
            do { try controller.setNominalRate(rate, deviceID: deviceID); failure = nil } catch { failure = error.localizedDescription }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.finishSetting(failure: failure, generation: stamp) }
            }
        }
    }

    private func finishSetting(failure: String?, generation stamp: Int) {
        guard stamp == generation else { return }
        isSetting = false
        error = failure
        refreshCurrent()  // on refusal this snaps back to the actual rate
    }
}
