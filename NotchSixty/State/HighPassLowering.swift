import Foundation

// E39 S6f (G87, owner 23 Dec 2026): a tweeter's high-pass that goes down by more than an octave is not applied until the
// user confirms it, with the driver and both corners named. There is no fixed limit. The routing editor asks; every other
// caller that changes a routing is refused with the same sentence. Undo, redo, Cancel and rollbacks go back to a setup that
// was in use, so they are never asked. Launch, a system switch (a click, a shortcut or the control API), a snapshot and a
// backup restore load a stored system through `applySystemEngineState` and are not asked either.

/// One tweeter whose high-pass would go down by more than an octave.
struct HighPassLowering: Equatable, Sendable {
    var driver: String
    var fromHz: Double
    /// nil: it would have no high-pass at all.
    var toHz: Double?
    /// The other tweeters the same change lowers by more than an octave: one answer covers them all, so all are named.
    var others: [HighPassLowering] = []

    /// A tweeter would play with no high-pass at all. Only the routing editor lets the user confirm that.
    var removesHighPass: Bool { toHz == nil || others.contains { $0.toHz == nil } }

    var message: String {
        others.isEmpty ? own : own + " Also lowered: " + others.map {
            "\($0.driver), from \(Self.text($0.fromHz)) to \($0.toHz.map(Self.text) ?? "none")"
        }.joined(separator: "; ") + "."
    }

    private var own: String {
        let from = Self.text(fromHz)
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

typealias HighPassReferences = [PhysicalOutputEndpoint: HighPassReference]

enum HighPassLoweringCheck {
    private struct Driver {
        var name: String
        var hz: Double?
        var isTweeter: Bool
    }

    private static func drivers(_ routing: SpeakerRoutingConfiguration?) -> [PhysicalOutputEndpoint: Driver] {
        guard let routing, routing.enabled else { return [:] }
        let inferred = routing.inferredRoles()
        return SpeakerSetupPlanner.owners(routing).mapValues { speaker, way in
            Driver(name: SpeakerSetupPlanner.driverName(speaker, way), hz: way.effectiveHighPassHz,
                   isTweeter: (way.role ?? inferred[way.id]) == .tweeter)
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

    /// The tweeter that goes down furthest, with the others, or nil.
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
        guard let worst = found.indices.max(by: { found[$0].ratio < found[$1].ratio }) else { return nil }
        var result = found.remove(at: worst).lowering
        result.others = found.map(\.lowering).filter { $0 != result }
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
