import Foundation

// E37 S5: routing guidance for a speaker split over two devices, and the per-satellite live health the clock doctor shows
// (drift, lock or bypass, residual offset, the crossover phase error the offset implies, the implausible-drift alarm).
// Pure control-plane logic over values the engine already reports; nothing here runs in an audio callback or changes audio.

// MARK: Routing guidance

/// One way of a split speaker and the output it would move to.
struct RoutingSplitMove: Equatable {
    var wayID: UUID
    var wayName: String
    var endpoint: PhysicalOutputEndpoint
}

/// A fix for a speaker whose ways sit on more than one device: move every way onto one device.
struct RoutingSplitFix: Equatable, Identifiable {
    var id: UUID { speakerID }
    var speakerID: UUID
    var speakerName: String
    var targetUID: String
    var targetName: String
    var moves: [RoutingSplitMove]
    /// Why the fix cannot be offered (the target has too few free outputs); nil when it can be applied.
    var blocker: String?

    var summary: String { "Move \(speakerName)'s other ways to \(targetName)" }
}

/// A subwoofer way that shares the master with the mains while another device is in use.
struct SubwooferPlacementHint: Equatable {
    var satelliteUID: String
    var satelliteName: String
    var wayNames: [String]

    var text: String {
        "Put \(wayNames.joined(separator: ", ")) on \(satelliteName). A subwoofer-only device is resampled on the cheaper "
            + "low-frequency path, and the mains stay on the master clock, never resampled."
    }
}

enum RoutingGuidance {
    /// Fixes for every speaker split over devices. The target is the device carrying most of the speaker's ways; a tie goes
    /// to the clock master (so the phase-sensitive ways are never resampled), then to the first device used.
    static func splitFixes(
        configuration: SpeakerRoutingConfiguration, devices: [AudioOutputDevice], masterUID: String?
    ) -> [RoutingSplitFix] {
        var taken = Set(configuration.outputEndpoints)
        var fixes: [RoutingSplitFix] = []
        func name(_ uid: String) -> String { devices.first { $0.uid == uid }?.name ?? uid }
        for speaker in configuration.speakers {
            let uids = SpeakerRoutingConfiguration.deviceUIDs(of: speaker)
            guard uids.count > 1 else { continue }
            let counts = Dictionary(grouping: speaker.ways, by: { $0.endpoint.deviceUID }).mapValues(\.count)
            let top = counts.values.max() ?? 0
            let leaders = uids.filter { counts[$0] == top }
            let target = leaders.first { $0 == masterUID } ?? leaders[0]
            let channelCount = devices.first { $0.uid == target }?.outputChannelCount ?? 0
            var moves: [RoutingSplitMove] = []
            var blocker: String?
            var reserved: Set<PhysicalOutputEndpoint> = []
            for way in speaker.ways where way.endpoint.deviceUID != target {
                let free = (0..<channelCount)
                    .map { PhysicalOutputEndpoint(deviceUID: target, channelIndex: $0) }
                    .first { !taken.contains($0) && !reserved.contains($0) }
                guard let free else {
                    blocker = "\(name(target)) has no free output for \(way.name.isEmpty ? "this way" : way.name)."
                    break
                }
                reserved.insert(free)
                moves.append(RoutingSplitMove(wayID: way.id, wayName: way.name, endpoint: free))
            }
            if blocker == nil { taken.formUnion(reserved) }
            fixes.append(RoutingSplitFix(
                speakerID: speaker.id, speakerName: speaker.name.isEmpty ? "the speaker" : speaker.name, targetUID: target,
                targetName: name(target), moves: moves, blocker: blocker))
        }
        return fixes
    }

    /// Subwoofer ways on the master while another device is in use: the subs belong on the satellite.
    static func subwooferHint(
        configuration: SpeakerRoutingConfiguration, devices: [AudioOutputDevice], masterUID: String?
    ) -> SubwooferPlacementHint? {
        guard let masterUID, configuration.enabled else { return nil }
        let used = configuration.speakers.flatMap { SpeakerRoutingConfiguration.deviceUIDs(of: $0) }
        guard let satellite = used.first(where: { $0 != masterUID }) else { return nil }
        let subs = configuration.speakers.flatMap(\.ways).filter {
            $0.role == .subwoofer && $0.endpoint.deviceUID == masterUID
        }
        guard !subs.isEmpty else { return nil }
        let satelliteName = devices.first { $0.uid == satellite }?.name ?? satellite
        return SubwooferPlacementHint(
            satelliteUID: satellite, satelliteName: satelliteName, wayNames: subs.map { $0.name.isEmpty ? "the subwoofer" : $0.name })
    }
}

extension SpeakerRoutingEditorModel {
    /// Splits to offer now: only where the clock warning is raised (driver roles enforced), so the fix appears with it.
    func splitFixes(devices: [AudioOutputDevice], masterUID: String?) -> [RoutingSplitFix] {
        guard context.enforceDriverRoles else { return [] }
        return RoutingGuidance.splitFixes(configuration: configuration, devices: devices, masterUID: masterUID)
    }

    /// Applies a fix in one edit. Returns false when it is blocked or the routing changed since it was offered.
    @discardableResult
    func applySplitFix(_ fix: RoutingSplitFix) -> Bool {
        guard fix.blocker == nil, !fix.moves.isEmpty else { return false }
        let used = Set(configuration.outputEndpoints)
        let ways = Set(configuration.speakers.flatMap(\.ways).map(\.id))
        guard fix.moves.allSatisfy({ !used.contains($0.endpoint) && ways.contains($0.wayID) }) else { return false }
        replaceEndpoints(fix.moves.map { ($0.wayID, $0.endpoint) })
        return true
    }

    func subwooferHint(devices: [AudioOutputDevice], masterUID: String?) -> SubwooferPlacementHint? {
        RoutingGuidance.subwooferHint(configuration: configuration, devices: devices, masterUID: masterUID)
    }
}

// MARK: Health

/// A crossover between two ways that sit on different devices.
struct DeviceCrossover: Equatable {
    var speaker: String
    var hz: Double
    var lowerUID: String
    var upperUID: String
}

enum ClockHealth {
    /// Phase difference in degrees that a time offset makes at `hz`: 360 x f x offset (design note, "Fixed offset").
    static func phaseDegrees(hz: Double, offsetSeconds: Double) -> Double { 360 * hz * abs(offsetSeconds) }

    /// The crossovers of each speaker whose neighbouring ways (ordered by band) sit on different devices.
    static func crossovers(routing: SpeakerRoutingConfiguration?) -> [DeviceCrossover] {
        guard let routing, routing.enabled else { return [] }
        var result: [DeviceCrossover] = []
        for speaker in routing.speakers where speaker.ways.count > 1 {
            let ordered = speaker.ways.sorted { ($0.highPass?.cornerHz ?? 0) < ($1.highPass?.cornerHz ?? 0) }
            for index in 0..<(ordered.count - 1) {
                let lower = ordered[index], upper = ordered[index + 1]
                guard lower.endpoint.deviceUID != upper.endpoint.deviceUID,
                      let hz = lower.lowPass?.cornerHz ?? upper.highPass?.cornerHz, hz > 0 else { continue }
                result.append(DeviceCrossover(
                    speaker: speaker.name.isEmpty ? "Speaker" : speaker.name, hz: hz,
                    lowerUID: lower.endpoint.deviceUID, upperUID: upper.endpoint.deviceUID))
            }
        }
        return result
    }

    /// The implausible-drift alarm (Q5): a clock that differs from the master by 200 ppm or more is almost always a device
    /// running at another nominal rate than the one it reports, not real drift.
    static func driftAlarm(deviceName: String, meterPPM: Double?, ratioPPM: Double?) -> String? {
        let limit = ClockDriftBand.redFromPPM
        let worst = [meterPPM, ratioPPM].compactMap { $0 }.filter { $0.isFinite }.max { abs($0) < abs($1) }
        guard let worst, abs(worst) >= limit else { return nil }
        return String(
            format: "%@ runs %+.0f ppm from the master. Real clocks differ by tens of ppm, so this usually means the device "
                + "is set to a different sample rate than it reports. Check its rate in Audio MIDI Setup or its control panel.",
            deviceName, worst)
    }

    /// E37 G28: the first implausible-drift alarm among the running, locked satellites, from the ratio each one resamples
    /// at, for the Dashboard attention item and the Transport page. The clock doctor card also raises it from Core Audio's
    /// clock reading (its drift meter), which catches a device that never locks; this one needs no meter.
    /// G32: `meterPPM` (device UID to the settled Core Audio reading, from `SatelliteDriftWatch`) also covers a satellite
    /// that never locks, whose resampler ratio is not trusted.
    static func driftAlarm(
        reports: [SatelliteReport], devices: [AudioOutputDevice], meterPPM: [String: Double] = [:]
    ) -> String? {
        for report in reports where report.state == .running {
            let following = report.followerState == N60_CLOCK_STATE_LOCKED || report.followerState == N60_CLOCK_STATE_BYPASS
            let name = devices.first { $0.uid == report.uid }?.name ?? report.uid
            if let alarm = driftAlarm(
                deviceName: name, meterPPM: meterPPM[report.uid], ratioPPM: following ? report.ratioPpm : nil) { return alarm }
        }
        return nil
    }

    /// E37 G28: the Transport page's clock sync card: how many satellites are locked, and the alarm or the worst ratio.
    /// nil when the route has no satellite.
    static func transportSummary(
        reports: [SatelliteReport], devices: [AudioOutputDevice], meterPPM: [String: Double] = [:]
    ) -> (value: String, detail: String)? {
        guard !reports.isEmpty else { return nil }
        let locked = reports.filter {
            $0.state == .running && ($0.followerState == N60_CLOCK_STATE_LOCKED || $0.followerState == N60_CLOCK_STATE_BYPASS)
        }
        let value = "\(locked.count) of \(reports.count) locked"
        if let alarm = driftAlarm(reports: reports, devices: devices, meterPPM: meterPPM) { return (value, alarm) }
        guard let worst = locked.max(by: { abs($0.ratioPpm) < abs($1.ratioPpm) }) else {
            return (value, "Satellites are silent until they lock (a few seconds after start).")
        }
        let name = devices.first { $0.uid == worst.uid }?.name ?? worst.uid
        return (value, String(format: "Largest correction %+.1f ppm (%@)", worst.ratioPpm, name))
    }

    /// One line of live drift: Core Audio's raw clock reading and the ratio the resampler follows.
    static func driftLine(meter: ClockDriftRow.State?, report: SatelliteReport) -> String? {
        guard case .running = report.state else { return nil }
        var parts: [String] = []
        if case .measured(let ppm, _) = meter { parts.append(String(format: "clock %+.1f ppm from the master (Core Audio)", ppm)) }
        if report.followerState == N60_CLOCK_STATE_LOCKED { parts.append(String(format: "resampling at %+.1f ppm", report.ratioPpm)) }
        return parts.isEmpty ? nil : "Drift: " + parts.joined(separator: "; ")
    }

    /// The crossover lines for one satellite: the phase error the device offset implies at each crossover it takes part in.
    /// A measured offset leaves only its repeat spread after compensation; an unmeasured one is not claimed.
    static func phaseLines(
        uid: String, crossovers: [DeviceCrossover], record: DeviceOffsetRecord?, stale: ClockOffsetStaleTracker.Stale?
    ) -> [String] {
        crossovers.filter { $0.lowerUID == uid || $0.upperUID == uid }.map { crossover in
            let head = "\(crossover.speaker) crosses over at \(Int(crossover.hz.rounded())) Hz between devices"
            guard let record, record.masterRate > 0 else {
                return head + ": offset not measured, so the phase error is unknown. Measure the offset."
            }
            let residual = record.spreadMasterFrames / record.masterRate
            let degrees = phaseDegrees(hz: crossover.hz, offsetSeconds: residual)
            let base = String(format: "%@: residual offset %.3f ms, up to %.1f degrees of phase error", head, residual * 1_000, degrees)
            if let stale { return base + "; not checked since \(stale.event.phrase), so it may be larger." }
            return base + "."
        }
    }
}
