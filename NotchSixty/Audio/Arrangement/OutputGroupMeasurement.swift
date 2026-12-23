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

    var errorDescription: String? {
        switch self {
        case .noRouting:
            return "The output group has no speakers yet. Set them up on the Output Routing page first."
        case .activeSpeaker(let name):
            return "\(name) has separate driver outputs. A full-range sweep could damage a tweeter, so measure its drivers in the Speaker Lab."
        case .unconfirmedDriver(let name):
            return "\(name) has a high-pass or an imported filter, or its driver type is not confirmed. A full-range sweep could damage a tweeter, so confirm its driver type and remove that filter before measuring."
        case .unsupportedSpeaker(let name):
            return "\(name) does not play one of the measured channels, so this output group cannot be measured here."
        case .customMatrix:
            return "The output group uses extra matrix routes, which a measurement would leave out. Remove them in the routing editor to measure here."
        case .missingSpeaker(let role):
            return "No output is assigned to \(role.displayName) in the output group."
        case .writeBackMismatch:
            return "The output group's speakers changed since they were measured. Measure again."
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

    private static func roles(_ layout: OutputProgramLayout) -> [OutputProgramRole] {
        layout.roles.filter { $0 != .lowFrequencyEffects }
    }

    /// The profile the measurement path runs on. `layout` is the program layout the group plays.
    static func profile(
        group: OutputGroup, routing: SpeakerRoutingConfiguration?, layout: OutputProgramLayout
    ) throws -> OutputDeviceProfileConfiguration {
        guard let routing, routing.enabled, !routing.speakers.isEmpty else { throw OutputGroupMeasurementIssue.noRouting }
        guard routing.matrix.isEmpty else { throw OutputGroupMeasurementIssue.customMatrix }
        let lanes = roles(layout)
        var speakers: [SemanticSpeakerOutputAssignment] = []
        var subs: [PhysicalSubwooferOutputAssignment] = []
        for speaker in routing.speakers {
            let way = try measuredWay(speaker)
            switch speaker.source.kind {
            case .program:
                guard lanes.indices.contains(speaker.source.index),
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
        if let missing = lanes.first(where: { role in !speakers.contains { $0.role == role } }) {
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
        let lanes = roles(applied.programLayout)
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
        return next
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
        guard offsetSeconds != 0, !samples.isEmpty else { return samples }
        return try MeasurementCore.shiftCapture(samples, advanceFrames: offsetSeconds * sampleRate)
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
