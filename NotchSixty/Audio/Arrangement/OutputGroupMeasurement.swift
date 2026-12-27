import CoreAudio
import Foundation

// E39 S6b (Q13): measurement and correction through an output group. A group plays a speaker routing, which names no
// program or sub channel, so the measurement path reads the group as an enabled output device profile derived from that
// routing: one speaker per program role, one sub per sub lane, the leader as the reference device. What a design then
// changes in that profile (trim, delay, polarity, EQ) is written back into the way the speaker or sub plays through.
// Pure value logic: nothing here touches a device, a transport, the engine or an arm, and nothing runs on an audio thread.

enum OutputGroupMeasurementIssue: Error, Equatable, LocalizedError {
    case noRouting
    /// A full-range sweep must never reach a tweeter or midrange driver on its own.
    case activeSpeaker(String)
    /// What the output drives is a guess, or it has a high-pass the sweep would bypass.
    case unconfirmedDriver(String)
    case unsupportedSpeaker(String)
    /// Matrix entries feed outputs the measurement would not play.
    case customMatrix
    case missingSpeaker(OutputProgramRole)
    case writeBackMismatch
    case offsetTooLarge
    case keptEQFailed(String)

    var errorDescription: String? {
        switch self {
        case .noRouting:
            return "The output group has no speakers yet. Set them up on the Output Routing page first."
        case .activeSpeaker(let name):
            return "\(name) has separate driver outputs. A full-range sweep could damage a tweeter, so measure its drivers in the Speaker Lab."
        case .unconfirmedDriver(let name):
            return "\(name) has a high-pass or an imported filter, or its driver type is not confirmed. A full-range sweep could damage a tweeter. Choose its driver type under Driver types beside the measurement or on the Output Routing page; if it has a high-pass, measure it in the Speaker Lab instead."
        case .unsupportedSpeaker(let name):
            return "\(name) does not play one of the measured channels, so this output group cannot be measured here."
        case .customMatrix:
            return "The output group uses extra matrix routes, which a measurement would leave out. Remove them in the routing editor to measure here."
        case .missingSpeaker(let role):
            return "No output is assigned to \(role.displayName) in the output group."
        case .writeBackMismatch:
            return "The output group's speakers changed since they were measured. Measure again."
        case .keptEQFailed(let name):
            return "The EQ kept on \(name) could not be added to the measurement, so nothing was stored. Check that EQ in the routing editor, then measure again."
        case .offsetTooLarge:
            return "The offset between the output devices is too large to measure them together. Measure the offset again on the Output Routing page."
        }
    }
}

enum OutputGroupMeasurement {
    /// `RoutingEQSection.type` of a high-pass: the migration writes a tri-amped tweeter's second one as such sections.
    private static let highPassSection = 4

    /// The way of `speaker` a sweep may play through: exactly one, and not a driver that needs protection. The sweep
    /// bypasses the way's filters, so a main must be a driver the user or the setup named, with no high-pass guarding it.
    static func measuredWay(_ speaker: RoutedSpeaker) throws -> RoutedWay {
        guard speaker.ways.count == 1, let way = speaker.ways.first, way.role != .tweeter, way.role != .midrange else {
            throw OutputGroupMeasurementIssue.activeSpeaker(speaker.name)
        }
        // A sub's sweep skips its own filters too, but a sub needs none of them for its safety.
        let guarded = way.highPass != nil || way.importedFIR != nil || way.eq.contains { $0.type == highPassSection }
        if way.role == nil || way.roleInferred == true || (speaker.source.kind == .program && guarded) {
            throw OutputGroupMeasurementIssue.unconfirmedDriver(speaker.name)
        }
        return way
    }

    /// The routed speaker an ordinary (full-range) sweep of `source` would play through.
    static func speaker(
        for source: MultichannelCalibrationSource, in routing: SpeakerRoutingConfiguration, layout: OutputProgramLayout
    ) -> RoutedSpeaker? {
        routing.speakers.first { speaker in
            switch source {
            case .speaker(let role):
                return speaker.source.kind == .program && layout.roles.indices.contains(speaker.source.index)
                    && layout.roles[speaker.source.index] == role
            case .subwoofer(let index):
                return speaker.source.kind == .sub && speaker.source.index == Int(index)
            }
        }
    }

    /// The profile the measurement path runs on. `layout` is the program layout the group plays. With `namesOnly` (the
    /// Speaker Lab, S6c G22) a speaker that no full-range sweep may play stands in with its lowest driver's output, so the
    /// group has an identity and its drivers can be swept one by one; `AudioIOEngine.measurementLabRoutePlan(for:)` still
    /// refuses a full-range sweep of that speaker by name.
    static func profile(
        group: OutputGroup, routing: SpeakerRoutingConfiguration?, layout: OutputProgramLayout, namesOnly: Bool = false
    ) throws -> OutputDeviceProfileConfiguration {
        guard let routing, routing.enabled, !routing.speakers.isEmpty else { throw OutputGroupMeasurementIssue.noRouting }
        guard routing.matrix.isEmpty else { throw OutputGroupMeasurementIssue.customMatrix }
        let lanes = layout.roles  // the graph's numbers, the LFE counted (S6c, G23)
        let managed = routing.speakers.contains { $0.source.kind == .sub }
        var speakers: [SemanticSpeakerOutputAssignment] = []
        var subs: [PhysicalSubwooferOutputAssignment] = []
        for speaker in routing.speakers {
            let way: RoutedWay
            do { way = try measuredWay(speaker) } catch {
                guard namesOnly, let lowest = lowestWay(speaker) else { throw error }
                way = lowest
            }
            switch speaker.source.kind {
            case .program:
                guard lanes.indices.contains(speaker.source.index),
                      !(managed && lanes[speaker.source.index] == .lowFrequencyEffects),  // the subs carry it
                      !speakers.contains(where: { $0.role == lanes[speaker.source.index] })
                else { throw OutputGroupMeasurementIssue.unsupportedSpeaker(speaker.name) }
                speakers.append(.init(
                    role: lanes[speaker.source.index], destination: way.endpoint, calibration: speakerCalibration(way)))
            case .sub:
                guard speaker.source.index >= 0, !subs.contains(where: { Int($0.index) == speaker.source.index })
                else { throw OutputGroupMeasurementIssue.unsupportedSpeaker(speaker.name) }
                subs.append(.init(
                    index: UInt32(speaker.source.index), destination: way.endpoint, calibration: subCalibration(way)))
            }
        }
        if let missing = lanes.first(where: { role in
            !(managed && role == .lowFrequencyEffects) && !speakers.contains { $0.role == role }
        }) {
            throw OutputGroupMeasurementIssue.missingSpeaker(missing)
        }
        return OutputDeviceProfileConfiguration(
            enabled: true, programLayout: layout,
            speakerAssignments: speakers,
            subwooferAssignments: subs.sorted { $0.index < $1.index },
            referenceDeviceUID: group.leaderUID)
    }

    /// `routing` with what `applied` changed against the profile derived from `routing` itself. Values replace, as in the
    /// single-device profile; a field the design left alone keeps the routing's exact value, including one the profile
    /// cannot hold (a boost, or a shelf). Endpoints, crossovers, limiters and protection never change.
    static func writing(
        _ applied: OutputDeviceProfileConfiguration, into routing: SpeakerRoutingConfiguration
    ) throws -> SpeakerRoutingConfiguration {
        let lanes = applied.programLayout.roles
        var next = routing
        for index in next.speakers.indices {
            let speaker = next.speakers[index]
            var way = try measuredWay(speaker)
            switch speaker.source.kind {
            case .program:
                guard lanes.indices.contains(speaker.source.index),
                      let target = applied.speakerAssignments.first(where: { $0.role == lanes[speaker.source.index] }),
                      target.destination == way.endpoint else { throw OutputGroupMeasurementIssue.writeBackMismatch }
                let old = speakerCalibration(way), new = target.calibration ?? SemanticSpeakerCalibration()
                if new.trimDB != old.trimDB { way.trimDB = new.trimDB }
                if new.delayMilliseconds != old.delayMilliseconds { way.delayMilliseconds = new.delayMilliseconds }
                way.polarityInverted = new.polarityInverted
                if new.eqBands != old.eqBands { way.eq = replacing(way.eq, first: old.eqBands.count, with: new.eqBands) }
            case .sub:
                guard let target = applied.subwooferAssignments.first(where: { Int($0.index) == speaker.source.index }),
                      target.destination == way.endpoint else { throw OutputGroupMeasurementIssue.writeBackMismatch }
                let old = subCalibration(way), new = target.calibration ?? PhysicalSubwooferCalibration()
                if new.gainDB != old.gainDB { way.trimDB = new.gainDB }
                if new.delayMilliseconds != old.delayMilliseconds { way.delayMilliseconds = new.delayMilliseconds }
                way.polarityInverted = new.polarityInverted
                if new.eqBands != old.eqBands { way.eq = replacing(way.eq, first: old.eqBands.count, with: new.eqBands) }
            }
            next.speakers[index].ways[0] = way
        }
        // S6c (G25): what these values came from. A design without a summary leaves an old one only while it changes nothing.
        if let summary = applied.calibrationSummary {
            next.measuredCalibration = summary
        } else if next != routing {
            next.measuredCalibration = nil
        }
        return next
    }

    /// `routing` with the calibration (trim, delay, polarity, EQ) of `earlier`, way by way. Wiring, crossovers and limiters
    /// stay as they are now; refused when a way was added, removed or moved since, because its values are not its own.
    static func restoringCalibration(
        of earlier: SpeakerRoutingConfiguration, in routing: SpeakerRoutingConfiguration
    ) throws -> SpeakerRoutingConfiguration {
        let before = earlier.speakers.flatMap(\.ways)
        guard before.map(\.id) == routing.speakers.flatMap({ $0.ways.map(\.id) }) else {
            throw OutputGroupMeasurementIssue.writeBackMismatch
        }
        var next = routing
        for s in next.speakers.indices {
            for w in next.speakers[s].ways.indices {
                var way = next.speakers[s].ways[w]
                guard let old = before.first(where: { $0.id == way.id }), old.endpoint == way.endpoint else {
                    throw OutputGroupMeasurementIssue.writeBackMismatch
                }
                way.trimDB = old.trimDB
                way.delayMilliseconds = old.delayMilliseconds
                way.polarityInverted = old.polarityInverted
                way.eq = old.eq
                next.speakers[s].ways[w] = way
            }
        }
        next.measuredCalibration = earlier.measuredCalibration
        return next
    }

    private static func lowestWay(_ speaker: RoutedSpeaker) -> RoutedWay? {
        speaker.ways.min { ($0.effectiveHighPassHz ?? 0) < ($1.effectiveHighPassHz ?? 0) }
    }

    /// What of `speaker`'s way a new calibration leaves alone and the raw sweep skips (S6c, G24, G126): the EQ that is not
    /// a calibration band, the Linkwitz transform, the crossover filters, the linearisation and an imported FIR. nil when
    /// there is none, or when the speaker may not be swept whole.
    static func keptEQ(of speaker: RoutedSpeaker) -> KeptWayEQ? {
        guard let way = try? measuredWay(speaker) else { return nil }
        let limit = speaker.source.kind == .sub
            ? PhysicalSubwooferCalibration.maximumEQBandCount : SemanticSpeakerCalibration.maximumEQBandCount
        var replaced = 0
        let sections = way.eq.filter { section in
            guard band(section) != nil, replaced < limit else { return true }
            replaced += 1
            return false
        }
        guard !sections.isEmpty || way.linkwitz != nil || way.highPass != nil || way.lowPass != nil
                || way.linearisation != nil || way.importedFIR != nil else { return nil }
        return KeptWayEQ(
            name: speaker.name, sections: sections, linkwitz: way.linkwitz, highPass: way.highPass, lowPass: way.lowPass,
            realisation: way.realisation, linearisation: way.linearisation, importedFIR: way.importedFIR,
            compensation: speaker.phaseCompensation)
    }

    // MARK: Calibration of one way

    private static func speakerCalibration(_ way: RoutedWay) -> SemanticSpeakerCalibration {
        SemanticSpeakerCalibration(
            trimDB: clamp(way.trimDB, SemanticSpeakerCalibration.trimRangeDB),
            delayMilliseconds: clamp(way.delayMilliseconds, SemanticSpeakerCalibration.delayRangeMilliseconds),
            polarityInverted: way.polarityInverted,
            eqBands: Array(way.eq.compactMap(band).prefix(SemanticSpeakerCalibration.maximumEQBandCount)))
    }

    private static func subCalibration(_ way: RoutedWay) -> PhysicalSubwooferCalibration {
        PhysicalSubwooferCalibration(
            gainDB: clamp(way.trimDB, PhysicalSubwooferCalibration.gainRangeDB),
            delayMilliseconds: clamp(way.delayMilliseconds, PhysicalSubwooferCalibration.delayRangeMilliseconds),
            polarityInverted: way.polarityInverted,
            eqBands: Array(way.eq.compactMap(band).prefix(PhysicalSubwooferCalibration.maximumEQBandCount)))
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private static let peaking = 0

    /// A calibration band is a cut-only peak; every other section belongs to the speaker and stays in the routing.
    private static func band(_ section: RoutingEQSection) -> OutputCalibrationEQBand? {
        guard section.type == peaking else { return nil }
        let band = OutputCalibrationEQBand(frequencyHz: section.frequencyHz, gainDB: section.gainDB, q: section.q)
        return (try? band.validate()) == nil ? nil : band
    }

    /// Replaces the first `count` calibration bands, the ones the profile held; any past its limit stay.
    private static func replacing(
        _ sections: [RoutingEQSection], first count: Int, with bands: [OutputCalibrationEQBand]
    ) -> [RoutingEQSection] {
        var held = 0
        return sections.filter {
            guard band($0) != nil, held < count else { return true }
            held += 1
            return false
        }
            + bands.map { RoutingEQSection(type: peaking, frequencyHz: $0.frequencyHz, gainDB: $0.gainDB, q: $0.q) }
    }
}

/// EQ a speaker keeps whatever a correction does. Playback has it, an ordinary sweep does not, so it is added to the
/// capture before anything is designed from it: the sweep itself gets no louder and reaches no driver it did not.
struct KeptWayEQ: Equatable, Sendable {
    var name: String
    var sections: [RoutingEQSection]
    var linkwitz: RoutingLinkwitz?
    var highPass: CrossoverCore.FilterSpec?
    var lowPass: CrossoverCore.FilterSpec?
    var realisation: RoutingRealisation = .iir
    var linearisation: RoutedWayLinearisation?
    var importedFIR: RoutingImportedFIR?
    /// The speaker's phase-compensation choice, and how playback realises it now (nil: minimum phase plays).
    var compensation: CrossoverPhaseCompensation?
    var phase: Phase?

    struct Phase: Equatable, Sendable {
        var budget: CrossoverLatencyBudget
        var restoreFrames: Int

        /// Designs what is not cached yet: for a worker thread only.
        var policy: RoutedPhasePolicy {
            RoutedPhasePolicy(budget: budget, restoreFrames: restoreFrames) {
                RoutedPhaseDesignCache.shared.cached($0) ?? RoutedPhaseDesigner.design($0)
            }
        }
    }

    /// Rendered by the graph stages that play it, at the capture's own rate, without the latency of its FIR (playback
    /// delays the other outputs to match). Allocates: call it on a worker thread.
    func applying(to samples: [Float], sampleRate: Double) throws -> [Float] {
        guard !samples.isEmpty else { return samples }
        var way = RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "measurement", channelIndex: 0))
        way.eq = sections
        way.linkwitz = linkwitz
        way.highPass = highPass
        way.lowPass = lowPass
        way.realisation = realisation
        way.linearisation = linearisation
        way.importedFIR = importedFIR
        guard let filtered = try? way.renderedOffline(
                  samples, sampleRate: sampleRate, flushFrames: 0, asMeasuredResponse: true,
                  compensation: compensation, phase: phase?.policy),
              filtered.count == samples.count, filtered.allSatisfy(\.isFinite)
        else { throw OutputGroupMeasurementIssue.keptEQFailed(name) }
        return filtered
    }
}

// MARK: - The offset a member's capture carries

/// How much later a source plays in the measurement aggregate because of the device it is on. Playback on satellites
/// removes that offset itself, so it leaves the capture before anything is read from it. Playback through an aggregate
/// (`e37.clock-sync` off) keeps it, so there it stays in the capture and the alignment removes it.
struct MeasurementOffsetCorrection: Equatable, Sendable {
    /// Positive: the source plays later than the reference device, so its capture is advanced by this much.
    var offsetSeconds: Double = 0
    /// True when no aggregate offset is stored for the pair and rate, so the devices' reported latencies stand in.
    var isEstimated = false
    /// The device the offset belongs to; nil for the reference device.
    var deviceUID: String?
    /// The source's kept EQ (S6c, G24), set only for a capture a correction or an alignment is designed from.
    var keptEQ: KeptWayEQ?

    /// True when the capture has to change before it is read.
    var changesCapture: Bool { offsetSeconds != 0 || keptEQ != nil }

    static let none = MeasurementOffsetCorrection()
    static let estimatedWarning = "Offset estimated: measure for best sub alignment."

    var warning: String? { isEstimated ? Self.estimatedWarning : nil }

    /// The offset against `other` instead of the reference device, for captures already aligned to `other`'s arrival.
    func relative(to other: MeasurementOffsetCorrection) -> MeasurementOffsetCorrection {
        if deviceUID == other.deviceUID { return .none } // one device: its offset cancels, whatever it is
        return MeasurementOffsetCorrection(
            offsetSeconds: offsetSeconds - other.offsetSeconds, isEstimated: isEstimated || other.isEstimated)
    }

    func applying(to samples: [Float], sampleRate: Double) throws -> [Float] {
        guard !samples.isEmpty else { return samples }
        let shifted = offsetSeconds == 0
            ? samples : try MeasurementCore.shiftCapture(samples, advanceFrames: offsetSeconds * sampleRate)
        return try keptEQ?.applying(to: shifted, sampleRate: sampleRate) ?? shifted
    }

    /// `factory` with every capture marked with this offset; `factory` itself when there is nothing to take out.
    func marking(_ factory: @escaping MultiMicTransportFactory, sampleRate: Double) -> MultiMicTransportFactory {
        guard changesCapture else { return factory }
        return { primary, additional in
            OffsetMarkingCalibrationTransport.wrapping(
                try factory(primary, additional), correction: self, sampleRate: sampleRate)
        }
    }

    /// `deviceUID` against `referenceUID` at `sampleRate`: the measured record, else the reported latency difference.
    /// Never refuses: a missing reading counts as no difference and the result still says it is an estimate.
    static func resolve(
        deviceUID: String, referenceUID: String, sampleRate: Double, table: DeviceOffsetTable?,
        reportedLatencySeconds: (String) -> Double?
    ) -> MeasurementOffsetCorrection {
        if deviceUID == referenceUID { return .none }
        if let measured = table?.aggregateOffsetSeconds(
            referenceUID: referenceUID, deviceUID: deviceUID, sampleRate: sampleRate) {
            return MeasurementOffsetCorrection(offsetSeconds: measured, deviceUID: deviceUID)
        }
        guard let device = reportedLatencySeconds(deviceUID), let reference = reportedLatencySeconds(referenceUID),
              device.isFinite, reference.isFinite else { return MeasurementOffsetCorrection(isEstimated: true, deviceUID: deviceUID) }
        return MeasurementOffsetCorrection(offsetSeconds: device - reference, isEstimated: true, deviceUID: deviceUID)
    }
}

extension LiveNChannelOutputRoutePlan {
    /// The device that owns a flattened physical channel, with `outputs` the devices the plan was made from.
    func deviceUID(ofPhysicalChannel channel: UInt32, outputs: [AudioOutputDevice]) -> String? {
        var end: UInt32 = 0
        for uid in orderedDeviceUIDs {
            guard let device = outputs.first(where: { $0.uid == uid }) else { return nil }
            end += device.outputChannelCount
            if channel < end { return uid }
        }
        return nil
    }
}

/// A capture that still carries its source device's offset.
struct PendingCaptureOffset: Equatable, Sendable {
    var correction: MeasurementOffsetCorrection
    var sampleRate: Double
}

extension MultichannelCalibrationCapture {
    /// Every microphone's capture with the device offset taken out, so the campaign, music and BRIR takes read arrivals on
    /// the reference device's timeline. `referenceSamples` is an electrical input, not a microphone, and keeps its clock.
    /// A fractional shift transforms the whole capture: call it on a worker thread.
    func offsetCorrected() throws -> MultichannelCalibrationCapture {
        guard let pending = pendingOffset else { return self }
        var corrected = self
        corrected.samples = try pending.correction.applying(to: samples, sampleRate: pending.sampleRate)
        corrected.seatSamples = try seatSamples.map { try pending.correction.applying(to: $0, sampleRate: pending.sampleRate) }
        corrected.pendingOffset = nil
        return corrected
    }
}

extension MultichannelLaneProgram {
    /// This lane moved so it leaves its device together with a sweep on another one: playback on satellites lines the two
    /// up itself, a measurement aggregate does not. `own` and `reference` are the two devices' offsets; the capture then
    /// carries `reference` alone. Whole frames move the start, the rest is a fractional shift in the core (worker thread).
    func aligned(
        from own: MeasurementOffsetCorrection, to reference: MeasurementOffsetCorrection, sampleRate: Double
    ) throws -> MultichannelLaneProgram {
        let delayFrames = (reference.offsetSeconds - own.offsetSeconds) * sampleRate
        guard delayFrames != 0 else { return self }
        let whole = delayFrames.rounded(.down)
        guard whole.isFinite, abs(whole) < Double(Int32.max), startFrame + Int(whole) >= 0 else {
            throw OutputGroupMeasurementIssue.offsetTooLarge
        }
        var moved = self
        moved.startFrame += Int(whole)
        let fraction = delayFrames - whole
        if fraction > 0 {
            let room = [Float](repeating: 0, count: Self.fractionalShiftRoom)
            moved.samples = try MeasurementCore.shiftCapture(samples + room, advanceFrames: -fraction)
        }
        return moved
    }

    /// Silence after the lane, so a fraction of a frame of delay cuts nothing off.
    private static let fractionalShiftRoom = 64
}

/// Wraps a measurement transport on a group member and marks its capture with the member's offset. The capture is
/// materialised on the main actor in places, so the shift itself waits for `offsetCorrected()` on the worker.
final class OffsetMarkingCalibrationTransport: MultichannelCalibrationTransporting {
    private let inner: any MultichannelCalibrationTransporting
    private let pending: PendingCaptureOffset

    init(_ inner: any MultichannelCalibrationTransporting, pending: PendingCaptureOffset) {
        self.inner = inner
        self.pending = pending
    }

    /// `inner` itself for the reference device, so a single device keeps today's transport unchanged.
    static func wrapping(
        _ inner: any MultichannelCalibrationTransporting, correction: MeasurementOffsetCorrection, sampleRate: Double
    ) -> any MultichannelCalibrationTransporting {
        guard correction != .none else { return inner }
        return OffsetMarkingCalibrationTransport(inner, pending: .init(correction: correction, sampleRate: sampleRate))
    }

    var ioDeviceID: AudioObjectID? { inner.ioDeviceID }
    func start() throws { try inner.start() }
    func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? { inner.snapshot() }
    func cancel() { inner.cancel() }

    func finishAndMaterialize() throws -> MultichannelCalibrationCapture {
        var capture = try inner.finishAndMaterialize()
        capture.pendingOffset = pending
        return capture
    }
}
