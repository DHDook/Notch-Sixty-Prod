import Foundation

// E39 S3 (design note 8, Connections): pure value logic behind the Output Routing page's Connections part. Wiring list,
// per-device diagram, live validation and the rebuild of an old routing as speakers. No engine access, no device
// discovery, rate-free; safe on any thread. The page model feeds it the shared `OutputSetupDocument`'s routing and the
// device list, and writes the result back through the same store.

/// One reason the wiring cannot be applied. `wayID` is nil for an issue about the whole group (no common rate).
struct OutputConnectionIssue: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable { case duplicate, pastChannels, unconnected, noCommonRate }
    var kind: Kind
    var wayID: UUID?
    var text: String
    var id: String { "\(kind)-\(wayID?.uuidString ?? "group")-\(text)" }
}

/// One row of the wiring list.
struct OutputWiringRow: Identifiable, Equatable, Sendable {
    var id: UUID
    var speakerID: UUID
    var speakerName: String
    var wayName: String
    var endpoint: PhysicalOutputEndpoint
    var deviceName: String
    /// One-based, as the user counts channels.
    var channelNumber: Int { Int(endpoint.channelIndex) + 1 }
}

/// A device box of the compact diagram: every channel in use and what feeds it.
struct OutputDiagramDevice: Identifiable, Equatable, Sendable {
    struct Slot: Identifiable, Equatable, Sendable {
        var channelNumber: Int
        /// "Speaker · way" for the first way on the channel, nil when nothing is wired to it.
        var label: String?
        var id: Int { channelNumber }
    }
    var uid: String
    var name: String
    var isLeader: Bool
    var connected: Bool
    var slots: [Slot]
    var id: String { uid }
}

/// An old multi-output routing the physical-crossover migration did not import, shown as "old routing, not imported".
struct LegacyRoutingNotice: Equatable, Sendable {
    struct Route: Equatable, Sendable {
        var name: String
        var bus: SpeakerOutputBus
        var endpoint: PhysicalOutputEndpoint
        /// The old per-way EQ, trim, polarity, delay and limiter of this route's bus (G11).
        var driver: SpeakerDriverBusProcessingConfiguration?
    }
    /// Speakers made from the old routes, and what of the old routing they do not hold.
    struct Rebuilt: Equatable, Sendable {
        var speakers: [RoutedSpeaker]
        var notes: [String]
    }
    struct RebuildRefused: Error, LocalizedError {
        var boost: SpeakerRoutingError
        var errorDescription: String? {
            "The old routing was not rebuilt. " + MainActor.assumeIsolated { SpeakerRoutingEditorModel.describe(boost) }
        }
    }
    var routes: [Route]
    /// Why the routing was not converted (E36 S12). With a reason, nothing on the page is what plays.
    var reason: String?
    /// The old crossover settings, so a rebuild keeps their corners.
    var crossover: BassManagementConfiguration?
    /// A speaker setup is also stored beside the old routing; a rebuild replaces it.
    var hasStoredSetup = false
    /// Why a rebuild would be refused (a driver setting it cannot keep), or nil when it can run.
    var rebuildRefusal: String? {
        do { _ = try rebuiltSpeakers() } catch { return error.localizedDescription }
        return nil
    }

    /// The notice for a legacy routing that is on but that E8's migration left unmigrated (no physical crossover mode, or
    /// a refused configuration). nil when it is off, empty, or imported.
    static func make(
        routing: MultiOutputRoutingConfiguration?, bassManagement: BassManagementConfiguration,
        driverProcessing: SpeakerDriverProcessingConfiguration?, reason: String? = nil,
        storedSetup: SpeakerRoutingConfiguration? = nil
    ) -> LegacyRoutingNotice? {
        guard let routing, routing.enabled, !routing.enabledRoutes.isEmpty else { return nil }
        let migrated = SpeakerRoutingMigration.migrate(
            routing: routing, bassManagement: bassManagement, driverProcessing: driverProcessing)
        guard reason != nil || migrated.routing == nil else { return nil }
        return LegacyRoutingNotice(routes: routing.enabledRoutes.map {
            Route(name: $0.name.isEmpty ? $0.bus.displayName : $0.name, bus: $0.bus, endpoint: $0.destination,
                  driver: driverProcessing?.configuration(for: $0.bus))
        }, reason: reason, crossover: bassManagement, hasStoredSetup: storedSetup?.speakers.isEmpty == false)
    }

    /// The notice with the routes the document's wiring already covers removed; nil when none are left.
    func uncovered(by wired: [PhysicalOutputEndpoint]) -> LegacyRoutingNotice? {
        if reason != nil { return self }
        let rest = routes.filter { !wired.contains($0.endpoint) }
        return rest.isEmpty ? nil : LegacyRoutingNotice(routes: rest, crossover: crossover, hasStoredSetup: hasStoredSetup)
    }

    /// The banner's first line. A refused routing keeps all its outputs listed, whether or not a stored setup wires them.
    func summary(deviceName: (String) -> String) -> String {
        let list = routes.map { "\($0.name) → \(deviceName($0.endpoint.deviceUID)) · \($0.endpoint.channelIndex + 1)" }
            .joined(separator: ", ")
        let outputs = routes.count == 1 ? "1 output" : "\(routes.count) outputs"
        let head = "Your old output routing is not converted: \(reason ?? "it has no crossover mode"). "
        guard reason != nil else { return head + "It uses \(outputs) not wired here: \(list)." }
        return head + "It drives \(outputs): \(list). While it is on, the speaker wiring on this page is not what plays."
    }

    var rebuildWarning: String {
        "Rebuilding replaces the speakers listed above with ones made from the old outputs. "
            + (hasStoredSetup
                ? "A speaker setup is also stored with this system: it is replaced, including its crossover corners, "
                    + "driver types and safety limits. " : "")
            + "It also turns the old routing off. Check every crossover before you play."
    }

    /// Speakers rebuilt from the old routes: the left buses make one Left speaker, the right buses a Right speaker and the
    /// sub bus a subwoofer. Ways run low to high; one, two or three ways pick the speaker type. Types and protection come
    /// from `OutputSpeakerBuilder`, so a rebuilt speaker is the same as one made on the Speakers part; each way then takes
    /// its bus's old driver processing (G11). A route no way was made for is named in the notes.
    func rebuiltSpeakers() throws -> Rebuilt {
        var notes: [String] = []
        var used: [Route] = []
        func carrying(_ speaker: RoutedSpeaker, _ ways: [Route]) throws -> RoutedSpeaker {
            var speaker = speaker
            notes += try keepOldCorners(&speaker, ways)
            for (index, route) in ways.enumerated() where speaker.ways.indices.contains(index) {
                notes += try SpeakerRoutingMigration.carryDriver(
                    into: &speaker.ways[index], configuration: route.driver, bus: route.bus)
            }
            used += ways
            return speaker
        }
        var speakers: [RoutedSpeaker] = []
        let groups: [(OutputSpeakerPosition, [SpeakerOutputBus])] = [
            (.left, [.leftFullRange, .leftLow, .leftMid, .leftHigh]),
            (.right, [.rightFullRange, .rightLow, .rightMid, .rightHigh]),
        ]
        for (position, buses) in groups {
            let ways = Array(buses.compactMap { bus in routes.first { $0.bus == bus } }.prefix(3))
            guard !ways.isEmpty else { continue }
            let type: OutputSpeakerType = ways.count == 1 ? .fullRange : ways.count == 2 ? .twoWay : .threeWay
            var speaker = try carrying(OutputSpeakerBuilder.make(
                type: type, position: position, name: nil, endpoints: ways.map(\.endpoint)), ways)
            // One lone Low, Mid or High route is not known to be a full-range driver; it stays a guess until confirmed.
            if ways.count == 1, ways[0].bus != buses[0], speaker.ways.indices.contains(0) {
                speaker.ways[0].roleInferred = true
                // E36 S14 (G92): the highs beside a subwoofer output are whole mains; any other lone band may be a
                // bare driver, so it stays unnamed to the separate-driver rule until the user names it.
                let isMains = crossover?.physicalOutputMode == .mainsSub && [.leftHigh, .rightHigh].contains(ways[0].bus)
                    && routes.contains { $0.bus == .subMono }
                if !isMains { speaker.ways[0].rebuiltFromOutput = ways[0].bus }
                notes.append("\(speaker.name) has only its \(ways[0].bus.displayName) route, so its driver type is a guess. "
                    + (isMains ? "Check it before measuring."
                        : "Name its driver on System > Speakers & Room, Speakers tab, before you play."))
            }
            speakers.append(speaker)
        }
        for (index, route) in routes.filter({ $0.bus == .subMono }).enumerated() {
            speakers.append(try carrying(OutputSpeakerBuilder.make(
                type: .subwoofer, position: .sub, name: nil, subIndex: index, endpoints: [route.endpoint]), [route]))
        }
        // Start refuses a driver EQ that boosts below what its type allows, so a rebuild never writes one.
        let built = SpeakerRoutingConfiguration(enabled: true, speakers: speakers)
        if let boost = built.boostErrors(sampleRate: 384_000).first { throw RebuildRefused(boost: boost) }
        notes += routes.filter { !used.contains($0) }.map { "\($0.name) was not rebuilt: its speaker already has that way." }
        return Rebuilt(speakers: speakers, notes: notes)
    }

    /// E36 S12: gives each rebuilt way the old crossover's corners and slopes in place of the type's defaults. With mains
    /// and a sub output, bass management does the splitting. Where a driver type does not allow an old corner, only that
    /// corner is raised to the type's limit, on both ways that meet there, and the note says so. No high-pass goes down.
    private func keepOldCorners(_ speaker: inout RoutedSpeaker, _ ways: [Route]) throws -> [String] {
        guard let crossover, let mode = crossover.physicalOutputMode,
              !(mode == .mainsSub && routes.contains { $0.bus == .subMono }) else { return [] }
        guard crossover.enabled else {
            guard ways.count > 1 else { return [] }
            return ["\(speaker.name): the old crossover was off, so each driver gets the default crossover."]
        }
        let oldUpper = crossover.effectiveUpperFrequencyHz
        var lower = crossover.frequencyHz
        var upper = oldUpper
        for (route, way) in zip(ways, speaker.ways) where mode.supports(bus: route.bus) {
            guard let safe = way.declaredLowestSafeHz else { continue }
            switch route.bus {
            case .leftMid, .rightMid: lower = max(lower, safe)
            case .leftHigh, .rightHigh:
                if mode == .triAmp { upper = max(upper, safe) } else { lower = max(lower, safe) }
            default: break
            }
        }
        if mode == .triAmp { upper = max(upper, lower) }
        var kept = speaker
        for (index, route) in ways.enumerated() where kept.ways.indices.contains(index) && mode.supports(bus: route.bus) {
            switch route.bus {
            case .leftFullRange, .rightFullRange, .subMono: continue
            case .leftLow, .rightLow, .leftMid, .rightMid, .leftHigh, .rightHigh: break
            }
            kept.ways[index].highPass = nil
            kept.ways[index].lowPass = nil
            SpeakerRoutingMigration.applyBand(
                to: &kept.ways[index], bus: route.bus, mode: mode, lower: lower,
                lowerTopology: crossover.topology, upper: upper,
                upperTopology: crossover.upperTopology ?? crossover.topology, bass: crossover)
        }
        // Never fall back to other corners: an old high-pass could end lower.
        if let error = SpeakerRoutingConfiguration.driverRoleErrors(kept.ways, label: { $0.name }).first {
            throw RebuildRefused(boost: error)
        }
        speaker = kept
        let moved = [(crossover.frequencyHz, lower)] + (mode == .triAmp ? [(oldUpper, upper)] : [])
        return moved.filter { $0.0 != $0.1 }.map { old, new in
            "\(speaker.name): the old \(Int(old.rounded())) Hz crossover is too low for the driver above it, "
                + "so it is now at \(Int(new.rounded())) Hz."
        }
    }
}

enum OutputConnections {
    static func deviceName(_ uid: String, _ devices: [AudioOutputDevice]) -> String {
        devices.first { $0.uid == uid }?.name ?? uid
    }

    /// The routing with `draft` endpoints in place of the stored ones. Matrix outputs that fed a moved way follow it.
    static func applying(_ draft: [UUID: PhysicalOutputEndpoint], to routing: SpeakerRoutingConfiguration) -> SpeakerRoutingConfiguration {
        guard !draft.isEmpty else { return routing }
        var result = routing
        var moved: [PhysicalOutputEndpoint: PhysicalOutputEndpoint] = [:]
        for speakerIndex in result.speakers.indices {
            for wayIndex in result.speakers[speakerIndex].ways.indices {
                let way = result.speakers[speakerIndex].ways[wayIndex]
                guard let endpoint = draft[way.id], endpoint != way.endpoint else { continue }
                moved[way.endpoint] = endpoint
                result.speakers[speakerIndex].ways[wayIndex].endpoint = endpoint
            }
        }
        for index in result.matrix.indices {
            if let endpoint = moved[result.matrix[index].output] { result.matrix[index].output = endpoint }
        }
        return result
    }

    static func rows(routing: SpeakerRoutingConfiguration?, devices: [AudioOutputDevice]) -> [OutputWiringRow] {
        guard let routing else { return [] }
        return routing.speakers.flatMap { speaker in
            speaker.ways.map { way in
                OutputWiringRow(
                    id: way.id, speakerID: speaker.id, speakerName: speaker.name,
                    wayName: way.name.isEmpty ? "Way" : way.name, endpoint: way.endpoint,
                    deviceName: deviceName(way.endpoint.deviceUID, devices))
            }
        }
    }

    static func diagram(
        group: OutputGroup, routing: SpeakerRoutingConfiguration?, devices: [AudioOutputDevice]
    ) -> [OutputDiagramDevice] {
        let wiring = rows(routing: routing, devices: devices)
        return group.orderedForTransport.map { member in
            let slots = (0..<max(0, member.channelsInUse)).map { channel -> OutputDiagramDevice.Slot in
                let row = wiring.first {
                    $0.endpoint.deviceUID == member.deviceUID && Int($0.endpoint.channelIndex) == channel
                }
                let label = row.map { $0.wayName == $0.speakerName ? $0.speakerName : "\($0.speakerName) · \($0.wayName)" }
                return OutputDiagramDevice.Slot(channelNumber: channel + 1, label: label)
            }
            return OutputDiagramDevice(
                uid: member.deviceUID, name: deviceName(member.deviceUID, devices),
                isLeader: member.deviceUID == group.leaderUID,
                connected: devices.contains { $0.uid == member.deviceUID }, slots: slots)
        }
    }

    /// Every reason the wiring cannot be applied, each naming the way and the device. Empty when the wiring is valid.
    static func issues(
        group: OutputGroup, routing: SpeakerRoutingConfiguration?, devices: [AudioOutputDevice]
    ) -> [OutputConnectionIssue] {
        var found: [OutputConnectionIssue] = []
        if !group.isSingleDevice, case .failure(let issue) = OutputGroupRateResolver.resolve(group: group, devices: devices) {
            found.append(OutputConnectionIssue(
                kind: .noCommonRate, wayID: nil, text: issue.errorDescription ?? "The devices share no sample rate."))
        }
        guard let routing else { return found }
        var seen: [PhysicalOutputEndpoint: RoutedWay] = [:]
        for speaker in routing.speakers {
            if speaker.ways.isEmpty {
                found.append(OutputConnectionIssue(
                    kind: .unconnected, wayID: nil, text: "\(speaker.name) has no output connected."))
            }
            for way in speaker.ways {
                let label = way.name.isEmpty || way.name == speaker.name ? speaker.name : "\(speaker.name) · \(way.name)"
                let endpoint = way.endpoint
                let name = deviceName(endpoint.deviceUID, devices)
                guard let member = group.member(endpoint.deviceUID) else {
                    found.append(OutputConnectionIssue(
                        kind: .unconnected, wayID: way.id,
                        text: "\(label) is not connected: \(endpoint.deviceUID.isEmpty ? "no device" : name) is not in the output."))
                    continue
                }
                if !devices.contains(where: { $0.uid == endpoint.deviceUID }) {
                    found.append(OutputConnectionIssue(
                        kind: .unconnected, wayID: way.id, text: "\(label) is not connected: \(name) is not plugged in."))
                }
                if Int(endpoint.channelIndex) >= member.channelsInUse {
                    found.append(OutputConnectionIssue(
                        kind: .pastChannels, wayID: way.id,
                        text: "\(label) uses channel \(endpoint.channelIndex + 1) of \(name), past the \(member.channelsInUse) channels in use."))
                }
                if let other = seen[endpoint] {
                    found.append(OutputConnectionIssue(
                        kind: .duplicate, wayID: way.id,
                        text: "\(label) and \(other.name.isEmpty ? "another way" : other.name) both use channel \(endpoint.channelIndex + 1) of \(name)."))
                } else {
                    seen[endpoint] = way
                }
            }
        }
        return found
    }
}
