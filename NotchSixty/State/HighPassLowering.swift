import Foundation

// E39 S6f (G87, owner 23 Dec 2026): a tweeter's high-pass that goes down by more than an octave is not applied until the
// user confirms it, with the driver and both corners named. There is no fixed limit. The routing editor asks; every other
// caller that changes a routing is refused with the same sentence. Undo, redo, Cancel and rollbacks go back to a setup that
// was in use, so they are never asked. Launch, a system switch (a click, a shortcut or the control API), a snapshot and a
// backup restore load a stored system through `applySystemEngineState` and are not asked either.
//
// S6i: the same question covers a woofer or midrange that would lose its low-pass (G113), and Full setup's move to another
// device that leaves an active crossover behind (G114, owner 24 Dec 2026).

/// One driver whose filter a change takes away or lowers, as the question the user answers.
struct HighPassLowering: Codable, Equatable, Sendable {
    enum Kind: Codable, Equatable, Sendable {
        /// A tweeter's high-pass would go down by more than an octave.
        case highPass
        /// A woofer or midrange would play without its low-pass; `fromHz` is the corner it has now.
        case lowPass
        /// The speakers would move from one device to another, where the crossover does not go with them.
        case crossover(from: String, to: String)
    }

    var kind = Kind.highPass
    var driver: String
    var fromHz: Double
    /// nil: it would have no high-pass at all.
    var toHz: Double?
    /// The other drivers the same change touches: one answer covers them all, so all are named.
    var others: [HighPassLowering] = []

    /// A driver would lose a filter altogether. Only the routing editor lets the user confirm that.
    var removesFilter: Bool {
        if case .crossover = kind { return false }
        return toHz == nil || others.contains { $0.toHz == nil }
    }

    var title: String {
        switch kind {
        case .highPass: "Lower the tweeter's high-pass?"
        case .lowPass: "Remove the low-pass?"
        case .crossover: "Play without the crossover?"
        }
    }

    var confirmTitle: String {
        switch kind {
        case .highPass: "Lower it"
        case .lowPass: "Remove it"
        case .crossover: "Play without it"
        }
    }

    /// What a caller that cannot ask adds to the message.
    var refusal: String {
        if case .crossover = kind { return message + " Nothing was changed." }
        return message + " It was not changed: confirm it in the routing editor on the Speakers & Room page."
    }

    var message: String {
        var text = own
        let lowered = others.filter { $0.kind == .highPass }, open = others.filter { $0.kind == .lowPass }
        if !lowered.isEmpty {
            text += " Also lowered: " + lowered.map {
                "\($0.driver), from \(Self.text($0.fromHz)) to \($0.toHz.map(Self.text) ?? "none")"
            }.joined(separator: "; ") + "."
        }
        if !open.isEmpty {
            text += " Also without a low-pass: " + open.map { "\($0.driver), \(Self.text($0.fromHz)) now" }
                .joined(separator: "; ") + "."
        }
        return text
    }

    private var own: String {
        let from = Self.text(fromHz)
        switch kind {
        case .highPass: break
        case .lowPass:
            return "\(driver) has a low-pass at \(from) now and would play without one, so it would also get the high frequencies"
                + " meant for another driver. That can sound harsh and can strain the driver."
        case .crossover(let old, let new):
            return "\(driver) plays through a crossover on \(old) now. That crossover, with its driver settings, does not move to"
                + " \(new): every output there would get the full range, which can damage a tweeter. Go on only when the"
                + " speakers on \(new) do not need it."
        }
        guard let toHz else {
            return "\(driver) is protected by a high-pass at \(from) now and would play without one. A tweeter can be damaged"
                + " by low frequencies."
        }
        return "The high-pass of \(driver) would go from \(from) to \(Self.text(toHz)), more than an octave lower. A tweeter"
            + " can be damaged by low frequencies."
    }

    static func text(_ hz: Double) -> String { "\(Int(hz.rounded()).formatted(.number.grouping(.never))) Hz" }
}

/// What a tweeter output is compared with. It outlasts a change of the way's role or its removal, so neither resets it.
struct HighPassReference: Equatable, Sendable {
    /// The highest corner since the user last confirmed: several small steps cannot do what one large step may not.
    var peakHz: Double
    /// The corner the last change left, nil for none. Another one means something else (a switch, a restore) set it since.
    var lastHz: Double?
    /// The peak that went with each corner, for an undo or redo back to it.
    var peaks: [Double: Double] = [:]
}

/// The part of a reference that outlasts a relaunch (G106). `peaks` serves an undo of this run of the app only; without it
/// a step back is compared with the higher corner, so it asks rather more often.
struct StoredHighPassReference: Codable, Equatable, Sendable {
    var output: PhysicalOutputEndpoint
    var peakHz: Double
    var lastHz: Double?

    static func stored(_ references: HighPassReferences) -> [StoredHighPassReference] {
        references.map { StoredHighPassReference(output: $0.key, peakHz: $0.value.peakHz, lastHz: $0.value.lastHz) }
            .sorted { ($0.output.deviceUID, $0.output.channelIndex) < ($1.output.deviceUID, $1.output.channelIndex) }
    }

    /// Values a damaged file could hold are left out: they would make every later step ask, or none.
    static func references(_ stored: [StoredHighPassReference]) -> HighPassReferences {
        var result: HighPassReferences = [:]
        for one in stored where one.peakHz.isFinite && one.peakHz > 0 {
            result[one.output] = HighPassReference(peakHz: one.peakHz, lastHz: one.lastHz)
        }
        return result
    }
}

typealias HighPassReferences = [PhysicalOutputEndpoint: HighPassReference]

enum HighPassLoweringCheck {
    private struct Driver {
        var name: String
        var hz: Double?
        var isTweeter: Bool
        var way: UUID
        var lowPassHz: Double?
        /// A subwoofer without its low-pass is the bass switch's matter: its lane is low-passed there.
        var isSubwoofer: Bool
    }

    private static func drivers(_ routing: SpeakerRoutingConfiguration?) -> [PhysicalOutputEndpoint: Driver] {
        guard let routing, routing.enabled else { return [:] }
        let inferred = routing.inferredRoles()
        return SpeakerSetupPlanner.owners(routing).mapValues { speaker, way in
            Driver(name: SpeakerSetupPlanner.driverName(speaker, way), hz: way.effectiveHighPassHz,
                   isTweeter: (way.role ?? inferred[way.id]) == .tweeter, way: way.id, lowPassHz: way.lowPass?.cornerHz,
                   isSubwoofer: speaker.source.kind == .sub || (way.role ?? inferred[way.id]) == .subwoofer)
        }
    }

    /// The corner a change of this output is compared with, or nil when it was no tweeter before.
    private static func peak(_ driver: Driver?, _ reference: HighPassReference?) -> Double? {
        let own = driver?.isTweeter == true ? driver?.hz : nil
        guard let reference, reference.lastHz == driver?.hz else { return own }
        return max(reference.peakHz, own ?? 0)
    }

    /// The outputs `new` lowers by more than an octave, each with the corner it is compared with: one that was a tweeter
    /// before, or becomes one again. An output nothing feeds afterwards is not judged. With the routing off the outputs
    /// play the full range, so every tweeter counts.
    private static func asked(
        _ before: [PhysicalOutputEndpoint: Driver], _ after: [PhysicalOutputEndpoint: Driver],
        _ new: SpeakerRoutingConfiguration?, _ references: HighPassReferences
    ) -> [PhysicalOutputEndpoint: Double] {
        let on = new?.enabled == true, fed = Set(on ? new?.matrix.map(\.output) ?? [] : [])
        var asked: [PhysicalOutputEndpoint: Double] = [:]
        for output in Set(before.keys).union(references.keys) {
            let was = before[output], owner = after[output]
            guard let from = peak(was, references[output]), was?.isTweeter == true || owner?.isTweeter == true,
                  owner != nil || !on || fed.contains(output), (owner?.hz ?? 0) < from / 2 else { continue }
            asked[output] = from
        }
        return asked
    }

    /// G113: the drivers that are no tweeter and no subwoofer and would play on without their low-pass, wherever their way
    /// goes. An output that a high-passed driver takes over is not judged: that one is no woofer.
    private static func withoutLowPass(
        _ before: [PhysicalOutputEndpoint: Driver], _ after: [PhysicalOutputEndpoint: Driver],
        _ new: SpeakerRoutingConfiguration?
    ) -> [HighPassLowering] {
        let on = new?.enabled == true, fed = Set(on ? new?.matrix.map(\.output) ?? [] : [])
        return before.sorted { ($0.key.deviceUID, $0.key.channelIndex) < ($1.key.deviceUID, $1.key.channelIndex) }
            .compactMap { output, was in
                guard let from = was.lowPassHz, !was.isTweeter, !was.isSubwoofer else { return nil }
                let same = after.values.first { $0.way == was.way }, owner = after[output]
                let losesOwn = same.map { $0.lowPassHz == nil } ?? false
                let opensOutput = owner.map { $0.way != was.way && $0.lowPassHz == nil && $0.hz == nil }
                    ?? (!on || fed.contains(output))
                guard losesOwn || opensOutput else { return nil }
                return HighPassLowering(kind: .lowPass, driver: was.name, fromHz: from)
            }
    }

    /// The tweeter that goes down furthest, with the others and the drivers that lose their low-pass, or nil.
    static func lowered(
        from old: SpeakerRoutingConfiguration?, to new: SpeakerRoutingConfiguration?, references: HighPassReferences
    ) -> HighPassLowering? {
        let before = drivers(old), after = drivers(new)
        var found: [(ratio: Double, lowering: HighPassLowering)] = []
        for (output, from) in asked(before, after, new, references)
            .sorted(by: { ($0.key.deviceUID, $0.key.channelIndex) < ($1.key.deviceUID, $1.key.channelIndex) }) {
            let was = before[output], owner = after[output], to = owner?.hz
            let ratio = to.map { from / $0 } ?? .infinity
            let name = was?.isTweeter == true ? was?.name : owner?.name
            found.append((ratio, HighPassLowering(driver: name ?? "The tweeter", fromHz: from, toHz: to)))
        }
        var open = withoutLowPass(before, after, new)
        guard let worst = found.indices.max(by: { found[$0].ratio < found[$1].ratio }) else {
            guard !open.isEmpty else { return nil }
            var result = open.removeFirst()
            result.others = open.filter { $0 != result }
            return result
        }
        var result = found.remove(at: worst).lowering
        result.others = found.map(\.lowering).filter { $0 != result } + open
        return result
    }

    /// The references after `new` was applied. A confirmed change starts afresh for exactly the tweeters the question
    /// named; an undo or redo takes the peak its corner had, so it is no confirmation.
    static func updated(
        _ references: HighPassReferences, from old: SpeakerRoutingConfiguration?, to new: SpeakerRoutingConfiguration?,
        consent: HighPassConsent
    ) -> HighPassReferences {
        let before = drivers(old), after = drivers(new)
        let confirmed = consent == .confirmed ? asked(before, after, new, references) : [:]
        var result: HighPassReferences = [:]
        for output in Set(before.keys).union(after.keys).union(references.keys) {
            let owner = after[output], own = owner?.isTweeter == true ? owner?.hz : nil
            let earlier = peak(before[output], references[output])
            var peaks = references[output]?.peaks ?? [:]
            if let earlier, let was = before[output]?.hz { peaks[was] = earlier }
            var next = [earlier, own].compactMap { $0 }.max()
            switch consent {
            case .ask: break
            case .confirmed: if confirmed[output] != nil { next = own }
            case .goingBack: if let hz = owner?.hz, let had = peaks[hz] { next = had }
            }
            guard let next else { continue }
            if let hz = owner?.hz { peaks[hz] = next }
            result[output] = HighPassReference(peakHz: next, lastHz: owner?.hz, peaks: peaks)
        }
        return result
    }
}

/// Whether a routing change may lower a tweeter's high-pass by more than an octave.
enum HighPassConsent: Equatable, Sendable {
    /// Refused until the user confirms.
    case ask
    case confirmed
    /// An undo, redo, Cancel or rollback: back to a setup that was in use.
    case goingBack
}
