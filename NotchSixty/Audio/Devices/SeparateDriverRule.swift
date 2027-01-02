import Foundation

// E36 S13 (design note 12): which outputs may only be played through the virtual audio driver.
//
// Capture (the process tap) mutes other apps only while this app's tap is being read, so when the app is not running
// macOS plays full-range audio straight to its default output. Full-range speakers, with or without a subwoofer, take
// that; a separately wired driver does not. The rule is by driver type, not by `crossoverDeviceUIDs` (which also counts
// a full-range main high-passed for a subwoofer). Control plane only: nothing here runs on an audio callback.

/// Why an output is refused. It changes only what the user is told; `separate` wins where an output has both.
enum SeparateDriverKind: Int, Comparable {
    /// Only drivers with no type, or a full range one only guessed, that the app cannot tell are full range.
    case unconfirmed
    /// The same, on a way of a split or copied speaker: it cannot be confirmed where it is.
    case unconfirmedSplit
    /// A driver named tweeter, midrange or woofer, or a Bi-Amp or Tri-Amp band.
    case separate

    static func < (first: Self, second: Self) -> Bool { first.rawValue < second.rawValue }
}

extension ActiveSpeakerFailsafe {
    /// The devices of an enabled speaker routing that carry a separate driver: split speakers, single ways named tweeter,
    /// midrange or woofer, and unnamed or only inferred drivers the app cannot tell are full range.
    static func separateDriverUIDs(_ configuration: SpeakerRoutingConfiguration) -> Set<String> {
        Set(separateDriverKinds(configuration).keys)
    }

    /// The one rule: the same devices, each with why.
    static func separateDriverKinds(_ configuration: SpeakerRoutingConfiguration) -> [String: SeparateDriverKind] {
        guard configuration.enabled else { return [:] }
        let handsOffToSubwoofer = configuration.speakers.contains { speaker in
            speaker.ways.contains { way in
                isSubwoofer(way, of: speaker)
                    && way.lowPass.map { $0.cornerHz <= BassManagementConfiguration.frequencyRange.upperBound } == true
            }
        }
        var kinds: [String: SeparateDriverKind] = [:]
        for speaker in configuration.speakers {
            let others = speaker.ways.filter { !isSubwoofer($0, of: speaker) }
            // One old bus sent to two outputs converts to identical ways: copies of one band, not a split speaker.
            let oneBand = others.dropFirst().allSatisfy { hasSameBand($0, others[0]) }
            for way in others {
                var fullRange: Bool
                switch way.role {
                case .fullRange where way.roleInferred != true:
                    fullRange = true
                case .fullRange:
                    fullRange = oneBand && (isUnfiltered(way) || (handsOffToSubwoofer && isSubwooferHighPass(way)))
                case nil:
                    fullRange = others.count == 1 && isUnfiltered(way)
                case .tweeter, .midrange, .woofer, .subwoofer:
                    fullRange = false
                }
                // E36 S14 (G92): a lone old Low, Mid or High output rebuilt as a speaker is not full range until named.
                if way.rebuiltFromOutput != nil, way.roleInferred == true { fullRange = false }
                guard !fullRange else { continue }
                let unnamed: SeparateDriverKind = others.count == 1 ? .unconfirmed : .unconfirmedSplit
                let kind = way.role == nil || way.role == .fullRange ? unnamed : .separate
                kinds[way.endpoint.deviceUID] = max(kind, kinds[way.endpoint.deviceUID] ?? kind)
            }
        }
        return kinds
    }

    /// The devices of the old stereo routing that carry a Bi-Amp or Tri-Amp band.
    static func separateDriverUIDs(
        legacy: MultiOutputRoutingConfiguration, mode: SpeakerCrossoverMode?
    ) -> Set<String> {
        guard legacy.enabled else { return [] }
        return Set(legacy.routes.filter { route in
            guard route.enabled else { return false }
            switch route.bus {
            case .leftLow, .rightLow, .leftMid, .rightMid, .leftHigh, .rightHigh: return mode != .mainsSub
            case .leftFullRange, .rightFullRange, .subMono: return false
            }
        }.map(\.destination.deviceUID))
    }

    /// The speaker's only way apart from a subwoofer, nil when it is split or is a subwoofer. Only such a way can be
    /// taken for a full-range speaker on one press.
    static func onlyMainWay(of speaker: RoutedSpeaker) -> RoutedWay? {
        let others = speaker.ways.filter { !isSubwoofer($0, of: speaker) }
        return others.count == 1 ? others.first : nil
    }

    private static func isSubwoofer(_ way: RoutedWay, of speaker: RoutedSpeaker) -> Bool {
        way.role == .subwoofer || (way.role == nil && speaker.source.kind == .sub)
    }

    private static func isCrossoverSection(_ section: RoutingEQSection) -> Bool { section.type == 3 || section.type == 4 }

    private static func isUnfiltered(_ way: RoutedWay) -> Bool {
        way.highPass == nil && way.lowPass == nil && way.importedFIR == nil && !way.eq.contains(where: isCrossoverSection)
    }

    /// Filtered only by a high-pass low enough to be a hand-over to a subwoofer.
    private static func isSubwooferHighPass(_ way: RoutedWay) -> Bool {
        guard way.lowPass == nil, way.importedFIR == nil, !way.eq.contains(where: { $0.type == 3 }),
              let corner = way.effectiveHighPassHz else { return false }
        return corner <= BassManagementConfiguration.frequencyRange.upperBound
    }

    private static func hasSameBand(_ first: RoutedWay, _ second: RoutedWay) -> Bool {
        first.role == second.role && first.highPass == second.highPass && first.lowPass == second.lowPass
            && first.importedFIR == second.importedFIR
            && first.eq.filter(isCrossoverSection) == second.eq.filter(isCrossoverSection)
    }
}

extension ActiveSpeakerFailsafe {
    /// `found` plus each aggregate or virtual output that may feed them: while separate drivers exist it is never given
    /// the Mac's sound and is kept silent like their own DAC. The driver's device is not one of them. An aggregate
    /// whose members can all be read and include neither such a DAC nor another virtual output is left out (E36 G89).
    static func includingOpaqueOutputs(
        _ found: Set<String>, outputs: [AudioOutputDevice], members: (String) -> [String] = { _ in [] }
    ) -> Set<String> {
        guard !found.isEmpty else { return found }
        let opaque = Set(outputs.filter {
            ($0.transport == .aggregate || $0.transport == .virtual) && $0.uid != N60_VD_DEVICE_UID
        }.map(\.uid))
        return found.union(outputs.filter { output in
            guard opaque.contains(output.uid) else { return false }
            guard output.transport == .aggregate else { return true }
            let inside = members(output.uid)
            return inside.isEmpty || inside.contains { found.contains($0) || opaque.contains($0) }
        }.map(\.uid))
    }
}

/// E36 S14 (G89): reads what each aggregate output consists of, and reports when one is edited, so an aggregate that
/// gains a separate driver's DAC while it is the Mac's output is silenced. Control plane only.
@MainActor
final class SeparateDriverAggregates {
    var read: @Sendable (String) -> [String] = AggregateOutputMembers.uids(ofOutput:)
    var changed: () -> Void = {}
    private let watcher: AggregateMembersWatcher
    private var known: [String: [String]] = [:]

    init(watcher: AggregateMembersWatcher = AggregateMembersWatcher()) { self.watcher = watcher }

    func adding(to found: Set<String>, outputs: [AudioOutputDevice]) -> Set<String> {
        guard !found.isEmpty else { return found }
        let aggregates = Set(outputs.filter { $0.transport == .aggregate }.map(\.uid))
        // Followed again each time: one deleted and made again under the same UID needs a new listener.
        watcher.follow(aggregates, read: read) { [weak self] members in
            guard let self, members != known else { return }
            known = members
            changed()
        }
        return ActiveSpeakerFailsafe.includingOpaqueOutputs(found, outputs: outputs, members: read)
    }
}

/// E36 S13: playback is refused on the capture path because an output carries a separate driver. No saved crossover is
/// changed; the user turns the driver on.
struct SeparateDriversNeedDriverError: LocalizedError, CrossoverStartRefusal, Equatable {
    var outputName: String
    var driverInstalled: Bool
    /// Nothing on the output is a known separate driver: say so, and how to confirm a full-range speaker.
    var unconfirmed = false
    /// Every such driver is a speaker's only way, so naming it full range on the Speakers page is possible.
    var canConfirm = true

    var errorDescription: String? {
        (unconfirmed
            ? "Notch Sixty doesn't know what kind of driver \(outputName) feeds, so it plays only through the Notch Sixty"
                + " virtual audio driver. " + (canConfirm ? "If it is a full-range speaker, set Driver to Full range, or press Confirm, in"
                + " the routing editor on System > Speakers to play without it. Never do that for a tweeter, midrange or"
                + " woofer. " : "")
            : "\(outputName) feeds separate speaker drivers, so it plays only through the Notch Sixty virtual audio"
                + " driver. Without it, macOS can play full-range audio straight to a tweeter when Notch Sixty is not"
                + " running. ")
            + (driverInstalled
                ? "Turn the virtual audio driver on to play."
                : "The virtual audio driver is an optional add-on and is not installed.")
    }
}

/// E36 S14 (G92): playback is refused, on every path, while a way rebuilt from an old Low, Mid or High output has no
/// confirmed driver type. Until then it would play as a guessed full-range speaker.
struct UnnamedRebuiltDriverError: LocalizedError, CrossoverStartRefusal, Equatable {
    var driver: String
    var errorDescription: String? {
        "\(driver) was rebuilt from an old output and may be a bare driver. Name its driver on System > Speakers & Room,"
            + " Speakers tab, before you play."
    }
}

extension ActiveSpeakerFailsafe {
    static func unnamedRebuiltDriver(in configuration: SpeakerRoutingConfiguration?) -> UnnamedRebuiltDriverError? {
        guard let configuration, configuration.enabled else { return nil }
        for speaker in configuration.speakers {
            if let way = speaker.ways.first(where: { $0.rebuiltFromOutput != nil && $0.roleInferred == true }) {
                return UnnamedRebuiltDriverError(driver: SpeakerSetupPlanner.driverName(speaker, way))
            }
        }
        return nil
    }
}

extension AudioIOEngine {
    /// The outputs that feed separate drivers in the current settings, each with why.
    var separateDriverOutputKinds: [String: SeparateDriverKind] {
        var kinds = speakerRoutingConfiguration.map(ActiveSpeakerFailsafe.separateDriverKinds) ?? [:]
        if let legacy = multiOutputRoutingConfiguration {
            for uid in ActiveSpeakerFailsafe.separateDriverUIDs(
                legacy: legacy, mode: bassManagementConfiguration.physicalOutputMode) { kinds[uid] = .separate }
        }
        return kinds
    }

    var separateDriverOutputUIDs: Set<String> { Set(separateDriverOutputKinds.keys) }

    /// The refusal for these outputs, naming a known separate driver before an unconfirmed one.
    func separateDriversError(
        _ kinds: [String: SeparateDriverKind], driverInstalled: Bool
    ) -> SeparateDriversNeedDriverError? {
        let first = kinds.min { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        guard let (uid, kind) = first else { return nil }
        return SeparateDriversNeedDriverError(
            outputName: outputDevices.first { $0.uid == uid }?.name ?? uid, driverInstalled: driverInstalled,
            unconfirmed: kind != .separate, canConfirm: kind != .unconfirmedSplit)
    }

    /// Nil on the driver path, where the Mac's output is the virtual device and macOS cannot reach the drivers.
    func separateDriversRefusal(_ kinds: [String: SeparateDriverKind]) -> SeparateDriversNeedDriverError? {
        guard !isOnDriverInputPath else { return nil }
        return separateDriversError(kinds, driverInstalled: transport.driverInstalled?() ?? false)
    }
}
