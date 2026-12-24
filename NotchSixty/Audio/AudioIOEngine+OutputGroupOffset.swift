import Foundation

// E39 S6a (design note 4; S6 build approach decisions 1 to 4): the offset check at every output group start. Control plane,
// main actor. Once every satellite of the group is locked, the stamp windows the core records on both sides are armed, read
// about a second later and fitted by the core (`n60_clock_offset_estimate`). The estimate replaces the satellite's nominal
// path latency in the device latency map, so the existing per-lane alignment delays whichever device is early; it is
// compared with the stored start baseline (`DeviceOffsetTable.startBaselines`), warning above 0.1 ms and stopping the
// group above 1 ms. Flag off, one device, or `e37.clock-sync` off (no satellite path, so no stamps): nothing here runs,
// the map is empty or unchanged, and the graph is bit-identical to today's. Nothing here arms ANC or MIMO.
extension AudioIOEngine {
    /// Each member's offset state while a group plays; empty without a group or before the check has started.
    var outputGroupOffsetStatuses: [String: OutputGroupOffsetStatus] {
        guard FeatureFlags().isEnabled(.multiDAC), activeOutputGroup != nil else { return [:] }
        return nChannelTransportSession?.satelliteOutput?.offsetStatuses ?? [:]
    }

    /// The estimates the compensation map uses, by member uid (only members whose estimate was usable).
    func outputGroupEstimatedOffsets(output: SatelliteOutputController) -> [String: Double] {
        guard FeatureFlags().isEnabled(.multiDAC), activeOutputGroup != nil else { return [:] }
        return output.offsetStatuses.compactMapValues { status in
            switch status.state {
            case .unchecked, .measuring: return nil
            default: return status.estimateSeconds
            }
        }
    }

    /// Starts (or restarts, when the satellites changed) the check for the running session. Called when satellites come up
    /// or go; a no-op unless the flag is on, a group plays and the route uses the satellite path.
    func scheduleOutputGroupOffsetCheck(session: CoreAudioNChannelTransportSession) {
        guard FeatureFlags().isEnabled(.multiDAC), activeOutputGroup != nil, let output = session.satelliteOutput else { return }
        let signature = session.satelliteReports()
            .map { "\($0.uid)|\($0.state == .running)" }.joined(separator: ";")
        if signature == output.offsetCheckSignature, output.offsetCheckTask != nil { return }
        output.offsetCheckSignature = signature
        output.offsetCheckTask?.cancel()
        output.offsetStatuses = [:]
        output.offsetCheckTask = Task { @MainActor [weak self, weak output] in
            guard let self, let output else { return }
            await self.runOutputGroupOffsetCheck(output: output)
        }
    }

    /// Waits for lock, records the windows and applies the result. Gives up quietly when cancelled (a stop or new session).
    func runOutputGroupOffsetCheck(output: SatelliteOutputController) async {
        for _ in 0..<3 {
            // 1. Every running satellite locked (or in bypass). A satellite that never locks is the clock doctor's to report.
            var waited = 0.0
            while !Task.isCancelled {
                let state = output.lockedSatelliteCounts()
                if state.running == 0 { return }
                if state.locked.count == state.running { break }
                if waited > 60 { markOffsetUnchecked(output: output, reason: "a device did not lock"); return }
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
            }
            guard !Task.isCancelled else { return }
            // 2. Record about a second of stamps (more with a long buffer: at least 32 per side).
            let armedUnder = output.armOffsetStamps()
            waited = 0
            while !Task.isCancelled, !output.offsetStampsHold(32), waited < 8 {
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
            }
            guard !Task.isCancelled else { return }
            // 3. A re-lock during the window leaves stamps that do not describe one steady path: record again.
            if output.lockedSatelliteCounts().locked != armedUnder { continue }
            applyOutputGroupOffsetEstimates(output.readOffsetEstimates(), output: output)
            return
        }
        markOffsetUnchecked(output: output, reason: "a device kept re-locking")
    }

    private func markOffsetUnchecked(output: SatelliteOutputController, reason: String) {
        output.offsetStatuses = Dictionary(uniqueKeysWithValues: output.latencySnapshot().satellites.map {
            ($0.uid, OutputGroupOffsetStatus(uid: $0.uid, state: .unchecked(reason)))
        })
        setLastError("Output group offset not checked: \(reason).")
    }

    /// Turns the core's estimates into statuses, the compensation map, the stored baselines and the warn or stop. Separate
    /// from the recording so a test can feed estimates.
    func applyOutputGroupOffsetEstimates(_ estimates: [SatelliteOffsetEstimate], output: SatelliteOutputController) {
        let snapshot = output.latencySnapshot()
        guard let master = snapshot.master else { return }
        let byUID = Dictionary(estimates.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        let names = Dictionary(outputDevices.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first })
        let members = snapshot.satellites.map { sat in
            OutputGroupOffsetPolicy.Member(
                uid: sat.uid, name: names[sat.uid] ?? sat.uid, rate: sat.rate, estimate: byUID[sat.uid],
                expectedSeconds: (sat.halLatencySeconds ?? 0) - (master.halLatencySeconds ?? 0) + sat.addedLatencySeconds)
        }
        let table = outputDeviceProfileConfiguration?.deviceOffsets
        let evaluation = OutputGroupOffsetPolicy.evaluate(leaderUID: master.uid, leaderRate: master.rate, members: members, table: table)
        output.offsetStatuses = Dictionary(evaluation.statuses.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        if !evaluation.newBaselines.isEmpty {
            var profile = outputDeviceProfileConfiguration ?? OutputDeviceProfileConfiguration()
            var updated = profile.deviceOffsets ?? DeviceOffsetTable()
            evaluation.newBaselines.forEach { updated.storeStartBaseline($0) }
            profile.deviceOffsets = updated
            commitOutputDeviceProfileConfiguration(
                profile, after: publishingNothing(because: "start baselines do not reach the graph"))
        }
        if let message = evaluation.stopMessage {
            let exposed = crossoverExposureWarning  // E39 S6h (G95): read while the crossover is still in use
            stop(cause: .other)
            setLastError(exposed.map { "\(message) \($0)" } ?? message)
            return
        }
        if let warning = evaluation.warning { setLastError(warning) }
        refreshDeviceOffsetCompensation()
    }
}
