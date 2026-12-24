import CoreAudio
import Foundation

/// E38 S27 (owner, 12 Dec 2026): reads and sets the selected physical output's nominal sample rate, so the Dashboard can
/// offer a rate picker. The app otherwise only follows the device's rate. Setting the rate is a Core Audio control call
/// made off the main thread and never from the realtime path; the engine's existing nominal-rate listener
/// (`monitorSampleRate`) then rebuilds the graph through `performSampleRateReconfiguration`, so there is no second
/// reconfiguration path. The app never resamples to hide a mismatch (AGENTS section 3).
protocol OutputSampleRateControlling: AnyObject, Sendable {
    /// The rates the device offers: discrete values as reported (at most 384 kHz, the supported maximum), and the standard rates (44.1 to 384 kHz) that fall inside
    /// each continuous range.
    func availableRates(deviceID: AudioDeviceID) throws -> [Double]
    func nominalRate(deviceID: AudioDeviceID) throws -> Double
    func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws
    /// Calls `handler` on the main queue whenever the device's nominal rate changes (for example from Audio MIDI Setup).
    /// Cancel the returned token to stop.
    func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation?
}

/// Used from the main actor only (created and cancelled there, and in `deinit` of its owner).
final class OutputSampleRateObservation: @unchecked Sendable {
    private var cancelAction: (() -> Void)?
    init(_ cancel: @escaping () -> Void) { cancelAction = cancel }
    func cancel() { cancelAction?(); cancelAction = nil }
    deinit { cancel() }
}

enum OutputSampleRateList {
    static let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    /// Discrete entries (minimum equals maximum) are kept as reported; each continuous range contributes the standard rates
    /// inside it. Sorted, without duplicates.
    static func rates(from ranges: [AudioSampleRateRange]) -> [Double] {
        var out: [Double] = []
        for range in ranges {
            if range.minimum == range.maximum {
                out.append(range.minimum)
            } else {
                out.append(contentsOf: standardRates.filter { range.contains($0) })
            }
        }
        var seen = Set<Double>()
        return out.filter { $0 > 0 && $0 <= RateCapacity.supportedMaximumSampleRate && seen.insert($0).inserted }.sorted()
    }

    /// "44.1 kHz", "48 kHz", "352.8 kHz".
    static func label(_ rate: Double) -> String {
        let khz = rate / 1_000
        let text = khz == khz.rounded() ? String(format: "%.0f", khz) : String(format: "%g", (khz * 10).rounded() / 10)
        return "\(text) kHz"
    }
}

enum OutputSampleRateError: Error, Equatable, LocalizedError {
    case coreAudio(operation: String, status: OSStatus)
    case notApplied(requested: Double, actual: Double)
    /// E30 S6: above 384 kHz. Never written to a device.
    case aboveSupportedMaximum(Double)
    /// E30 S6: another device of this setup must run at the same rate and does not offer this one.
    case companionLacksRate(Double, device: String)
    /// E30 S6: the engine is starting, rebuilding or recovering, another rate change is in flight, or the output changed.
    case busy
    /// E30 G30: a measurement, a level session or a test signal is using the output.
    case outputInUse
    /// E30 G30, the other way round: a measurement was started while the device's rate was being changed.
    case rateChanging
    /// E30 G35: a speaker setup change has playback stopped between its stop and its start.
    case setupChanging

    var errorDescription: String? {
        switch self {
        case let .coreAudio(operation, status):
            return "Could not \(operation) (Core Audio status \(status))."
        case let .notApplied(requested, actual):
            return "The output stayed at \(OutputSampleRateList.label(actual)) when \(OutputSampleRateList.label(requested)) was requested."
        case let .aboveSupportedMaximum(rate):
            return "\(OutputSampleRateList.label(rate)) is not supported. "
                + "Notch Sixty runs up to \(OutputSampleRateList.label(RateCapacity.supportedMaximumSampleRate))."
        case let .companionLacksRate(rate, device):
            return "\(device) plays in this setup and does not offer \(OutputSampleRateList.label(rate)). The sample rate was not changed."
        case .busy:
            return "The output is busy. The sample rate was not changed; try again in a moment."
        case .outputInUse:
            return "A measurement or test signal is using the output. The sample rate was not changed; finish or stop it first."
        case .rateChanging:
            return "The output's sample rate is being changed. Try again in a moment."
        case .setupChanging:
            return "A speaker setup change is being applied. The sample rate was not changed; try again when it is done."
        }
    }
}

final class CoreAudioOutputSampleRateController: OutputSampleRateControlling {
    private let listeners: AudioPropertyListeners

    init(listeners: AudioPropertyListeners = .coreAudio) { self.listeners = listeners }

    func availableRates(deviceID: AudioDeviceID) throws -> [Double] {
        OutputSampleRateList.rates(from: try CoreAudioDeviceCatalogSupport.readAvailableSampleRateRanges(deviceID: deviceID))
    }

    func nominalRate(deviceID: AudioDeviceID) throws -> Double {
        try CoreAudioDeviceCatalogSupport.readNominalSampleRate(deviceID: deviceID)
    }

    func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {
        guard rate <= RateCapacity.supportedMaximumSampleRate else { throw OutputSampleRateError.aboveSupportedMaximum(rate) }
        let status = NominalSampleRateWriter.write(rate, to: deviceID)
        guard status == noErr else {
            throw OutputSampleRateError.coreAudio(operation: "set the output sample rate", status: status)
        }
        // The HAL applies the change asynchronously; wait a bounded 3 s (the caller runs on its own queue) before judging it
        // refused. The listener still corrects the picker if a slow DAC settles later.
        var actual = rate
        for _ in 0..<60 {
            actual = try nominalRate(deviceID: deviceID)
            if actual == rate { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw OutputSampleRateError.notApplied(requested: rate, actual: actual)
    }

    func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? {
        let address = NominalSampleRateWriter.address
        let listener = AudioPropertyListener { _, _ in handler() }
        guard listeners.add(deviceID, address, DispatchQueue.main, listener) == noErr else { return nil }
        return OutputSampleRateObservation { [listeners] in
            let address = NominalSampleRateWriter.address
            listeners.remove(deviceID, address, DispatchQueue.main, listener)
        }
    }
}
