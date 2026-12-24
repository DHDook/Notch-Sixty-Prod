import Foundation

/// E30 S6 and S7 (`e30.everyday`): which rates the Dashboard's rate picker offers (the only place to choose one), and the
/// warning and way out it shows for a device above 384 kHz. Pure, so it is tested without a device.
struct OutputRateChoiceModel: Equatable {
    /// Rates the Dashboard's picker offers: the device's own, at most 384 kHz, that every other device of the setup can run
    /// too. The current rate is always there, even when it is one the app does not support, so the picker never shows a wrong one.
    var pickerRates: [Double]
    /// Rates to offer as buttons when the device is above 384 kHz, best first; empty otherwise.
    var switchRates: [Double]
    /// Why the device cannot play now, when it is above 384 kHz.
    var warning: String?
    /// The device's rates above 384 kHz, with the reason. nil when it has none.
    var unsupportedNote: String?
    /// Rates left out because another device of the setup does not offer them. nil when there are none.
    var companionNote: String?
    /// Automatic rate following may change the rate again.
    var followingNote: String?

    static let maximum = RateCapacity.supportedMaximumSampleRate
    /// Rates above the maximum a continuous range is described by.
    static let namedUnsupportedRates: [Double] = [705_600, 768_000, 1_411_200, 1_536_000]

    /// For the engine's output. Before the device has been read, or when it cannot be, the engine's device list stands in, so
    /// a device above the maximum is warned about whenever a start is refused for it.
    @MainActor
    static func make(engine: AudioIOEngine, rateModel: OutputSampleRatePickerModel, followsPlayerRate: Bool = false) -> OutputRateChoiceModel? {
        guard let device = engine.selectedOutputDevice else { return nil }
        return make(
            device: device,
            rates: rateModel.rates.isEmpty ? OutputSampleRateList.rates(from: device.availableSampleRateRanges) : rateModel.rates,
            current: rateModel.current ?? device.nominalSampleRate, companions: engine.outputRateCompanions,
            followsPlayerRate: followsPlayerRate)
    }

    /// The engine's last error is a start refusal that the warning beside the Dashboard's rate picker explains right now.
    /// The warning and this answer come from the same reading of the rate, so one of the two is always shown (G40).
    @MainActor
    static func explainsLastError(of engine: AudioIOEngine, rateModel: OutputSampleRatePickerModel) -> Bool {
        guard let device = engine.selectedOutputDevice, make(engine: engine, rateModel: rateModel)?.warning != nil else { return false }
        // The refusal names the rate the engine's list had, which a change made elsewhere can have left behind.
        return Set([device.nominalSampleRate, rateModel.current ?? 0]).contains { rate in
            rate > maximum && engine.lastErrorDescription == CoreAudioTransportError.sampleRateAboveSupportedMaximum(
                rate: rate, maximum: maximum).localizedDescription
        }
    }

    static func make(
        device: AudioOutputDevice, rates offered: [Double], current: Double?, companions: [AudioOutputDevice] = [],
        followsPlayerRate: Bool = false
    ) -> OutputRateChoiceModel {
        let supported = offered.filter { $0 <= maximum }
        let usable = supported.filter { rate in companions.allSatisfy { $0.supports(sampleRate: rate) } }
        let shown = Set(usable).union(current.map { [$0] } ?? [])
        let tooHigh = (current ?? 0) > maximum
        let switches = tooHigh ? switchRates(from: current ?? 0, usable: usable) : []
        var model = OutputRateChoiceModel(pickerRates: shown.sorted(), switchRates: switches)

        if tooHigh, let current {
            let start = "This device is set to \(label(current)). Notch Sixty supports rates up to \(label(maximum)), so it cannot play at this rate."
            if switches.isEmpty {
                model.warning = start + " No rate this setup can use was found on the device."
            } else {
                model.warning = start + " Switch the device to a supported rate:"
            }
        }
        let above = unsupportedRates(ranges: device.availableSampleRateRanges, current: current)
        if !above.isEmpty {
            model.unsupportedNote = "Not supported: \(list(above)). Notch Sixty's processing runs up to \(label(maximum))."
        }
        let blocked = supported.filter { rate in rate != current && !usable.contains(rate) }
        if !blocked.isEmpty {
            let names = companions.filter { device in blocked.contains { !device.supports(sampleRate: $0) } }.map(\.name)
            model.companionNote = "Not available in this setup: \(list(blocked)). \(names.formatted(.list(type: .and).locale(locale))) "
                + (names.count == 1 ? "does not offer " : "do not offer ") + (blocked.count == 1 ? "it." : "them.")
        }
        if followsPlayerRate {
            model.followingNote = "Automatic rate following is on, so a player can change this rate again."
        }
        return model
    }

    /// 384 and 352.8 kHz where the device offers them, the one of the current rate's family first (768 to 384, 705.6 to
    /// 352.8); otherwise the highest rate the setup can use.
    private static func switchRates(from current: Double, usable: [Double]) -> [Double] {
        let top = [384_000.0, 352_800.0].filter(usable.contains)
        guard !top.isEmpty else { return usable.max().map { [$0] } ?? [] }
        return top.sorted { a, b in
            let aFits = current.truncatingRemainder(dividingBy: a) == 0, bFits = current.truncatingRemainder(dividingBy: b) == 0
            return aFits == bFits ? a > b : aFits
        }
    }

    static func unsupportedRates(ranges: [AudioSampleRateRange], current: Double?) -> [Double] {
        var out = Set<Double>()
        for range in ranges where range.maximum > maximum {
            if range.minimum == range.maximum { out.insert(range.maximum) } else {
                out.formUnion(namedUnsupportedRates.filter(range.contains))
            }
        }
        if let current, current > maximum { out.insert(current) }
        return out.sorted()
    }

    /// The Dashboard picker's help: why rates are left out, where some are.
    var pickerHelp: String {
        (["The output device's sample rate. Notch Sixty never changes it on its own."] + [companionNote, unsupportedNote, followingNote].compactMap { $0 })
            .joined(separator: " ")
    }

    /// "48 kHz", with "(not supported)" above the maximum.
    static func pickerLabel(_ rate: Double) -> String { rate > maximum ? "\(label(rate)) (not supported)" : label(rate) }

    static func label(_ rate: Double) -> String { OutputSampleRateList.label(rate) }
    private static let locale = Locale(identifier: "en_US")
    private static func list(_ rates: [Double]) -> String { rates.map(label).formatted(.list(type: .and).locale(locale)) }
}
