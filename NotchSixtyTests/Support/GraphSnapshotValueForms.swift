import Foundation
@testable import NotchSixty

// E23 G116: value forms of the big graph and dynamics snapshots, for tests on the main thread. They moved here from the
// app target so no production code can call them; the app builds and publishes the heap forms (`makeGraphSnapshotStorage`,
// `stereoTransportStartGraphStorage`, `makeSnapshot(sampleRate:into:)`). A value this size (27-553 KB) must never sit
// on a worker thread's stack.

extension EQConfiguration {
    func makeGraphSnapshot(
        sampleRate: Double,
        gainConfiguration: DSPGainConfiguration = DSPGainConfiguration(),
        bassManagementConfiguration: BassManagementConfiguration = BassManagementConfiguration()
    ) throws -> N60DSPGraphSnapshot {
        guard bands.count <= Self.maximumBandCount else {
            throw EQConfigurationError.tooManyBands(bands.count)
        }
        guard bassManagementConfiguration.frequencyHz.isFinite,
              bassManagementConfiguration.lowerFrequencyRange.contains(bassManagementConfiguration.frequencyHz) else {
            throw BassManagementConfigurationError.invalidFrequency(bassManagementConfiguration.frequencyHz)
        }
        if bassManagementConfiguration.physicalOutputMode == .triAmp {
            let upper = bassManagementConfiguration.upperFrequencyHz ?? .nan
            guard upper.isFinite, BassManagementConfiguration.speakerFrequencyRange.contains(upper),
                  upper > bassManagementConfiguration.frequencyHz, upper < sampleRate * 0.5 else {
                throw BassManagementConfigurationError.invalidUpperFrequency(upper)
            }
        }
        guard bassManagementConfiguration.subGainDB.isFinite,
              BassManagementConfiguration.subGainRange.contains(bassManagementConfiguration.subGainDB) else {
            throw BassManagementConfigurationError.invalidSubGain(bassManagementConfiguration.subGainDB)
        }
        guard bassManagementConfiguration.subPhaseAlignmentFrequencyHz.isFinite,
              BassManagementConfiguration.frequencyRange.contains(bassManagementConfiguration.subPhaseAlignmentFrequencyHz) else {
            throw BassManagementConfigurationError.invalidSubPhaseAlignmentFrequency(
                bassManagementConfiguration.subPhaseAlignmentFrequencyHz
            )
        }
        guard bassManagementConfiguration.subPhaseAlignmentQ.isFinite,
              BassManagementConfiguration.subPhaseAlignmentQRange.contains(bassManagementConfiguration.subPhaseAlignmentQ) else {
            throw BassManagementConfigurationError.invalidSubPhaseAlignmentQ(
                bassManagementConfiguration.subPhaseAlignmentQ
            )
        }

        var graph = N60DSPGraphSnapshotMakeUnity(sampleRate)
        graph.inputGainLinear = DSPGainConfiguration.linearGain(forDB: gainConfiguration.inputPreampDB)
        graph.headroomGainLinear = DSPGainConfiguration.linearGain(forDB: gainConfiguration.headroomAttenuationDB)
        graph.outputGainLinear = DSPGainConfiguration.linearGain(forDB: gainConfiguration.outputGainDB)
        graph.eqBypassed = bypassed
        N60DSPGraphSnapshotClearEQ(&graph)

        if phaseMode != .linearPhase && !bypassed {
            var renderIndex: UInt32 = 0
            var mixedSource: [N60BiquadBandSnapshot] = []
            for (modelIndex, band) in bands.enumerated() where band.enabled {
                if phaseMode == .mixedPhase && band.type == .allPass {
                    throw EQConfigurationError.allPassRequiresMinimumPhase
                }
                guard try EQBandRules.validate(band, index: modelIndex, sampleRate: sampleRate) else { continue }
                for section in try band.compiledSections(sampleRate: sampleRate) {
                    let compiledCapacity = UInt32(EQConfiguration.maximumBandCount * 2 * Int(N60_MAX_EQ_COMPILED_SECTIONS_PER_BAND))
                    guard renderIndex < compiledCapacity,
                          N60DSPGraphSnapshotSetEQPreparedBand(
                            &graph, renderIndex, section.type, section.frequencyHz,
                            section.gainDB, section.q, section.coefficients, true
                          ) else {
                        throw EQConfigurationError.invalidBand(index: modelIndex)
                    }
                    if phaseMode == .mixedPhase && section.type != N60BiquadFilterTypeAllPass {
                        mixedSource.append(section)
                    }
                    renderIndex += 1
                }
            }

            if phaseMode == .mixedPhase {
                var design = N60MixedPhaseDesignInfo()
                let designed = mixedSource.withUnsafeBufferPointer { buffer in
                    N60MixedPhaseDesign(sampleRate, buffer.baseAddress, UInt32(buffer.count), &design)
                }
                guard designed else { throw EQConfigurationError.mixedPhaseDesignFailed }
                graph.mixedPhaseEnabled = true
                graph.mixedPhaseCorrectionSectionCount = design.sectionCount
                let totalCapacity = UInt32(EQConfiguration.maximumBandCount * 2 * Int(N60_MAX_EQ_COMPILED_SECTIONS_PER_BAND) + 12)
                for correctionIndex in 0..<design.sectionCount {
                    let section = N60MixedPhaseDesignSectionAt(&design, correctionIndex)
                    guard renderIndex < totalCapacity,
                          N60DSPGraphSnapshotSetEQPreparedBand(
                            &graph, renderIndex, section.type, section.frequencyHz,
                            section.gainDB, section.q, section.coefficients, true
                          ) else {
                        throw EQConfigurationError.mixedPhaseDesignFailed
                    }
                    renderIndex += 1
                }
            }
        }

        if phaseMode != .linearPhase && !bypassed {
            let dynamicBands = bands.filter { $0.enabled && $0.type == .peaking && $0.dynamic.enabled }
            if !dynamicBands.isEmpty {
                guard N60DynamicsSnapshotSetDynamicEQEnabled(&graph.dynamics, true) else {
                    throw DynamicsConfigurationError.invalidDynamicEQ
                }
                for (index, band) in dynamicBands.enumerated() {
                    let dynamic = band.dynamic
                    guard N60DynamicsSnapshotSetDynamicEQBand(
                        &graph.dynamics,
                        sampleRate,
                        UInt32(index),
                        true,
                        band.frequencyHz,
                        Float(band.q),
                        0.0,
                        Float(dynamic.thresholdDB),
                        Float(dynamic.ratio),
                        Float(dynamic.rangeDB),
                        Float(dynamic.attackMs),
                        Float(dynamic.releaseMs),
                        dynamic.direction.cType,
                        Float(dynamic.boostThresholdDB),
                        Float(dynamic.boostRatio),
                        Float(dynamic.maxBoostDB),
                        dynamic.detectorMode.cType,
                        Float(dynamic.rmsWindowMs)
                    ) else {
                        throw EQConfigurationError.invalidBand(index: index)
                    }
                }
            }
        }

        guard N60DSPGraphSnapshotSetCrossover(
            &graph,
            bassManagementConfiguration.frequencyHz,
            bassManagementConfiguration.topology.cType,
            bassManagementConfiguration.monitorMode.cType,
            DSPGainConfiguration.linearGain(forDB: bassManagementConfiguration.subGainDB),
            bassManagementConfiguration.subPolarityInverted,
            bassManagementConfiguration.enabled
        ) else {
            throw BassManagementConfigurationError.graphDesignFailed
        }
        guard N60DSPGraphSnapshotSetSubPhaseAlignment(
            &graph,
            bassManagementConfiguration.subPhaseAlignmentFrequencyHz,
            bassManagementConfiguration.subPhaseAlignmentQ,
            bassManagementConfiguration.subPhaseAlignmentEnabled
        ) else {
            throw BassManagementConfigurationError.graphDesignFailed
        }
        return graph
    }
}

extension StereoEQConfiguration {
    /// The stereo graph snapshot as a value, for tests and checks on the main thread. A value this size (about 137 KB)
    /// must not sit on a worker thread's stack: the app publishes `makeGraphSnapshotStorage` (E23 G114).
    func makeGraphSnapshot(
        sampleRate: Double,
        gainConfiguration: DSPGainConfiguration,
        bassManagementConfiguration: BassManagementConfiguration,
        dynamicsConfiguration: DynamicsConfiguration = DynamicsConfiguration(),
        playbackConfiguration: PlaybackControlConfiguration,
        masterGainLinear: Float = 1.0,
        dynamicsExtrasEnabled: Bool = FeatureFlags.isEnabledProcessWide(.dynamicsExtras),
        groupRoleCodes: [UInt32] = []
    ) throws -> N60DSPGraphSnapshot {
        try makeGraphSnapshotStorage(
            sampleRate: sampleRate, gainConfiguration: gainConfiguration,
            bassManagementConfiguration: bassManagementConfiguration, dynamicsConfiguration: dynamicsConfiguration,
            playbackConfiguration: playbackConfiguration, masterGainLinear: masterGainLinear,
            dynamicsExtrasEnabled: dynamicsExtrasEnabled, groupRoleCodes: groupRoleCodes
        ).value
    }
}

extension DynamicsConfiguration {
    /// The dynamics snapshot as a value (about 27 KB), for tests, validation and the main thread.
    func makeSnapshot(sampleRate: Double) throws -> N60DynamicsSnapshot {
        var snapshot = N60DynamicsSnapshot()
        try makeSnapshot(sampleRate: sampleRate, into: &snapshot)
        return snapshot
    }
}

extension AudioIOEngine {
    /// Tests: `stereoTransportStartGraphStorage` as a value (about 137 KB; main thread only).
    func stereoTransportStartGraph(sampleRate: Double) throws -> N60DSPGraphSnapshot {
        try stereoTransportStartGraphStorage(sampleRate: sampleRate).value
    }
}
