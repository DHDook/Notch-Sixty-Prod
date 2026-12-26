import AudioToolbox
import AVFAudio
import Combine
import Foundation

protocol AudioUnitComponentCataloging: Sendable {
    func discoverEffects() -> [AudioUnitComponentDescriptor]
}

struct SystemAudioUnitComponentCatalog: AudioUnitComponentCataloging {
    func discoverEffects() -> [AudioUnitComponentDescriptor] {
        let manager = AVAudioUnitComponentManager.shared()
        let descriptions = [
            AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            ),
            AudioComponentDescription(
                componentType: kAudioUnitType_MusicEffect,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            ),
        ]

        var byIdentity: [
            AudioUnitComponentIdentity: AudioUnitComponentDescriptor
        ] = [:]

        for description in descriptions {
            for component in manager.components(matching: description) {
                let raw = component.audioComponentDescription
                let identity = AudioUnitComponentIdentity(
                    componentType: raw.componentType,
                    componentSubType: raw.componentSubType,
                    componentManufacturer: raw.componentManufacturer
                )
                let kind: AudioUnitEffectKind
                switch raw.componentType {
                case kAudioUnitType_Effect:
                    kind = .effect
                case kAudioUnitType_MusicEffect:
                    kind = .musicEffect
                default:
                    kind = .unsupported
                }

                var supported: [Int] = []
                supported.reserveCapacity(
                    AudioUnitRackProcessingFormat.maximumChannelCount
                )
                for channels in 1...AudioUnitRackProcessingFormat.maximumChannelCount
                where component.supportsNumberInputChannels(
                    channels,
                    outputChannels: channels
                ) {
                    supported.append(channels)
                }

                byIdentity[identity] = AudioUnitComponentDescriptor(
                    identity: identity,
                    kind: kind,
                    name: component.name,
                    manufacturerName: component.manufacturerName,
                    typeName: component.typeName,
                    version: component.version,
                    versionString: component.versionString,
                    hasCustomView: component.hasCustomView,
                    hasMIDIInput: component.hasMIDIInput,
                    hasMIDIOutput: component.hasMIDIOutput,
                    passesAUVal: component.passesAUVal,
                    sandboxSafe: component.isSandboxSafe,
                    supportedSymmetricChannelCounts: supported
                )
            }
        }

        return byIdentity.values.sorted {
            let manufacturerOrder = $0.manufacturerName.localizedCaseInsensitiveCompare(
                $1.manufacturerName
            )
            if manufacturerOrder != .orderedSame {
                return manufacturerOrder == .orderedAscending
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name)
                == .orderedAscending
        }
    }
}

enum AudioUnitComponentLifecycleState: String, Codable, Sendable {
    case discovered
    case probing
    case prepared
    case quarantined
}

protocol AudioUnitHostProbeBackend: Sendable {
    func probe(
        component: AudioUnitComponentDescriptor,
        format: AudioUnitRackProcessingFormat
    ) async throws -> AudioUnitProbeResult
}

/// Control-plane owner for Audio Unit discovery, persisted rack state,
/// compatibility/probe results, and quarantine.
///
/// PR79 deliberately does not expose a realtime render API. A later activation
/// PR must consume only a validated AudioUnitRackExecutionPlan.
@MainActor
final class AudioUnitHostController: ObservableObject {
    @Published private(set) var rackConfiguration: AudioUnitRackConfiguration {
        didSet { if !AudioUnitRackBypass.isBypassed(rackConfiguration) { rackBypassSaved = [:] } }
    }
    /// E33 S11c (G84, owner decision 20 Nov 2026): "Bypass rack" is session-only. The slots' bypass flags from before it was
    /// switched on, by slot id; the Content Preset saves the rack with these restored (`presetRackConfiguration`).
    /// Cleared when the rack is no longer wholly bypassed, and never persisted.
    private(set) var rackBypassSaved: [UUID: Bool] = [:]
    @Published private(set) var discoveredComponents: [AudioUnitComponentDescriptor] = []
    @Published private(set) var lifecycleByComponent: [
        AudioUnitComponentIdentity: AudioUnitComponentLifecycleState
    ] = [:]
    @Published private(set) var quarantine = AudioUnitQuarantineRegistry()
    /// E7 S3: per-rate refusals (never persisted, never quarantine). Written only when `rateAdaptEnabled`.
    @Published private(set) var rateRefusals: [
        AudioUnitComponentIdentity: Set<Double>
    ] = [:]
    /// `e7.rate-adapt`, set by Swift wiring. Off: a rate refusal quarantines as before.
    var rateAdaptEnabled = false
    @Published private(set) var lastScanDate: Date?
    @Published private(set) var scanInFlight = false
    @Published private(set) var lastErrorDescription: String?

    private let catalog: any AudioUnitComponentCataloging
    private var probesByComponent: [
        AudioUnitComponentIdentity: AudioUnitProbeResult
    ] = [:]
    private var probesBySlotID: [
        UUID: AudioUnitProbeResult
    ] = [:]
    private var offlineReportsBySlotID: [
        UUID: AudioUnitOfflinePreparationReport
    ] = [:]

    init(
        catalog: any AudioUnitComponentCataloging = SystemAudioUnitComponentCatalog(),
        rackConfiguration: AudioUnitRackConfiguration = AudioUnitRackConfiguration()
    ) {
        self.catalog = catalog
        self.rackConfiguration = rackConfiguration
    }

    var preparedComponentCount: Int {
        lifecycleByComponent.values.lazy.filter { $0 == .prepared }.count
    }

    var quarantinedComponentCount: Int {
        quarantine.entries.count
    }

    var activeRackHasQuarantinedComponent: Bool {
        rackConfiguration.slots.contains { slot in
            guard !slot.bypassed,
                  let component = slot.component else {
                return false
            }
            return quarantine.isQuarantined(component)
        }
    }

    func preparationReport(
        forSlotID slotID: UUID
    ) -> AudioUnitOfflinePreparationReport? {
        offlineReportsBySlotID[slotID]
    }

    func scan(
        format: AudioUnitRackProcessingFormat? = nil
    ) {
        apply(discovered: catalog.discoverEffects(), format: format)
    }

    /// Discovery reads `passesAUValidation`, which runs Audio Unit validation
    /// synchronously and can block for tens of seconds when many plug-ins
    /// are installed. The UI therefore discovers off the main actor; a
    /// blocked main thread gets the app force-quit and the next launch
    /// reports an unclean termination.
    func refresh(
        format: AudioUnitRackProcessingFormat? = nil
    ) async {
        guard !scanInFlight else { return }
        scanInFlight = true
        defer { scanInFlight = false }
        let catalog = self.catalog
        let components = await Task.detached(priority: .userInitiated) {
            catalog.discoverEffects()
        }.value
        apply(discovered: components, format: format)
    }

    private func apply(
        discovered components: [AudioUnitComponentDescriptor],
        format: AudioUnitRackProcessingFormat?
    ) {
        discoveredComponents = components

        var nextLifecycle: [
            AudioUnitComponentIdentity: AudioUnitComponentLifecycleState
        ] = [:]
        for descriptor in components {
            if quarantine.isQuarantined(descriptor.identity) {
                nextLifecycle[descriptor.identity] = .quarantined
            } else if probesByComponent[descriptor.identity] != nil {
                nextLifecycle[descriptor.identity] = .prepared
            } else {
                nextLifecycle[descriptor.identity] = .discovered
            }
        }
        lifecycleByComponent = nextLifecycle
        lastScanDate = Date()

        if let format {
            do {
                try format.validate()
                lastErrorDescription = nil
            } catch {
                lastErrorDescription = error.localizedDescription
            }
        } else {
            lastErrorDescription = nil
        }
    }

    func descriptor(
        for identity: AudioUnitComponentIdentity
    ) -> AudioUnitComponentDescriptor? {
        discoveredComponents.first { $0.identity == identity }
    }

    func compatibility(
        of descriptor: AudioUnitComponentDescriptor,
        for format: AudioUnitRackProcessingFormat
    ) -> AudioUnitComponentCompatibility {
        descriptor.compatibility(for: format)
    }

    func replaceRackConfiguration(
        _ configuration: AudioUnitRackConfiguration
    ) throws {
        try configuration.validate()
        rackConfiguration = configuration
        lastErrorDescription = nil
    }

    /// Records the flags from before a whole-rack bypass (call after the bypassed rack is applied).
    func rememberRackBypass(saved: [UUID: Bool]) {
        rackBypassSaved = AudioUnitRackBypass.isBypassed(rackConfiguration) ? saved : [:]
    }

    /// The rack as a Content Preset stores it: a whole-rack bypass is session-only, so each slot is saved with its flag
    /// from before "Bypass rack". A rack bypassed by hand, slot by slot, is saved as it is.
    var presetRackConfiguration: AudioUnitRackConfiguration {
        guard !rackBypassSaved.isEmpty, AudioUnitRackBypass.isBypassed(rackConfiguration) else { return rackConfiguration }
        return AudioUnitRackBypass.restoring(rackConfiguration, saved: rackBypassSaved)
    }

    func installComponent(
        _ identity: AudioUnitComponentIdentity,
        inSlot index: Int
    ) throws {
        guard rackConfiguration.slots.indices.contains(index) else {
            throw AudioUnitRackError.slotIndexOutOfRange(index)
        }
        guard let descriptor = descriptor(for: identity) else {
            throw AudioUnitRackError.componentNotDiscovered(identity)
        }

        var updated = rackConfiguration
        let existingID = updated.slots[index].id
        probesBySlotID.removeValue(forKey: existingID)
        offlineReportsBySlotID.removeValue(forKey: existingID)
        updated.slots[index] = AudioUnitRackSlotState(
            id: existingID,
            component: identity,
            displayName: descriptor.name,
            manufacturerName: descriptor.manufacturerName,
            bypassed: true,
            wetDryMix: 1
        )
        try replaceRackConfiguration(updated)
    }

    func removeComponent(
        fromSlot index: Int
    ) throws {
        guard rackConfiguration.slots.indices.contains(index) else {
            throw AudioUnitRackError.slotIndexOutOfRange(index)
        }
        var updated = rackConfiguration
        let existingID = updated.slots[index].id
        let removedComponent = updated.slots[index].component
        probesBySlotID.removeValue(forKey: existingID)
        offlineReportsBySlotID.removeValue(forKey: existingID)
        updated.slots[index] = AudioUnitRackSlotState(id: existingID)
        try replaceRackConfiguration(updated)
        if let removedComponent {
            refreshLifecycle(for: removedComponent)
        }
    }

    func setBypassed(
        _ bypassed: Bool,
        slot index: Int
    ) throws {
        guard rackConfiguration.slots.indices.contains(index) else {
            throw AudioUnitRackError.slotIndexOutOfRange(index)
        }
        var updated = rackConfiguration
        if !bypassed,
           let component = updated.slots[index].component {
            let slotID = updated.slots[index].id
            guard probesBySlotID[slotID] != nil,
                  !quarantine.isQuarantined(component) else {
                throw AudioUnitRackError.componentNotPrepared(component)
            }
        }
        updated.slots[index].bypassed = bypassed
        try replaceRackConfiguration(updated)
    }

    func setWetDryMix(
        _ mix: Double,
        slot index: Int
    ) throws {
        guard rackConfiguration.slots.indices.contains(index) else {
            throw AudioUnitRackError.slotIndexOutOfRange(index)
        }
        var updated = rackConfiguration
        updated.slots[index].wetDryMix = mix
        try replaceRackConfiguration(updated)
    }

    func setOpaqueFullState(
        _ state: Data?,
        slot index: Int
    ) throws {
        guard rackConfiguration.slots.indices.contains(index) else {
            throw AudioUnitRackError.slotIndexOutOfRange(index)
        }
        var updated = rackConfiguration
        let slotID = updated.slots[index].id
        let component = updated.slots[index].component
        updated.slots[index].opaqueFullState = state
        updated.slots[index].bypassed = true
        probesBySlotID.removeValue(forKey: slotID)
        offlineReportsBySlotID.removeValue(forKey: slotID)
        try replaceRackConfiguration(updated)
        if let component {
            refreshLifecycle(for: component)
        }
    }

    func probe(
        component identity: AudioUnitComponentIdentity,
        format: AudioUnitRackProcessingFormat,
        using backend: any AudioUnitHostProbeBackend
    ) async {
        guard let descriptor = descriptor(for: identity) else {
            lastErrorDescription =
                AudioUnitRackError.componentNotDiscovered(identity)
                    .localizedDescription
            return
        }

        let compatibility = descriptor.compatibility(for: format)
        guard compatibility.compatible else {
            let reason: AudioUnitQuarantineReason
            if !descriptor.sandboxSafe {
                reason = .sandboxUnsafe
            } else if !descriptor.supports(channelCount: format.channelCount) {
                reason = .unsupportedChannelLayout
            } else {
                reason = .validationFailed
            }
            let description = compatibility.reasons.joined(separator: " ")
            quarantineComponent(
                identity,
                reason: reason,
                description: description
            )
            return
        }

        lifecycleByComponent[identity] = .probing
        let slotFormat = format.slotFormat(for: descriptor)
        do {
            let result = try await backend.probe(
                component: descriptor,
                format: slotFormat
            )
            guard result.component == identity else {
                throw AudioUnitRackError.probeFormatMismatch(identity)
            }
            try result.validate(for: slotFormat)
            probesByComponent[identity] = result

            var updated = rackConfiguration
            for index in updated.slots.indices
            where updated.slots[index].component == identity {
                updated.slots[index].recordProbe(result)
                probesBySlotID[updated.slots[index].id] = result
            }
            try updated.validate()
            rackConfiguration = updated
            quarantine.clear(component: identity)
            lifecycleByComponent[identity] = .prepared
            lastErrorDescription = nil
        } catch {
            if recordRateRefusal(error, component: identity) { return }
            let reason = Self.quarantineReason(for: error)
            quarantineComponent(
                identity,
                reason: reason,
                description: error.localizedDescription
            )
        }
    }

    /// True when `error` is a rate refusal that was recorded as a per-rate bypass (flag on).
    private func recordRateRefusal(
        _ error: Error,
        component identity: AudioUnitComponentIdentity
    ) -> Bool {
        guard rateAdaptEnabled,
              case AudioUnitOfflinePreparationError
                .unsupportedSampleRate(_, let rate) = error else {
            return false
        }
        rateRefusals[identity, default: []].insert(rate)
        offlineReportsBySlotID = offlineReportsBySlotID.filter {
            $0.value.component != identity
                || abs($0.value.format.sampleRate - rate) >= 0.5
        }
        refreshLifecycle(for: identity)
        lastErrorDescription = nil
        return true
    }

    /// Note for a slot whose plug-in refuses `sampleRate`, for the rack row and diagnostics.
    func rateRefusalNote(
        forSlot index: Int,
        sampleRate: Double
    ) -> String? {
        guard rackConfiguration.slots.indices.contains(index),
              let component = rackConfiguration.slots[index].component,
              AudioUnitRateRefusal.contains(
                  rateRefusals[component],
                  sampleRate
              ) else { return nil }
        return AudioUnitRateRefusal.message(rate: sampleRate)
    }

    func prepareSlotOffline(
        _ index: Int,
        format: AudioUnitRackProcessingFormat,
        using backend: any AudioUnitOfflinePreparing
    ) async {
        guard rackConfiguration.slots.indices.contains(index) else {
            lastErrorDescription =
                AudioUnitRackError.slotIndexOutOfRange(index)
                    .localizedDescription
            return
        }
        let slot = rackConfiguration.slots[index]
        guard let identity = slot.component,
              let descriptor = descriptor(for: identity) else {
            lastErrorDescription = slot.component.map {
                AudioUnitRackError.componentNotDiscovered($0)
                    .localizedDescription
            } ?? AudioUnitRackError.slotIndexOutOfRange(index)
                .localizedDescription
            return
        }

        do {
            try AudioUnitOpaqueStateCodec.validate(slot.opaqueFullState)
        } catch {
            quarantineComponent(
                identity,
                reason: Self.quarantineReason(for: error),
                description: error.localizedDescription
            )
            return
        }

        let compatibility = descriptor.compatibility(for: format)
        guard compatibility.compatible else {
            let reason: AudioUnitQuarantineReason
            if !descriptor.sandboxSafe {
                reason = .sandboxUnsafe
            } else if !descriptor.supports(channelCount: format.channelCount) {
                reason = .unsupportedChannelLayout
            } else {
                reason = .validationFailed
            }
            quarantineComponent(
                identity,
                reason: reason,
                description: compatibility.reasons.joined(separator: " ")
            )
            return
        }

        lifecycleByComponent[identity] = .probing
        do {
            let report = try await backend.prepare(
                component: descriptor,
                format: format.slotFormat(for: descriptor),
                restoringState: slot.opaqueFullState
            )
            try report.validate()
            guard report.component == identity else {
                throw AudioUnitOfflinePreparationError
                    .componentIdentityMismatch
            }

            var updated = rackConfiguration
            let current = updated.slots[index]
            guard current.id == slot.id,
                  current.component == identity else {
                throw AudioUnitOfflinePreparationError
                    .componentIdentityMismatch
            }
            updated.slots[index].recordProbe(report.probe)
            if let state = report.capturedFullState {
                updated.slots[index].opaqueFullState = state
            }
            updated.slots[index].bypassed = true
            try updated.validate()

            rackConfiguration = updated
            probesByComponent[identity] = report.probe
            probesBySlotID[slot.id] = report.probe
            offlineReportsBySlotID[slot.id] = report
            quarantine.clear(component: identity)
            lifecycleByComponent[identity] = .prepared
            lastErrorDescription = nil
        } catch {
            if recordRateRefusal(error, component: identity) { return }
            quarantineComponent(
                identity,
                reason: Self.quarantineReason(for: error),
                description: error.localizedDescription
            )
        }
    }

    func offlinePreparationReport(
        forSlot index: Int
    ) -> AudioUnitOfflinePreparationReport? {
        guard rackConfiguration.slots.indices.contains(index) else {
            return nil
        }
        return offlineReportsBySlotID[
            rackConfiguration.slots[index].id
        ]
    }

    func quarantineComponent(
        _ identity: AudioUnitComponentIdentity,
        reason: AudioUnitQuarantineReason,
        description: String,
        at date: Date = Date()
    ) {
        probesByComponent.removeValue(forKey: identity)
        let affectedSlotIDs = rackConfiguration.slots.compactMap {
            $0.component == identity ? $0.id : nil
        }
        for slotID in affectedSlotIDs {
            probesBySlotID.removeValue(forKey: slotID)
            offlineReportsBySlotID.removeValue(forKey: slotID)
        }
        quarantine.recordFailure(
            component: identity,
            reason: reason,
            description: description,
            at: date
        )

        var updated = rackConfiguration
        for index in updated.slots.indices
        where updated.slots[index].component == identity {
            updated.slots[index].bypassed = true
        }
        rackConfiguration = updated
        lifecycleByComponent[identity] = .quarantined
        lastErrorDescription = description
    }

    func clearQuarantine(
        _ identity: AudioUnitComponentIdentity
    ) {
        quarantine.clear(component: identity)
        if descriptor(for: identity) != nil {
            // Quarantine invalidates any prior preparation. Clearing it only
            // returns the component to discovery; a fresh probe is mandatory.
            lifecycleByComponent[identity] = .discovered
        } else {
            lifecycleByComponent.removeValue(forKey: identity)
        }
        lastErrorDescription = nil
    }

    func makeMutationCandidate(
        applying mutation: AudioUnitRackMutation,
        format: AudioUnitRackProcessingFormat,
        using backend: any AudioUnitOfflinePreparing =
            SystemAudioUnitOfflinePreparationBackend()
    ) async throws -> AudioUnitRackMutationCandidate {
        try format.validate()
        scan(format: format)

        var configuration = try configuration(
            byApplying: mutation
        )
        var reports: [
            UUID: AudioUnitOfflinePreparationReport
        ] = [:]
        var slotProbes: [
            UUID: AudioUnitProbeResult
        ] = [:]

        for index in configuration.slots.indices {
            let slot = configuration.slots[index]
            guard let component = slot.component else {
                continue
            }

            do {
                try AudioUnitOpaqueStateCodec.validate(
                    slot.opaqueFullState
                )
            } catch {
                throw AudioUnitRackMutationError
                    .candidatePreparationFailed(
                        slot: index,
                        reason: error.localizedDescription
                    )
            }

            if let existing = offlineReportsBySlotID[slot.id],
               existing.format == format.slotFormat(for: descriptor(for: component)),
               existing.component == component,
               existing.capturedFullState == slot.opaqueFullState {
                reports[slot.id] = existing
                slotProbes[slot.id] = existing.probe
                configuration.slots[index].recordProbe(
                    existing.probe
                )
                continue
            }

            guard !slot.bypassed,
                  !quarantine.isQuarantined(component),
                  let descriptor = descriptor(for: component),
                  descriptor.compatibility(for: format).compatible else {
                continue
            }

            do {
                let report = try await backend.prepare(
                    component: descriptor,
                    format: format.slotFormat(for: descriptor),
                    restoringState: slot.opaqueFullState
                )
                try report.validate()
                guard report.component == component else {
                    throw AudioUnitOfflinePreparationError
                        .componentIdentityMismatch
                }

                configuration.slots[index].recordProbe(
                    report.probe
                )
                if let captured = report.capturedFullState {
                    configuration.slots[index].opaqueFullState =
                        captured
                }
                reports[slot.id] = report
                slotProbes[slot.id] = report.probe
            } catch {
                throw AudioUnitRackMutationError
                    .candidatePreparationFailed(
                        slot: index,
                        reason: error.localizedDescription
                    )
            }
        }

        try configuration.validate()
        let plan = try AudioUnitRackPreparationPlanner().prepare(
            configuration: configuration,
            descriptors: discoveredComponents,
            probes: [],
            slotProbes: slotProbes,
            quarantine: quarantine,
            format: format,
            rateRefusals: rateRefusals
        )

        var buildSlots: [AudioUnitLiveRackBuildSlot] = []
        buildSlots.reserveCapacity(configuration.slots.count)
        for (index, slot) in configuration.slots.enumerated() {
            let execution = plan.slots[index]
            let report = reports[slot.id]
            if execution.mode == .process, report == nil {
                throw AudioUnitLiveRackBuildError
                    .missingPreparedSlot(index)
            }
            buildSlots.append(AudioUnitLiveRackBuildSlot(
                slotIndex: index,
                slot: slot,
                execution: execution,
                descriptor: slot.component.flatMap {
                    descriptor(for: $0)
                },
                offlineReport: report
            ))
        }

        let runtime = try await AudioUnitLiveRackRuntime.build(
            format: format,
            plan: plan,
            slots: buildSlots
        )

        return AudioUnitRackMutationCandidate(
            configuration: configuration,
            format: format,
            plan: plan,
            reportsBySlotID: reports,
            runtime: runtime
        )
    }

    func commitMutationCandidate(
        _ candidate: AudioUnitRackMutationCandidate
    ) throws {
        try candidate.configuration.validate()
        rackConfiguration = candidate.configuration
        offlineReportsBySlotID = candidate.reportsBySlotID
        probesBySlotID = candidate.reportsBySlotID.mapValues {
            $0.probe
        }

        probesByComponent.removeAll(keepingCapacity: true)
        for report in candidate.reportsBySlotID.values {
            probesByComponent[report.component] = report.probe
        }

        var nextLifecycle: [
            AudioUnitComponentIdentity:
                AudioUnitComponentLifecycleState
        ] = [:]
        for descriptor in discoveredComponents {
            let identity = descriptor.identity
            if quarantine.isQuarantined(identity) {
                nextLifecycle[identity] = .quarantined
            } else if probesByComponent[identity] != nil {
                nextLifecycle[identity] = .prepared
            } else {
                nextLifecycle[identity] = .discovered
            }
        }
        lifecycleByComponent = nextLifecycle
        lastErrorDescription = nil

        attachFaultMonitoring(
            to: candidate.runtime,
            includeExistingFaults: true
        )
    }

    private func configuration(
        byApplying mutation: AudioUnitRackMutation
    ) throws -> AudioUnitRackConfiguration {
        var updated = rackConfiguration

        func requireSlot(_ index: Int) throws {
            guard updated.slots.indices.contains(index) else {
                throw AudioUnitRackMutationError
                    .slotIndexOutOfRange(index)
            }
        }

        switch mutation {
        case .install(
            let component,
            let slot,
            let initiallyBypassed
        ):
            try requireSlot(slot)
            guard let descriptor = descriptor(for: component) else {
                throw AudioUnitRackMutationError
                    .componentNotDiscovered(component)
            }
            let id = updated.slots[slot].id
            updated.slots[slot] = AudioUnitRackSlotState(
                id: id,
                component: component,
                displayName: descriptor.name,
                manufacturerName: descriptor.manufacturerName,
                bypassed: initiallyBypassed,
                wetDryMix: 1
            )

        case .append(
            let component,
            let initiallyBypassed
        ):
            guard updated.slots.count
                    < AudioUnitRackConfiguration.maximumSlotCount else {
                throw AudioUnitRackMutationError.rackFull(
                    maximum: AudioUnitRackConfiguration.maximumSlotCount
                )
            }
            guard let descriptor = descriptor(for: component) else {
                throw AudioUnitRackMutationError
                    .componentNotDiscovered(component)
            }
            updated.slots.append(
                AudioUnitRackSlotState(
                    component: component,
                    displayName: descriptor.name,
                    manufacturerName: descriptor.manufacturerName,
                    bypassed: initiallyBypassed,
                    wetDryMix: 1
                )
            )

        case .replaceConfiguration(let configuration):
            try configuration.validate()
            updated = configuration

        case .remove(let slot):
            try requireSlot(slot)
            let id = updated.slots[slot].id
            updated.slots[slot] =
                AudioUnitRackSlotState(id: id)

        case .move(let from, let to):
            try requireSlot(from)
            guard updated.slots.indices.contains(to) else {
                throw AudioUnitRackMutationError
                    .destinationSlotIndexOutOfRange(to)
            }
            if from != to {
                let moved = updated.slots.remove(at: from)
                updated.slots.insert(moved, at: to)
            }

        case .setBypassed(let slot, let bypassed):
            try requireSlot(slot)
            updated.slots[slot].bypassed = bypassed

        case .setWetDryMix(let slot, let mix):
            try requireSlot(slot)
            updated.slots[slot].wetDryMix = mix

        case .setOpaqueFullState(let slot, let state):
            try requireSlot(slot)
            updated.slots[slot].opaqueFullState = state

        case .setChannelMode(let slot, let mode):
            try requireSlot(slot)
            updated.slots[slot].channelMode =
                mode == .frontLeftRight ? nil : mode
        }

        try updated.validate()
        return updated
    }

    func prepareActiveSlotsForLive(
        format: AudioUnitRackProcessingFormat,
        using backend: any AudioUnitOfflinePreparing =
            SystemAudioUnitOfflinePreparationBackend()
    ) async {
        scan(format: format)
        for index in rackConfiguration.slots.indices {
            let slot = rackConfiguration.slots[index]
            guard let component = slot.component,
                  !slot.bypassed,
                  !quarantine.isQuarantined(component),
                  !AudioUnitRateRefusal.contains(
                      rateRefusals[component],
                      format.sampleRate
                  ) else {
                continue
            }

            if let report = offlineReportsBySlotID[slot.id],
               report.format == format.slotFormat(for: descriptor(for: component)),
               report.component == component,
               report.capturedFullState == slot.opaqueFullState {
                continue
            }

            await prepareSlotOffline(
                index,
                format: format,
                using: backend
            )
        }
    }

    func makeLiveRackRuntime(
        format: AudioUnitRackProcessingFormat
    ) async throws -> AudioUnitLiveRackRuntime? {
        let plan = try executionPlan(for: format)
        var buildSlots: [AudioUnitLiveRackBuildSlot] = []
        buildSlots.reserveCapacity(rackConfiguration.slots.count)

        for (index, slot) in rackConfiguration.slots.enumerated() {
            let execution = plan.slots[index]
            let descriptor = slot.component.flatMap {
                descriptor(for: $0)
            }
            let report = offlineReportsBySlotID[slot.id]
            if execution.mode == .process {
                guard report != nil else {
                    throw AudioUnitLiveRackBuildError
                        .missingPreparedSlot(index)
                }
            }
            buildSlots.append(AudioUnitLiveRackBuildSlot(
                slotIndex: index,
                slot: slot,
                execution: execution,
                descriptor: descriptor,
                offlineReport: report
            ))
        }

        do {
            let runtime = try await AudioUnitLiveRackRuntime.build(
                format: format,
                plan: plan,
                slots: buildSlots
            )
            attachFaultMonitoring(
                to: runtime,
                includeExistingFaults: false
            )
            return runtime
        } catch let error as AudioUnitLiveRackBuildError {
            if let slotIndex = Self.liveBuildFailureSlot(error),
               rackConfiguration.slots.indices.contains(slotIndex),
               let component =
                    rackConfiguration.slots[slotIndex].component {
                quarantineComponent(
                    component,
                    reason: Self.quarantineReason(
                        forLiveBuildError: error
                    ),
                    description: error.localizedDescription
                )
            }
            throw error
        }
    }

    /// E33 S23: the clipboard for Copy settings and Paste settings. Held here so it survives a Content Preset switch.
    @Published var settingsClipboard: AudioUnitSettingsClipboard?
    /// The rack the transport is rendering, for the live editor. Weak: the engine owns it.
    private weak var liveRackRuntime: AudioUnitLiveRackRuntime?

    /// E33 S23: the live edit target for `slotIndex`, or nil when that slot is not being rendered.
    func liveEditTarget(
        slotIndex: Int,
        sampleRate: Double
    ) -> (target: AUAudioUnitEditTarget, renderedLatencyFrames: Int)? {
        guard let stage = liveRackRuntime?.processStage(forSlot: slotIndex),
              rackConfiguration.slots.indices.contains(slotIndex),
              stage.component == rackConfiguration.slots[slotIndex].component else { return nil }
        return (
            AUAudioUnitEditTarget(audioUnit: stage.liveAudioUnit, sampleRate: sampleRate, stage: stage),
            stage.latencyFrames
        )
    }

    /// E33 S24: each rendered plug-in's load since the last call, by slot id. Empty when nothing is rendering.
    func takeLoadReadings() -> [UUID: AudioUnitLoadReading] {
        guard let runtime = liveRackRuntime else { return [:] }
        let byIndex = runtime.takeLoadReadings()
        var result: [UUID: AudioUnitLoadReading] = [:]
        for (index, reading) in byIndex where rackConfiguration.slots.indices.contains(index) {
            let slot = rackConfiguration.slots[index]
            if let stage = runtime.processStage(forSlot: index), stage.component == slot.component {
                result[slot.id] = reading
            }
        }
        return result
    }

    private var registrationObserver: NSObjectProtocol?
    private var rescanPending = false
    private(set) var registrationRescanCount = 0

    /// E33 S24: scan again when macOS reports that installed Audio Units changed. The Scan button stays. A change that
    /// arrives during a scan runs one more scan after it, so the catalog never misses the last change.
    func startWatchingRegistrations(
        center: NotificationCenter = .default,
        name: Notification.Name = AVAudioUnitComponentManager.registrationsChangedNotification,
        format: @escaping @MainActor @Sendable () -> AudioUnitRackProcessingFormat?
    ) {
        stopWatchingRegistrations(center: center)
        registrationObserver = center.addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.rescanAfterRegistrationChange(format: format())
            }
        }
    }

    func stopWatchingRegistrations(center: NotificationCenter = .default) {
        if let registrationObserver { center.removeObserver(registrationObserver) }
        registrationObserver = nil
    }

    func rescanAfterRegistrationChange(format: AudioUnitRackProcessingFormat?) async {
        if scanInFlight {
            rescanPending = true
            return
        }
        registrationRescanCount += 1
        await refresh(format: format)
        while rescanPending {
            rescanPending = false
            registrationRescanCount += 1
            await refresh(format: format)
        }
    }

    private func attachFaultMonitoring(
        to runtime: AudioUnitLiveRackRuntime?,
        includeExistingFaults: Bool
    ) {
        liveRackRuntime = runtime
        runtime?.startFaultMonitoring(
            includeExistingFaults: includeExistingFaults
        ) { [weak self] fault in
            guard let component = fault.component else { return }
            let processStopped = fault.reason == N60AudioUnitLiveRackFaultRenderStatus
                && AudioUnitLoadingPolicy.separateProcessEnabled
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.quarantineComponent(
                    component,
                    reason: processStopped ? .processStopped : .runtimeFailure,
                    description: processStopped
                        ? AudioUnitLoadingPolicy.processStoppedDescription
                        : fault.description
                )
            }
        }
    }

    func executionPlan(
        for format: AudioUnitRackProcessingFormat
    ) throws -> AudioUnitRackExecutionPlan {
        try AudioUnitRackPreparationPlanner().prepare(
            configuration: rackConfiguration,
            descriptors: discoveredComponents,
            probes: Array(probesByComponent.values),
            slotProbes: probesBySlotID,
            quarantine: quarantine,
            format: format,
            rateRefusals: rateRefusals
        )
    }

    func probeResult(
        for identity: AudioUnitComponentIdentity
    ) -> AudioUnitProbeResult? {
        probesByComponent[identity]
    }

    func probeResult(
        forSlot index: Int
    ) -> AudioUnitProbeResult? {
        guard rackConfiguration.slots.indices.contains(index) else {
            return nil
        }
        return probesBySlotID[rackConfiguration.slots[index].id]
    }

    private func refreshLifecycle(
        for identity: AudioUnitComponentIdentity
    ) {
        if quarantine.isQuarantined(identity) {
            lifecycleByComponent[identity] = .quarantined
            return
        }
        let prepared = rackConfiguration.slots.contains {
            $0.component == identity
                && probesBySlotID[$0.id] != nil
        }
        lifecycleByComponent[identity] = prepared
            ? .prepared
            : .discovered
        if !prepared {
            probesByComponent.removeValue(forKey: identity)
        }
    }

    private static func liveBuildFailureSlot(
        _ error: AudioUnitLiveRackBuildError
    ) -> Int? {
        switch error {
        case .missingPreparedSlot(let slot),
             .preparedStateChanged(let slot),
             .componentUnavailable(let slot),
             .liveInstantiationFailed(let slot, _),
             .liveFormatFailed(let slot, _),
             .liveResourceAllocationFailed(let slot, _),
             .liveInvalidLatency(let slot, _),
             .liveInvalidTail(let slot, _),
             .liveLatencyChanged(let slot, _, _),
             .liveTailChanged(let slot, _, _),
             .stageFaultGateAllocationFailed(let slot):
            return slot
        case .invalidExecutionPlan,
             .delayMemoryBudgetExceeded,
             .scratchAllocationFailed,
             .faultLatchAllocationFailed:
            return nil
        }
    }

    private static func quarantineReason(
        forLiveBuildError error: AudioUnitLiveRackBuildError
    ) -> AudioUnitQuarantineReason {
        switch error {
        case .liveInvalidLatency,
             .liveLatencyChanged:
            return .invalidLatency
        case .liveInvalidTail,
             .liveTailChanged:
            return .invalidTail
        case .liveResourceAllocationFailed,
             .liveFormatFailed,
             .stageFaultGateAllocationFailed:
            return .renderResourceFailure
        case .liveInstantiationFailed,
             .componentUnavailable:
            return .instantiationFailed
        case .missingPreparedSlot,
             .preparedStateChanged,
             .invalidExecutionPlan:
            return .validationFailed
        case .delayMemoryBudgetExceeded,
             .scratchAllocationFailed,
             .faultLatchAllocationFailed:
            return .renderResourceFailure
        }
    }

    private static func quarantineReason(
        for error: Error
    ) -> AudioUnitQuarantineReason {
        if let offlineError =
            error as? AudioUnitOfflinePreparationError {
            switch offlineError {
            case .stateDecodeFailed,
                 .stateRestoreFailed,
                 .stateCaptureFailed,
                 .stateTooLarge:
                return .stateRestoreFailure
            case .latencyChangedAcrossReset:
                return .invalidLatency
            case .tailChangedAcrossReset:
                return .invalidTail
            case .unsupportedSampleRate,
                 .renderResourceAllocationFailed,
                 .renderBlockUnavailable,
                 .renderResourcesNotReleased:
                return .renderResourceFailure
            case .renderFailed,
                 .invalidOfflineRender,
                 .nonFiniteOutput:
                return .runtimeFailure
            case .incompatibleComponent:
                return .unsupportedChannelLayout
            case .instantiationFailed,
                 .componentIdentityMismatch,
                 .missingInputBus,
                 .missingOutputBus,
                 .formatConfigurationFailed:
                return .instantiationFailed
            }
        }

        guard let rackError = error as? AudioUnitRackError else {
            return .instantiationFailed
        }
        switch rackError {
        case .invalidProbeLatency:
            return .invalidLatency
        case .invalidProbeTail:
            return .invalidTail
        case .probeFormatMismatch, .insufficientMaximumFrames:
            return .renderResourceFailure
        default:
            return .instantiationFailed
        }
    }
}
