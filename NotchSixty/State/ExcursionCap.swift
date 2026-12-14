import Foundation

/// E4 S21 (`e4.earned-cap`): what the speaker can take, from the measured lower limit and the
/// speaker's role only. The owner decided on 28 Oct 2026 that no driver data is typed in.
struct ExcursionLimits: Equatable, Sendable {
    /// Where the main speakers stop reproducing bass: the -10 dB point of the Room Correction
    /// measurement, or the bass-management crossover when there is no measurement.
    var mainLowerLimitHz: Double
    /// The bass-management crossover when a subwoofer is in the system; nil without one.
    var subCrossoverHz: Double?

    /// Used when nothing measured is available: mains with no sub are assumed to stop at 60 Hz.
    static let unmeasuredMainLowerLimitHz = 60.0

    /// The limits for the current system. The measured lower limit is the higher (more cautious) of
    /// the left and right -10 dB points of the Room Correction aggregate. Without a subwoofer it
    /// replaces the 60 Hz default; with one the mains are high-passed at the crossover, so the
    /// crossover is the floor and a lower measured point cannot loosen it.
    static func resolve(
        aggregate: RoomCorrectionAggregateResponse?,
        subwooferEnabled: Bool,
        crossoverHz: Double
    ) -> ExcursionLimits {
        let measured = aggregate.flatMap { aggregate -> Double? in
            let points = [aggregate.leftResponse, aggregate.rightResponse].compactMap {
                lowerLimitHz(frequenciesHz: $0.frequenciesHz, magnitudeDB: $0.magnitudeDB)
            }
            return points.max()
        }
        if subwooferEnabled {
            return ExcursionLimits(
                mainLowerLimitHz: max(crossoverHz, measured ?? crossoverHz),
                subCrossoverHz: crossoverHz
            )
        }
        return ExcursionLimits(
            mainLowerLimitHz: measured ?? unmeasuredMainLowerLimitHz,
            subCrossoverHz: nil
        )
    }

    /// The lower limit used when the core cannot allocate its scratch array: the top of the 200-1000 Hz reference band,
    /// which cuts the cap furthest (a conservative result, never a looser one than a measured limit).
    static let unavailableScratchLimitHz = 1000.0

    /// The -10 dB point of a measured response: the mean level of the 200-1000 Hz reference band,
    /// then the highest frequency below it where the response falls 10 dB under that mean
    /// (linear interpolation in dB over log frequency). Nil when the data is unusable or the
    /// response never falls 10 dB.
    static func lowerLimitHz(frequenciesHz: [Double], magnitudeDB: [Double]) -> Double? {
        guard frequenciesHz.count == magnitudeDB.count, frequenciesHz.count >= 4 else { return nil }
        // E21 S15 part 3l: the reference mean, the search and the log-frequency interpolation run in the core.
        var hz = 0.0
        let status = n60_anc_excursion_lower_limit_hz(frequenciesHz, magnitudeDB, UInt32(frequenciesHz.count), &hz)
        return lowerLimit(coreStatus: status, hz: hz)
    }

    /// Maps the core's verdict: 1 is a limit, -1 means the scratch allocation failed (the tightest limit, never a
    /// looser one), anything else is unusable data. Separate so a test can inject the failure status.
    static func lowerLimit(coreStatus: Int32, hz: Double) -> Double? {
        switch coreStatus {
        case 1: return hz
        case -1: return unavailableScratchLimitHz
        default: return nil
        }
    }
}

/// The most anti-noise (dBFS peak per channel) a tone may carry at each frequency. Mains fall
/// 12 dB per octave below their lower limit. With a sub, a tone at or below the crossover is the
/// sub's job (the mains are high-passed there), and the sub falls 12 dB per octave above the
/// crossover plus one octave. Every value is at most the live hard maximum, so the curve only ever
/// lowers the S20 cap.
struct ExcursionCapCurve: Equatable, Sendable {
    static let slopeDBPerOctave = 12.0
    /// The lowest the curve goes (dBFS), so a cap never reaches zero.
    static let floorDBFS = -80.0
    /// The microphone-move tracking range of a tone (S18b / S19): the cap at a tone is the lowest
    /// of the curve across it.
    static let trackFraction = 0.10

    let limits: ExcursionLimits

    init(limits: ExcursionLimits) {
        self.limits = limits
    }

    static var passbandDBFS: Double { LiveTreatmentSafeguards.hardMaximumPeakCapDBFS }

    /// The sub's own curve: flat up to the crossover plus one octave, then 12 dB per octave down.
    func subCapDBFS(atHz frequency: Double) -> Double {
        guard let crossover = limits.subCrossoverHz else { return Self.floorDBFS }
        let edge = crossover * 2
        return n60_anc_excursion_slope_cap_dbfs(frequency / edge, Self.passbandDBFS, Self.slopeDBPerOctave, Self.floorDBFS)
    }

    func mainCapDBFS(atHz frequency: Double) -> Double {
        n60_anc_excursion_slope_cap_dbfs(
            limits.mainLowerLimitHz / frequency, Self.passbandDBFS, Self.slopeDBPerOctave, Self.floorDBFS)
    }

    /// With a sub, a tone at or below the crossover is the sub's job (the mains are high-passed
    /// there); above it the mains carry the tone. Without a sub the mains carry everything.
    func capDBFS(atHz frequency: Double) -> Double {
        n60_anc_excursion_cap_dbfs(
            frequency, limits.mainLowerLimitHz, limits.subCrossoverHz ?? .nan, Self.passbandDBFS,
            Self.slopeDBPerOctave, Self.floorDBFS)
    }

    /// The cap for a tone that may drift by the tracking range: the lowest across it.
    func trackedCapDBFS(atHz frequency: Double) -> Double {
        n60_anc_excursion_tracked_cap_dbfs(
            frequency, limits.mainLowerLimitHz, limits.subCrossoverHz ?? .nan, Self.passbandDBFS,
            Self.slopeDBPerOctave, Self.floorDBFS, Self.trackFraction)
    }

    func trackedCapLinear(atHz frequency: Double) -> Float {
        Float(LiveTreatmentSafeguards.linearPeak(dbfs: trackedCapDBFS(atHz: frequency)))
    }
}

/// A 60 s running mean of the played anti-noise power per channel. When its RMS is above 6 dB
/// under the peak cap, the cap is held 6 dB lower without disarming, until the mean falls 1.5 dB
/// further. Pure and deterministic: the caller supplies the time and the played peak. A single
/// tone's RMS is its peak less 3 dB, which is the worst case for the sum of tones.
///
/// E4 S29: a second, 10-minute mean covers continuous low-frequency output over hours (overnight
/// runs). Its RMS must stay 9 dB under the cap; above that the same 6 dB hold applies, and it
/// releases 1.5 dB further down. The hold is in force when either mean asks for it.
struct ExcursionThermalIntegrator: Equatable, Sendable {
    static let timeConstantSeconds = 60.0
    static let marginBelowCapDB = 6.0
    static let releaseHysteresisDB = 1.5
    static let holdReductionDB = 6.0
    static let longTimeConstantSeconds = 600.0
    static let longMarginBelowCapDB = 9.0

    private(set) var meanPower = 0.0
    private(set) var longMeanPower = 0.0
    private var shortHolding = false
    private var longHolding = false
    var holding: Bool { shortHolding || longHolding }
    private var lastTime: TimeInterval?

    var holdReductionDB: Double { holding ? Self.holdReductionDB : 0 }

    mutating func reset() {
        self = ExcursionThermalIntegrator()
    }

    /// `nominalCapDBFS` is the cap before any hold. Returns true while the hold is in force.
    @discardableResult
    mutating func update(now: TimeInterval, playedPeakLinear: Double, nominalCapDBFS: Double) -> Bool {
        defer { lastTime = now }
        guard let last = lastTime, now > last else { return holding }
        let dt = now - last
        let peak = playedPeakLinear.isFinite ? max(0, playedPeakLinear) : 0
        // E21 S15 part 3l: the running means run in the core.
        meanPower = n60_anc_thermal_mean(meanPower, dt, Self.timeConstantSeconds, peak)
        longMeanPower = n60_anc_thermal_mean(longMeanPower, dt, Self.longTimeConstantSeconds, peak)
        Self.step(&shortHolding, meanPower: meanPower, limit: nominalCapDBFS - Self.marginBelowCapDB)
        Self.step(&longHolding, meanPower: longMeanPower, limit: nominalCapDBFS - Self.longMarginBelowCapDB)
        return holding
    }

    private static func step(_ holding: inout Bool, meanPower: Double, limit: Double) {
        let rmsDB = n60_anc_mean_power_db(meanPower)
        if holding {
            if rmsDB < limit - releaseHysteresisDB { holding = false }
        } else if rmsDB > limit {
            holding = true
        }
    }
}
