import Foundation

// E39 S6f (G87, owner 23 Dec 2026): a tweeter's high-pass that goes down by more than an octave is not applied until the
// user confirms it, with the driver and both corners named. There is no fixed limit. The routing editor asks; every other
// caller that changes a routing is refused with the same sentence. Undo, redo, Cancel and rollbacks go back to a setup that
// was in use, so they are never asked. Launch, a system switch (a click, a shortcut or the control API), a snapshot and a
// backup restore load a stored system through `applySystemEngineState` and are not asked either.
//
// S6i: the same question covers a woofer or midrange that would lose its low-pass (G113) or get one more than an octave
// higher (G116, owner 24 Dec 2026), and Full setup's move to another device that leaves an active crossover behind (G114,
// owner 24 Dec 2026).

/// One driver whose filter a change takes away or lowers, as the question the user answers.
struct HighPassLowering: Codable, Equatable, Sendable {
    enum Kind: Codable, Equatable, Sendable {
        /// A tweeter's high-pass would go down by more than an octave.
        case highPass
        /// A woofer's or midrange's low-pass would go up by more than an octave, to `toHz`, or away (nil).
        case lowPass
        /// The speakers would move from one device to another, where the crossover does not go with them.
        case crossover(from: String, to: String)
        /// G140: a device whose crossover was left behind earlier is used again, full range where a tweeter was.
        case earlierCrossover

        var isCrossover: Bool {
            switch self {
            case .crossover, .earlierCrossover: true
            case .highPass, .lowPass: false
            }
        }
    }

    var kind = Kind.highPass
    var driver: String
    var fromHz: Double
    /// nil: it would have no such filter at all.
    var toHz: Double?
    /// The devices a crossover does not follow to: two of one model have one name, and an answer is for one of them only.
    var toUIDs: [String]?
    /// The other drivers the same change touches: one answer covers them all, so all are named.
    var others: [HighPassLowering] = []

    /// A driver would lose a filter altogether. Only the routing editor lets the user confirm that.
    var removesFilter: Bool {
        if kind.isCrossover { return false }
        return toHz == nil || others.contains { $0.toHz == nil }
    }

    var title: String {
        switch kind {
        case .highPass: "Lower the tweeter's high-pass?"
        case .lowPass: toHz == nil ? "Remove the low-pass?" : "Raise the low-pass?"
        case .crossover, .earlierCrossover: "Play without the crossover?"
        }
    }

    var confirmTitle: String {
        switch kind {
        case .highPass: "Lower it"
        case .lowPass: toHz == nil ? "Remove it" : "Raise it"
        case .crossover, .earlierCrossover: "Play without it"
        }
    }

    /// What a caller that cannot ask adds to the message.
    var refusal: String {
        if kind.isCrossover { return message + " Nothing was changed." }
        return message + " It was not changed: confirm it in the routing editor on the Speakers & Room page."
    }

    var message: String {
        var text = own
        let lowered = others.filter { $0.kind == .highPass }, open = others.filter { $0.kind == .lowPass && $0.toHz == nil }
        if !lowered.isEmpty {
            text += " Also lowered: " + lowered.map {
                "\($0.driver), from \(Self.text($0.fromHz)) to \($0.toHz.map(Self.text) ?? "none")"
            }.joined(separator: "; ") + "."
        }
        if !open.isEmpty {
            text += " Also without a low-pass: " + open.map { "\($0.driver), \(Self.text($0.fromHz)) now" }
                .joined(separator: "; ") + "."
        }
        let raised = others.filter { $0.kind == .lowPass }.compactMap { one in
            one.toHz.map { "\(one.driver), from \(Self.text(one.fromHz)) to \(Self.text($0))" }
        }
        if !raised.isEmpty { text += " Also with a higher low-pass: " + raised.joined(separator: "; ") + "." }
        return text
    }

    private var own: String {
        let from = Self.text(fromHz)
        switch kind {
        case .highPass: break
        case .lowPass:
            if let toHz {
                return "The low-pass of \(driver) would go from \(from) to \(Self.text(toHz)), more than an octave higher, so"
                    + " it would also get high frequencies meant for another driver. That can sound harsh and can strain the"
                    + " driver."
            }
            return "\(driver) has a low-pass at \(from) now and would play without one, so it would also get the high frequencies"
                + " meant for another driver. That can sound harsh and can strain the driver."
        case .crossover(let old, let new):
            return "\(driver) plays through a crossover on \(old) now. That crossover, with its driver settings, does not move to"
                + " \(new): every output there would get the full range, which can damage a tweeter. Go on only when the"
                + " speakers on \(new) do not need it."
        case .earlierCrossover:
            return "A tweeter played through a high-pass at \(from) on \(driver) before. That crossover is not in this setup:"
                + " it would get the full range there, which can damage a tweeter. Go on only when no tweeter is connected there."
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

/// What one filter corner of an output is compared with. It outlasts a change of the way's role or its removal, so neither
/// resets it.
struct CornerReference: Equatable, Sendable {
    /// The corner furthest on the safe side since the user last confirmed: several small steps cannot do what one large step
    /// may not. nil once a confirmed change took the filter away.
    var safestHz: Double?
    /// The corner the last change left, nil for none. Another one means something else (a switch, a restore) set it since.
    var lastHz: Double?
    /// The safest corner that went with each corner, for an undo or redo back to it.
    var history: [Double: Double] = [:]
}

struct HighPassReference: Equatable, Sendable {
    /// A tweeter's high-pass; the safe side is up.
    var highPass = CornerReference()
    /// G116: a woofer's or midrange's low-pass; the safe side is down.
    var lowPass = CornerReference()
}

/// The part of a reference that outlasts a relaunch (G106). `history` serves an undo of this run of the app only; without
/// it a step back is compared with the safer corner, so it asks rather more often.
struct StoredHighPassReference: Codable, Equatable, Sendable {
    var output: PhysicalOutputEndpoint
    var peakHz: Double?
    var lastHz: Double?
    /// G116: the same for the low-pass, with the lowest corner.
    var lowPassHz: Double?
    var lastLowPassHz: Double?

    /// Only what the routing stored with it does not say itself: a corner that is as safe as it ever was is left out, so a
    /// file changes only when there is something to remember.
    static func stored(_ references: HighPassReferences, with routing: SpeakerRoutingConfiguration?) -> [StoredHighPassReference] {
        let own = HighPassLoweringCheck.ownCorners(routing)
        func toKeep(_ corner: CornerReference, _ own: Double?) -> Double? {
            corner.safestHz == own && corner.lastHz == own ? nil : corner.safestHz
        }
        return references.compactMap { output, one in
            let high = toKeep(one.highPass, own[output]?.highPass), low = toKeep(one.lowPass, own[output]?.lowPass)
            guard high != nil || low != nil else { return nil }
            return StoredHighPassReference(
                output: output, peakHz: high, lastHz: high == nil ? nil : one.highPass.lastHz,
                lowPassHz: low, lastLowPassHz: low == nil ? nil : one.lowPass.lastHz)
        }
        .sorted { ($0.output.deviceUID, $0.output.channelIndex) < ($1.output.deviceUID, $1.output.channelIndex) }
    }

    /// Values a damaged file could hold are left out: they would make every later step ask, or none. No filter corner is
    /// anywhere near 1 MHz.
    static func references(_ stored: [StoredHighPassReference]) -> HighPassReferences {
        func corner(_ hz: Double?, _ last: Double?) -> CornerReference {
            guard let hz, hz.isFinite, hz > 0, hz <= 1_000_000 else { return CornerReference() }
            return CornerReference(safestHz: hz, lastHz: last)
        }
        var result: HighPassReferences = [:]
        for one in stored {
            let reference = HighPassReference(
                highPass: corner(one.peakHz, one.lastHz), lowPass: corner(one.lowPassHz, one.lastLowPassHz))
            if reference != HighPassReference() { result[one.output] = reference }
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
        /// A woofer, a midrange or a full-range way: the drivers whose low-pass counts.
        var countsLowPass: Bool { !isTweeter && !isSubwoofer }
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

    /// The corners that count without any reference: a tweeter's high-pass, a woofer's or midrange's low-pass.
    static func ownCorners(_ routing: SpeakerRoutingConfiguration?) -> [PhysicalOutputEndpoint: (highPass: Double?, lowPass: Double?)] {
        drivers(routing).mapValues { ($0.isTweeter ? $0.hz : nil, $0.countsLowPass ? $0.lowPassHz : nil) }
    }

    /// The corner a change of this output is compared with, or nil when it was no tweeter before.
    private static func peak(_ driver: Driver?, _ reference: HighPassReference?) -> Double? {
        let own = driver?.isTweeter == true ? driver?.hz : nil
        guard let reference = reference?.highPass, reference.lastHz == driver?.hz else { return own }
        return [reference.safestHz, own].compactMap { $0 }.max()
    }

    /// The same for the low-pass, or nil when it was no woofer or midrange with one before.
    private static func floor(_ driver: Driver?, _ reference: HighPassReference?) -> Double? {
        let own = driver?.countsLowPass == true ? driver?.lowPassHz : nil
        guard let reference = reference?.lowPass, reference.lastHz == driver?.lowPassHz else { return own }
        return [reference.safestHz, own].compactMap { $0 }.min()
    }

    /// The outputs `new` lowers by more than an octave, each with the corner it is compared with: one that was a tweeter
    /// before, or becomes one again. The tweeter is followed to another output. An output nothing feeds afterwards is not
    /// judged. With the routing off the outputs play the full range, so every tweeter counts.
    private static func asked(
        _ before: [PhysicalOutputEndpoint: Driver], _ after: [PhysicalOutputEndpoint: Driver],
        _ new: SpeakerRoutingConfiguration?, _ references: HighPassReferences
    ) -> [PhysicalOutputEndpoint: (name: String, from: Double, to: Double?)] {
        let on = new?.enabled == true, fed = Set(on ? new?.matrix.map(\.output) ?? [] : [])
        var asked: [PhysicalOutputEndpoint: (name: String, from: Double, to: Double?)] = [:]
        for output in Set(before.keys).union(references.keys) {
            let was = before[output], owner = after[output]
            guard let from = peak(was, references[output]) else { continue }
            let moved = was.flatMap { was in after.first { $0.key != output && $0.value.way == was.way }?.value }
            var now: [Double] = []
            if was?.isTweeter == true || owner?.isTweeter == true, owner != nil || !on || fed.contains(output) {
                now.append(owner?.hz ?? 0)
            }
            if let moved, was?.isTweeter == true || moved.isTweeter { now.append(moved.hz ?? 0) }
            guard let to = now.min(), to < from / 2 else { continue }
            let name = was?.isTweeter == true ? was?.name : (owner ?? moved)?.name
            asked[output] = (name ?? "The tweeter", from, to > 0 ? to : nil)
        }
        return asked
    }

    /// G113: the drivers that are no tweeter and no subwoofer and would play on without their low-pass, wherever their way
    /// goes. An output that a high-passed driver takes over is not judged: that one is no woofer. A low-pass that was taken
    /// away while the way had another role counts when the way is a woofer or midrange again.
    private static func withoutLowPass(
        _ before: [PhysicalOutputEndpoint: Driver], _ after: [PhysicalOutputEndpoint: Driver],
        _ new: SpeakerRoutingConfiguration?, _ references: HighPassReferences
    ) -> [(output: PhysicalOutputEndpoint, lowering: HighPassLowering)] {
        let on = new?.enabled == true, fed = Set(on ? new?.matrix.map(\.output) ?? [] : [])
        return before.sorted { ($0.key.deviceUID, $0.key.channelIndex) < ($1.key.deviceUID, $1.key.channelIndex) }
            .compactMap { output, was in
                let same = after.values.first { $0.way == was.way }, owner = after[output]
                if !was.countsLowPass, let from = floor(was, references[output]), let same, same.countsLowPass,
                   same.lowPassHz == nil {
                    return (output, HighPassLowering(kind: .lowPass, driver: same.name, fromHz: from))
                }
                guard let from = was.lowPassHz, was.countsLowPass else { return nil }
                let losesOwn = same.map { $0.lowPassHz == nil } ?? false
                let opensOutput = owner.map {
                    $0.way != was.way && $0.lowPassHz == nil && !keepsOutOfTheRange(of: was, $0)
                }
                    ?? (!on || fed.contains(output))
                guard losesOwn || opensOutput else { return nil }
                return (output, HighPassLowering(kind: .lowPass, driver: was.name, fromHz: from))
            }
    }

    /// Whether the driver on an output is another kind now, so its earlier low-pass says nothing about it: a tweeter, or a
    /// way high-passed near or above that low-pass where a woofer was. One high-passed more than an octave below it (a
    /// subsonic filter) plays the woofer's range and is asked like the woofer (G142).
    private static func isAnotherKind(_ was: Driver?, _ owner: Driver) -> Bool {
        guard let was, was.way != owner.way else { return false }
        return owner.isTweeter || was.hz == nil && keepsOutOfTheRange(of: was, owner)
    }

    /// G142: whether a way's high-pass keeps it out of the range a woofer played.
    private static func keepsOutOfTheRange(of was: Driver, _ owner: Driver) -> Bool {
        guard let highPass = owner.hz else { return false }
        return was.lowPassHz.map { highPass >= $0 / 2 } ?? true
    }

    /// G116: the outputs whose driver, a woofer or midrange before or again now, gets a low-pass more than an octave above
    /// the corner it is compared with. It is followed to another output. One that loses its low-pass is in `withoutLowPass`.
    private static func raised(
        _ before: [PhysicalOutputEndpoint: Driver], _ after: [PhysicalOutputEndpoint: Driver], _ references: HighPassReferences
    ) -> [PhysicalOutputEndpoint: (name: String, from: Double, to: Double)] {
        var raised: [PhysicalOutputEndpoint: (name: String, from: Double, to: Double)] = [:]
        for output in Set(before.keys).union(references.keys) {
            let was = before[output], owner = after[output]
            guard let from = floor(was, references[output]) else { continue }
            var now: [Double?] = []
            if was?.countsLowPass == true, let way = was?.way { now.append(after.values.first { $0.way == way }?.lowPassHz) }
            if let owner, owner.countsLowPass, !isAnotherKind(was, owner) { now.append(owner.lowPassHz) }
            guard let to = now.compactMap({ $0 }).max(), to > from * 2 else { continue }
            raised[output] = ((was?.countsLowPass == true ? was?.name : owner?.name) ?? "The driver", from, to)
        }
        return raised
    }

    /// G140: the outputs of `devices` that had a tweeter once (their reference remembers the corner) and that `routing`
    /// would feed without any high-pass. Without a routing a device plays on its first two outputs.
    static func leftBehind(
        on devices: [String], playing routing: SpeakerRoutingConfiguration?, references: HighPassReferences,
        names: [String: String]
    ) -> HighPassLowering? {
        let on = routing?.enabled == true
        let after = drivers(routing), matrix = on ? routing?.matrix.map(\.output) ?? [] : []
        var found: [(output: PhysicalOutputEndpoint, hz: Double)] = []
        for uid in devices {
            let fed = on ? Set(after.keys).union(matrix).filter { $0.deviceUID == uid }
                : Set((0..<2).map { PhysicalOutputEndpoint(deviceUID: uid, channelIndex: $0) })
            for output in fed where after[output]?.hz == nil {
                if let hz = references[output]?.highPass.safestHz { found.append((output, hz)) }
            }
        }
        found.sort { ($0.output.deviceUID, $0.output.channelIndex) < ($1.output.deviceUID, $1.output.channelIndex) }
        guard let highest = found.map(\.hz).max() else { return nil }
        let outputs = found.map { "output \($0.output.channelIndex + 1) of \(names[$0.output.deviceUID] ?? "the other device")" }
        return HighPassLowering(
            kind: .earlierCrossover, driver: outputs.joined(separator: " and "), fromHz: highest,
            toUIDs: Set(found.map(\.output.deviceUID)).sorted())
    }

    /// The tweeter that goes down furthest, with the others and the drivers that lose their low-pass or get a much higher
    /// one, or nil.
    static func lowered(
        from old: SpeakerRoutingConfiguration?, to new: SpeakerRoutingConfiguration?, references: HighPassReferences
    ) -> HighPassLowering? {
        let before = drivers(old), after = drivers(new)
        var found: [(ratio: Double, lowering: HighPassLowering)] = []
        for (_, one) in asked(before, after, new, references)
            .sorted(by: { ($0.key.deviceUID, $0.key.channelIndex) < ($1.key.deviceUID, $1.key.channelIndex) }) {
            let ratio = one.to.map { one.from / $0 } ?? .infinity
            found.append((ratio, HighPassLowering(driver: one.name, fromHz: one.from, toHz: one.to)))
        }
        let without = withoutLowPass(before, after, new, references), opened = Set(without.map(\.output))
        let higher = raised(before, after, references).filter { !opened.contains($0.key) }
            .sorted { ($0.key.deviceUID, $0.key.channelIndex) < ($1.key.deviceUID, $1.key.channelIndex) }
        var open = without.map(\.lowering) + higher.map {
            HighPassLowering(kind: .lowPass, driver: $0.value.name, fromHz: $0.value.from, toHz: $0.value.to)
        }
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
        let confirms = consent == .confirmed
        let lowered = confirms ? Set(asked(before, after, new, references).keys) : []
        let raised = confirms ? Set(raised(before, after, references).keys) : []
        let opened = confirms ? Set(withoutLowPass(before, after, new, references).map(\.output)) : []
        var result: HighPassReferences = [:]
        for output in Set(before.keys).union(after.keys).union(references.keys) {
            let was = before[output], owner = after[output], reference = references[output]
            var next = HighPassReference()
            // Both references go along with a way that moves to another output.
            let old = owner.flatMap { way in before.first { $0.key != output && $0.value.way == way.way } }
            let broughtPeak = old.flatMap { peak($0.value, references[$0.key]) }
            next.highPass = moved(
                reference?.highPass, was: was?.hz, earlier: [peak(was, reference), broughtPeak].compactMap { $0 }.max(),
                now: owner?.hz, own: owner?.isTweeter == true ? owner?.hz : nil,
                confirmed: [output, old?.key].compactMap { $0 }.contains { lowered.contains($0) }, consent) { max($0, $1) }

            let brought = old.flatMap { floor($0.value, references[$0.key]) }
            let stays = owner.map { !isAnotherKind(was, $0) } ?? true
            let here = stays ? floor(was, reference) : nil
            let isConfirmed = [output, old?.key].compactMap { $0 }.contains { raised.contains($0) || opened.contains($0) }
            next.lowPass = moved(
                reference?.lowPass, was: was?.lowPassHz, earlier: [here, brought].compactMap { $0 }.min(), now: owner?.lowPassHz,
                own: owner?.countsLowPass == true ? owner?.lowPassHz : nil, confirmed: isConfirmed, consent) { min($0, $1) }
            if next != HighPassReference() { result[output] = next }
        }
        return result
    }

    private static func moved(
        _ reference: CornerReference?, was: Double?, earlier: Double?, now: Double?, own: Double?, confirmed: Bool,
        _ consent: HighPassConsent, safer: (Double, Double) -> Double
    ) -> CornerReference {
        var history = reference?.history ?? [:]
        if let earlier, let was { history[was] = earlier }
        var next = earlier.map { earlier in own.map { safer(earlier, $0) } ?? earlier } ?? own
        switch consent {
        case .ask: break
        case .confirmed: if confirmed { next = own }
        case .goingBack: if let now, let had = history[now] { next = had }
        }
        guard let next else { return CornerReference(history: history) }
        if let now { history[now] = next }
        return CornerReference(safestHz: next, lastHz: now, history: history)
    }
}

/// Whether a routing change may lower a tweeter's high-pass, or raise a woofer's or midrange's low-pass, by more than an octave.
enum HighPassConsent: Equatable, Sendable {
    /// Refused until the user confirms.
    case ask
    case confirmed
    /// An undo, redo, Cancel or rollback: back to a setup that was in use.
    case goingBack
}
