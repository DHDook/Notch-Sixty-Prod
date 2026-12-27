import Foundation

enum EQChannelMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case linked
    case independent
    case midSide

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .linked: return "Linked"
        case .independent: return "Independent"
        case .midSide: return "Mid/Side"
        }
    }
}

enum EQEditChannel: String, CaseIterable, Identifiable, Codable, Sendable {
    case linked
    case left
    case right
    case mid
    case side

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .linked: return "Linked"
        case .left: return "Left"
        case .right: return "Right"
        case .mid: return "Mid"
        case .side: return "Side"
        }
    }
}

struct StereoEQConfiguration: Equatable, Codable, Sendable {
    static let bandGainRange = -24.0...24.0

    var channelMode: EQChannelMode
    var editChannel: EQEditChannel
    var phaseMode: EQPhaseMode
    var bypassed: Bool
    var linkedBands: [EQBand]
    var leftBands: [EQBand]
    var rightBands: [EQBand]
    var midBands: [EQBand]
    var sideBands: [EQBand]
    var independentSeeded: Bool
    var midSideSeeded: Bool
    /// E33 S20 (G39): one extra band list per speaker group on a wide session, keyed by layout and group
    /// (`EQChannelGroups.swift`). Absent in older profiles and not written while empty; a stereo session ignores it.
    var groupBandLists: [String: [EQBand]] = [:]
    /// E33 S27 (G52): the linear-phase FIR's length (`EQLinearPhaseLength.swift`). Only the Linear phase mode reads it.
    /// Absent in older profiles (they load at 21 ms) and not written while it is the default.
    var linearPhaseLength: EQLinearPhaseLength = .default
    /// E33 S20 part 2: the group list the page is editing ("<layout>/<group>", `EQChannelGroups.swift`), or nil for the
    /// session's own lists ("All"). Page state, never stored and ignored by `==`, so choosing a group republishes nothing.
    var editGroupKey: String?

    /// Everything but `editGroupKey`. A new stored property must be added here (`EQChannelGroupTests` checks the rule).
    static func == (l: StereoEQConfiguration, r: StereoEQConfiguration) -> Bool {
        l.channelMode == r.channelMode && l.editChannel == r.editChannel && l.phaseMode == r.phaseMode
            && l.bypassed == r.bypassed && l.linkedBands == r.linkedBands && l.leftBands == r.leftBands
            && l.rightBands == r.rightBands && l.midBands == r.midBands && l.sideBands == r.sideBands
            && l.independentSeeded == r.independentSeeded && l.midSideSeeded == r.midSideSeeded
            && l.groupBandLists == r.groupBandLists && l.linearPhaseLength == r.linearPhaseLength
    }

    private enum CodingKeys: String, CodingKey {
        case channelMode, editChannel, phaseMode, bypassed, linkedBands, leftBands, rightBands, midBands, sideBands
        case independentSeeded, midSideSeeded, groupBandLists, linearPhaseLength
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channelMode = try c.decode(EQChannelMode.self, forKey: .channelMode)
        editChannel = try c.decode(EQEditChannel.self, forKey: .editChannel)
        phaseMode = try c.decode(EQPhaseMode.self, forKey: .phaseMode)
        bypassed = try c.decode(Bool.self, forKey: .bypassed)
        linkedBands = try c.decode([EQBand].self, forKey: .linkedBands)
        leftBands = try c.decode([EQBand].self, forKey: .leftBands)
        rightBands = try c.decode([EQBand].self, forKey: .rightBands)
        midBands = try c.decode([EQBand].self, forKey: .midBands)
        sideBands = try c.decode([EQBand].self, forKey: .sideBands)
        independentSeeded = try c.decode(Bool.self, forKey: .independentSeeded)
        midSideSeeded = try c.decode(Bool.self, forKey: .midSideSeeded)
        groupBandLists = try c.decodeIfPresent([String: [EQBand]].self, forKey: .groupBandLists) ?? [:]
        linearPhaseLength = try c.decodeIfPresent(EQLinearPhaseLength.self, forKey: .linearPhaseLength) ?? .default
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(channelMode, forKey: .channelMode)
        try c.encode(editChannel, forKey: .editChannel)
        try c.encode(phaseMode, forKey: .phaseMode)
        try c.encode(bypassed, forKey: .bypassed)
        try c.encode(linkedBands, forKey: .linkedBands)
        try c.encode(leftBands, forKey: .leftBands)
        try c.encode(rightBands, forKey: .rightBands)
        try c.encode(midBands, forKey: .midBands)
        try c.encode(sideBands, forKey: .sideBands)
        try c.encode(independentSeeded, forKey: .independentSeeded)
        try c.encode(midSideSeeded, forKey: .midSideSeeded)
        if !groupBandLists.isEmpty { try c.encode(groupBandLists, forKey: .groupBandLists) }
        if linearPhaseLength != .default { try c.encode(linearPhaseLength, forKey: .linearPhaseLength) }
    }

    init(
        channelMode: EQChannelMode = .linked,
        editChannel: EQEditChannel = .linked,
        phaseMode: EQPhaseMode = .minimumPhase,
        bypassed: Bool = false,
        linkedBands: [EQBand] = [],
        leftBands: [EQBand] = [],
        rightBands: [EQBand] = [],
        midBands: [EQBand] = [],
        sideBands: [EQBand] = [],
        independentSeeded: Bool = false,
        midSideSeeded: Bool = false
    ) {
        self.channelMode = channelMode
        switch channelMode {
        case .linked:
            self.editChannel = .linked
        case .independent:
            self.editChannel = editChannel == .right ? .right : .left
        case .midSide:
            self.editChannel = editChannel == .side ? .side : .mid
        }
        self.phaseMode = phaseMode
        self.bypassed = bypassed
        self.linkedBands = linkedBands
        self.leftBands = leftBands
        self.rightBands = rightBands
        self.midBands = midBands
        self.sideBands = sideBands
        self.independentSeeded = independentSeeded
        self.midSideSeeded = midSideSeeded
    }

    /// The list the page edits: the chosen group's, or the session's own.
    var editableBands: [EQBand] {
        if let editGroupKey { return groupBandLists[editGroupKey] ?? [] }
        return sessionEditableBands
    }

    /// The session's list for the lane being edited, whatever group is chosen.
    var sessionEditableBands: [EQBand] {
        switch channelMode {
        case .linked:
            return linkedBands
        case .independent:
            return editChannel == .right ? rightBands : leftBands
        case .midSide:
            return editChannel == .side ? sideBands : midBands
        }
    }

    var enabledBandCount: Int {
        switch channelMode {
        case .linked:
            return linkedBands.lazy.filter(\.enabled).count
        case .independent:
            return leftBands.lazy.filter(\.enabled).count + rightBands.lazy.filter(\.enabled).count
        case .midSide:
            return midBands.lazy.filter(\.enabled).count + sideBands.lazy.filter(\.enabled).count
        }
    }

    mutating func setChannelMode(_ mode: EQChannelMode) {
        guard channelMode != mode else { return }
        if mode == .independent && !independentSeeded {
            leftBands = linkedBands
            rightBands = linkedBands
            independentSeeded = true
        }
        if mode == .midSide && !midSideSeeded {
            midBands = linkedBands
            sideBands = linkedBands
            midSideSeeded = true
        }
        channelMode = mode
        switch mode {
        case .linked: editChannel = .linked
        case .independent: editChannel = editChannel == .right ? .right : .left
        case .midSide: editChannel = editChannel == .side ? .side : .mid
        }
    }

    mutating func setEditChannel(_ channel: EQEditChannel) {
        switch channelMode {
        case .linked:
            editChannel = .linked
        case .independent:
            editChannel = channel == .right ? .right : .left
        case .midSide:
            editChannel = channel == .side ? .side : .mid
        }
    }

    mutating func replaceEditableBands(_ bands: [EQBand]) {
        if let editGroupKey {
            if bands.isEmpty { groupBandLists.removeValue(forKey: editGroupKey) } else { groupBandLists[editGroupKey] = bands }
            return
        }
        switch channelMode {
        case .linked:
            linkedBands = bands
        case .independent:
            if editChannel == .right {
                rightBands = bands
            } else {
                leftBands = bands
            }
        case .midSide:
            if editChannel == .side {
                sideBands = bands
            } else {
                midBands = bands
            }
        }
    }

    mutating func updateEditableBand(_ band: EQBand) {
        var bands = editableBands
        guard let index = bands.firstIndex(where: { $0.id == band.id }) else { return }
        bands[index] = band
        replaceEditableBands(bands)
    }

    mutating func removeEditableBand(id: UUID) {
        var bands = editableBands
        bands.removeAll { $0.id == id }
        replaceEditableBands(bands)
    }

    private func validatedEnabledBands(_ bands: [EQBand], sampleRate: Double) throws -> [EQBand] {
        guard bands.count <= EQConfiguration.maximumBandCount else {
            throw EQConfigurationError.tooManyBands(bands.count)
        }
        var result: [EQBand] = []
        result.reserveCapacity(bands.count)
        for (index, band) in bands.enumerated() where band.enabled {
            if try EQBandRules.validate(band, index: index, sampleRate: sampleRate) {
                result.append(band)
            }
        }
        return result
    }

    private func dynamicBoostDB(in bands: [EQBand]) -> Double {
        bands.lazy
            .filter { $0.enabled && $0.type.supportsDynamicEQ && $0.dynamic.enabled }
            .reduce(0.0) { partial, band in
                let dynamic = band.dynamic
                let boost = dynamic.direction == .cutOnly ? 0.0 : max(0.0, dynamic.maxBoostDB)
                return partial + boost
            }
    }

    /// What Automatic Headroom reserves for the EQ, before its limit and without the loudness contour's boost.
    private func automaticHeadroomForEQDB(dynamics: DynamicsConfiguration, groupRoleCodes: [UInt32] = []) -> Double {
        guard dynamics.automaticHeadroom.enabled else { return 0 }

        func channelBoost(_ bands: [EQBand]) -> Double {
            bands.lazy.filter(\.enabled).reduce(0.0) { partial, band in
                if band.type == .fir {
                    return partial + (band.firKernel?.conservativeBoostDB ?? 0.0)
                }
                return partial + max(0.0, band.gainDB)
            }
        }
        let staticBoost: Double
        if bypassed {
            staticBoost = 0
        } else {
            switch channelMode {
            case .linked: staticBoost = channelBoost(linkedBands)
            case .independent: staticBoost = max(channelBoost(leftBands), channelBoost(rightBands))
            case .midSide: staticBoost = max(channelBoost(midBands), channelBoost(sideBands))
            }
        }

        let dynamicBoost: Double
        if bypassed {
            dynamicBoost = 0
        } else {
            switch channelMode {
            case .linked:
                dynamicBoost = dynamicBoostDB(in: linkedBands)
            case .independent:
                dynamicBoost = max(dynamicBoostDB(in: leftBands), dynamicBoostDB(in: rightBands))
            case .midSide:
                dynamicBoost = max(dynamicBoostDB(in: midBands), dynamicBoostDB(in: sideBands))
            }
        }
        // E33 S20 (G85): a speaker group's boost rides on top of the session curve on that group's lanes.
        return staticBoost + dynamicBoost + groupStaticBoostDB(roleCodes: groupRoleCodes)
    }

    /// Built in place in the heap graph snapshot (E23 G114: no 24 KB copy on the caller's stack).
    private func makeDomainDynamicEQSnapshot(sampleRate: Double, into snapshot: inout N60DynamicEQSnapshot) throws {
        N60DynamicEQSnapshotInitBypassed(&snapshot, sampleRate)
        let domain: N60DynamicEQDomain
        switch channelMode {
        case .linked: domain = N60DynamicEQDomainLinkedStereo
        case .independent: domain = N60DynamicEQDomainDualMono
        case .midSide: domain = N60DynamicEQDomainMidSide
        }
        guard N60DynamicEQSnapshotSetDomain(&snapshot, domain) else {
            throw DynamicsConfigurationError.invalidDynamicEQ
        }

        func compileLane(_ source: [EQBand], lane: N60DynamicEQLane) throws -> Int {
            let validated = try validatedEnabledBands(source, sampleRate: sampleRate)
            let dynamicBands = validated.filter { $0.dynamic.enabled }
            var outputIndex: UInt32 = 0
            for (sourceIndex, band) in dynamicBands.enumerated() {
                guard let shape = band.type.dynamicEQShape else {
                    throw EQConfigurationError.invalidBand(index: sourceIndex)
                }
                let dynamic = band.dynamic
                guard N60DynamicEQSnapshotSetBandForLane(
                    &snapshot, sampleRate, lane, outputIndex, true, shape,
                    band.frequencyHz, Float(band.q), 0,
                    Float(dynamic.thresholdDB), Float(dynamic.ratio), Float(dynamic.rangeDB),
                    Float(dynamic.attackMs), Float(dynamic.releaseMs), dynamic.direction.cType,
                    Float(dynamic.boostThresholdDB), Float(dynamic.boostRatio), Float(dynamic.maxBoostDB),
                    dynamic.detectorMode.cType, Float(dynamic.rmsWindowMs)
                ) else {
                    throw EQConfigurationError.invalidBand(index: sourceIndex)
                }
                outputIndex += 1
            }
            return Int(outputIndex)
        }

        let count: Int
        switch channelMode {
        case .linked:
            count = try compileLane(linkedBands, lane: N60DynamicEQLanePrimary)
        case .independent:
            let primaryCount = try compileLane(leftBands, lane: N60DynamicEQLanePrimary)
            let secondaryCount = try compileLane(rightBands, lane: N60DynamicEQLaneSecondary)
            count = primaryCount + secondaryCount
        case .midSide:
            let primaryCount = try compileLane(midBands, lane: N60DynamicEQLanePrimary)
            let secondaryCount = try compileLane(sideBands, lane: N60DynamicEQLaneSecondary)
            count = primaryCount + secondaryCount
        }
        guard N60DynamicEQSnapshotSetEnabled(&snapshot, !bypassed && count > 0) else {
            throw DynamicsConfigurationError.invalidDynamicEQ
        }
    }

    private func publishMinimumPhaseBand(
        _ band: EQBand,
        into graph: inout N60DSPGraphSnapshot,
        renderIndex: inout UInt32,
        channelMask: UInt8? = nil
    ) throws {
        if band.type == .fir { return }
        for section in try band.compiledSections(sampleRate: graph.sampleRate) {
            let compiledCapacity = UInt32(EQConfiguration.maximumBandCount * 2 * Int(N60_MAX_EQ_COMPILED_SECTIONS_PER_BAND))
            guard renderIndex < compiledCapacity else {
                throw EQConfigurationError.invalidBand(index: Int(renderIndex))
            }
            let ok: Bool
            if let channelMask {
                ok = N60DSPGraphSnapshotSetEQPreparedBandForChannels(
                    &graph, renderIndex, channelMask, section.type,
                    section.frequencyHz, section.gainDB, section.q,
                    section.coefficients, true
                )
            } else {
                ok = N60DSPGraphSnapshotSetEQPreparedBand(
                    &graph, renderIndex, section.type,
                    section.frequencyHz, section.gainDB, section.q,
                    section.coefficients, true
                )
            }
            guard ok else { throw EQConfigurationError.invalidBand(index: Int(renderIndex)) }
            renderIndex += 1
        }
    }

    private func mixedPhaseSourceSections(
        _ bands: [EQBand],
        sampleRate: Double
    ) throws -> [N60BiquadBandSnapshot] {
        var source: [N60BiquadBandSnapshot] = []
        for band in try validatedEnabledBands(bands, sampleRate: sampleRate) {
            if band.type == .fir { continue }
            if band.type == .allPass { throw EQConfigurationError.allPassRequiresMinimumPhase }
            source.append(contentsOf: try band.compiledSections(sampleRate: sampleRate))
        }
        return source
    }

    private func appendMixedPhaseCorrection(
        for bands: [EQBand],
        sampleRate: Double,
        into graph: inout N60DSPGraphSnapshot,
        renderIndex: inout UInt32,
        channelMask: UInt8? = nil
    ) throws {
        let source = try mixedPhaseSourceSections(bands, sampleRate: sampleRate)
        var design = N60MixedPhaseDesignInfo()
        let designed = source.withUnsafeBufferPointer { buffer in
            N60MixedPhaseDesign(sampleRate, buffer.baseAddress, UInt32(buffer.count), &design)
        }
        guard designed else { throw EQConfigurationError.mixedPhaseDesignFailed }
        let userCapacity = EQConfiguration.maximumBandCount * 2 * Int(N60_MAX_EQ_COMPILED_SECTIONS_PER_BAND)
        let totalCapacity = UInt32(userCapacity + 12)
        for correctionIndex in 0..<design.sectionCount {
            let section = N60MixedPhaseDesignSectionAt(&design, correctionIndex)
            guard renderIndex < totalCapacity else { throw EQConfigurationError.mixedPhaseDesignFailed }
            let ok: Bool
            if let channelMask {
                ok = N60DSPGraphSnapshotSetEQPreparedBandForChannels(
                    &graph, renderIndex, channelMask, section.type,
                    section.frequencyHz, section.gainDB, section.q,
                    section.coefficients, true
                )
            } else {
                ok = N60DSPGraphSnapshotSetEQPreparedBand(
                    &graph, renderIndex, section.type,
                    section.frequencyHz, section.gainDB, section.q,
                    section.coefficients, true
                )
            }
            guard ok else { throw EQConfigurationError.mixedPhaseDesignFailed }
            renderIndex += 1
        }
        graph.mixedPhaseCorrectionSectionCount += design.sectionCount
    }

    var requiresEQFIRProgram: Bool {
        guard !bypassed else { return false }
        if phaseMode == .linearPhase { return true }
        let activeBanks: [[EQBand]]
        switch channelMode {
        case .linked: activeBanks = [linkedBands]
        case .independent: activeBanks = [leftBands, rightBands]
        case .midSide: activeBanks = [midBands, sideBands]
        }
        return activeBanks.contains { bands in
            bands.contains { $0.enabled && $0.type == .fir }
        }
    }

    func firKernels(for channel: EQEditChannel, sampleRate: Double) throws -> [EQFIRKernel] {
        let source: [EQBand]
        switch channelMode {
        case .linked: source = linkedBands
        case .independent: source = channel == .right ? rightBands : leftBands
        case .midSide: source = channel == .side ? sideBands : midBands
        }
        let bands = try validatedEnabledBands(source, sampleRate: sampleRate)
        return try bands.compactMap { band in
            guard band.type == .fir else { return nil }
            guard let kernel = band.firKernel else { throw EQConfigurationError.firKernelRequired }
            try kernel.validate(for: sampleRate)
            return kernel
        }
    }

    /// Builds the stereo graph snapshot in heap storage (E23 G114: never as a value on the caller's stack).
    func makeGraphSnapshotStorage(
        sampleRate: Double,
        gainConfiguration: DSPGainConfiguration,
        bassManagementConfiguration: BassManagementConfiguration,
        dynamicsConfiguration: DynamicsConfiguration = DynamicsConfiguration(),
        playbackConfiguration: PlaybackControlConfiguration,
        masterGainLinear: Float = 1.0,
        dynamicsExtrasEnabled: Bool = FeatureFlags.isEnabledProcessWide(.dynamicsExtras),
        groupRoleCodes: [UInt32] = []
    ) throws -> DSPGraphSnapshotStorage {
        guard bassManagementConfiguration.frequencyHz.isFinite,
              BassManagementConfiguration.frequencyRange.contains(bassManagementConfiguration.frequencyHz) else {
            throw BassManagementConfigurationError.invalidFrequency(bassManagementConfiguration.frequencyHz)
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

        var compiledDynamics = dynamicsConfiguration
        // EQ-band dynamics are compiled below into a domain-aware realtime snapshot.
        // Keep the older standalone DynamicEQConfiguration empty so it cannot
        // accidentally create a second shared layer.
        compiledDynamics.dynamicEQ = DynamicEQConfiguration()
        // E38 S27: the Mono switch is the core's true-mono stereo mode (the Dynamics page's own setting returns when it is off).
        if playbackConfiguration.monoOutput { compiledDynamics.stereoMode = .trueMono }

        // The snapshot is filled in place through its heap address (E23 G114).
        func fill(_ graph: inout N60DSPGraphSnapshot) throws {
            graph.inputGainLinear = DSPGainConfiguration.linearGain(forDB: gainConfiguration.inputPreampDB)
            let balance = playbackConfiguration.balanceLinearGains
            let reserves = dynamicsConfiguration.automaticHeadroom.enabled && !playbackConfiguration.globalBypassed
            let maxReserveDB = reserves ? dynamicsConfiguration.automaticHeadroom.maxAttenuationDB : 0
            let eqReserveDB = reserves
                ? automaticHeadroomForEQDB(dynamics: dynamicsConfiguration, groupRoleCodes: groupRoleCodes) : 0
            // E30 S7 (G14): the seat level the contour goes by is that of the programme as this graph plays it.
            let balanceDB = [Double(balance.left), Double(balance.right)].map(n60_measure_gain_to_db)
            compiledDynamics.loudnessContour.countGraphGain(
                gainConfiguration.inputPreampDB + gainConfiguration.headroomAttenuationDB + gainConfiguration.outputGainDB
                    + n60_measure_power_mean_db(balanceDB, UInt64(balanceDB.count)),
                masterGainLinear: masterGainLinear, otherReserveDB: eqReserveDB, maxReserveDB: maxReserveDB)
            let automaticHeadroomDB = min(maxReserveDB, eqReserveDB + (reserves
                ? compiledDynamics.loudnessContour.contourHeadroomDB(masterGainLinear: masterGainLinear) : 0))
            graph.headroomGainLinear = DSPGainConfiguration.linearGain(
                forDB: gainConfiguration.headroomAttenuationDB - automaticHeadroomDB)
            graph.outputGainLinear = DSPGainConfiguration.linearGain(forDB: gainConfiguration.outputGainDB)
            graph.masterGainLinear = masterGainLinear
            graph.balanceGainLeftLinear = balance.left
            graph.balanceGainRightLinear = balance.right
            guard N60DSPGraphSnapshotSetSpeakerCrossfeed(
                &graph,
                playbackConfiguration.speakerCrossfeedAmount,
                playbackConfiguration.speakerCrossfeedEnabled
            ) else {
                throw PlaybackControlConfigurationError.invalidSpeakerCrossfeed(
                    playbackConfiguration.speakerCrossfeedAmount
                )
            }
            graph.bypassed = playbackConfiguration.globalBypassed
            graph.imageStageHeld = playbackConfiguration.monoOutput || playbackConfiguration.monoStageHeld
            graph.auditionMode = playbackConfiguration.auditionMode.cType
            guard N60DSPGraphSnapshotSetInterChannelDelay(&graph, playbackConfiguration.interChannelDelayMs) else {
                throw PlaybackControlConfigurationError.invalidInterChannelDelay(playbackConfiguration.interChannelDelayMs)
            }
            graph.eqBypassed = bypassed
            graph.eqMidSideMode = channelMode == .midSide
            N60DSPGraphSnapshotClearEQ(&graph)

            if phaseMode != .linearPhase && !bypassed && !graph.bypassed {
                var renderIndex: UInt32 = 0
                switch channelMode {
                case .linked:
                    for band in try validatedEnabledBands(linkedBands, sampleRate: sampleRate) {
                        if phaseMode == .mixedPhase && band.type == .allPass {
                            throw EQConfigurationError.allPassRequiresMinimumPhase
                        }
                        try publishMinimumPhaseBand(band, into: &graph, renderIndex: &renderIndex)
                    }
                    if phaseMode == .mixedPhase {
                        graph.mixedPhaseEnabled = true
                        try appendMixedPhaseCorrection(
                            for: linkedBands, sampleRate: sampleRate,
                            into: &graph, renderIndex: &renderIndex
                        )
                    }
                case .independent:
                    for band in try validatedEnabledBands(leftBands, sampleRate: sampleRate) {
                        if phaseMode == .mixedPhase && band.type == .allPass {
                            throw EQConfigurationError.allPassRequiresMinimumPhase
                        }
                        try publishMinimumPhaseBand(
                            band, into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_LEFT)
                        )
                    }
                    for band in try validatedEnabledBands(rightBands, sampleRate: sampleRate) {
                        if phaseMode == .mixedPhase && band.type == .allPass {
                            throw EQConfigurationError.allPassRequiresMinimumPhase
                        }
                        try publishMinimumPhaseBand(
                            band, into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_RIGHT)
                        )
                    }
                    if phaseMode == .mixedPhase {
                        graph.mixedPhaseEnabled = true
                        try appendMixedPhaseCorrection(
                            for: leftBands, sampleRate: sampleRate,
                            into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_LEFT)
                        )
                        try appendMixedPhaseCorrection(
                            for: rightBands, sampleRate: sampleRate,
                            into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_RIGHT)
                        )
                    }
                case .midSide:
                    for band in try validatedEnabledBands(midBands, sampleRate: sampleRate) {
                        if phaseMode == .mixedPhase && band.type == .allPass {
                            throw EQConfigurationError.allPassRequiresMinimumPhase
                        }
                        try publishMinimumPhaseBand(
                            band, into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_LEFT)
                        )
                    }
                    for band in try validatedEnabledBands(sideBands, sampleRate: sampleRate) {
                        if phaseMode == .mixedPhase && band.type == .allPass {
                            throw EQConfigurationError.allPassRequiresMinimumPhase
                        }
                        try publishMinimumPhaseBand(
                            band, into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_RIGHT)
                        )
                    }
                    if phaseMode == .mixedPhase {
                        graph.mixedPhaseEnabled = true
                        try appendMixedPhaseCorrection(
                            for: midBands, sampleRate: sampleRate,
                            into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_LEFT)
                        )
                        try appendMixedPhaseCorrection(
                            for: sideBands, sampleRate: sampleRate,
                            into: &graph, renderIndex: &renderIndex,
                            channelMask: UInt8(N60_EQ_CHANNEL_RIGHT)
                        )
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
            try compiledDynamics.makeSnapshot(sampleRate: sampleRate, into: &graph.dynamics)
            try makeDomainDynamicEQSnapshot(sampleRate: sampleRate, into: &graph.dynamics.dynamicEQ)
            graph.protection = try compiledDynamics.makeProtectionSnapshot(sampleRate: sampleRate)
            let denoiserLatency = graph.dynamics.spectralDenoiser.enabled
                ? UInt64(graph.dynamics.spectralDenoiser.latencyFrames)
                : 0
            let protectionLatency = UInt64(DynamicsSoundFixes.protectionLatencyFrames(graph.protection, sampleRate: sampleRate))
            // E28 S7d (G33): the compressor and multiband lookahead are program-path latency the core reports; counting them here
            // keeps the hand-over alignment and the processing-off pad equal to the graph's own figure.
            let dynamicsLookahead = UInt64(DynamicsLatency.programFrames(
                compiledDynamics, sampleRate: sampleRate, flagOn: dynamicsExtrasEnabled))
            let totalLatency = UInt64(graph.latencyFrames) + denoiserLatency + protectionLatency + dynamicsLookahead
            guard totalLatency < UInt64(N60_MAX_AUDITION_DELAY_FRAMES) else {
                throw DynamicsConfigurationError.invalidOversampling
            }
            graph.latencyFrames = UInt32(totalLatency)
        }
        let storage = DSPGraphSnapshotStorage(unityAt: sampleRate)
        try fill(&storage.value)
        return storage
    }

    func linearPhaseBands(for channel: EQEditChannel, sampleRate: Double) throws -> [EQLinearPhaseBand] {
        let source: [EQBand]
        switch channelMode {
        case .linked:
            source = linkedBands
        case .independent:
            source = channel == .right ? rightBands : leftBands
        case .midSide:
            source = channel == .side ? sideBands : midBands
        }
        let bands = try validatedEnabledBands(source, sampleRate: sampleRate)
        guard !bands.contains(where: { $0.type == .allPass }) else {
            throw EQConfigurationError.allPassRequiresMinimumPhase
        }
        var result: [EQLinearPhaseBand] = []
        result.reserveCapacity(bands.count * 2)
        for (index, band) in bands.enumerated() {
            do {
                for section in try band.compiledSections(sampleRate: sampleRate) {
                    result.append(EQLinearPhaseBand(
                        type: section.type, frequencyHz: section.frequencyHz, gainDB: section.gainDB, q: section.q,
                        preparedCoefficients: section.coefficients, deviation: section.linkwitzDeviationValues))
                }
            } catch {
                throw EQConfigurationError.invalidBand(index: index)
            }
        }
        return result
    }
}

enum FIRUpdatePolicy {
    static func isRawBypassed(_ playback: PlaybackControlConfiguration) -> Bool {
        playback.globalBypassed
    }

    static func shouldPrepareLinearPhase(
        stereoEQ: StereoEQConfiguration,
        playback: PlaybackControlConfiguration
    ) -> Bool {
        !isRawBypassed(playback)
            && stereoEQ.phaseMode == .linearPhase
            && !stereoEQ.bypassed
    }

    static func shouldPrepareEQFIR(
        stereoEQ: StereoEQConfiguration,
        playback: PlaybackControlConfiguration
    ) -> Bool {
        !isRawBypassed(playback) && stereoEQ.requiresEQFIRProgram
    }

    static func shouldPrepareRoomCorrection(
        roomCorrection: RoomCorrectionConfiguration,
        playback: PlaybackControlConfiguration
    ) -> Bool {
        !isRawBypassed(playback) && roomCorrection.isActiveOnStereoKernel
    }

    static func shouldPrepareSpeakerIR(
        speakerIR: SpeakerIRConfiguration,
        playback: PlaybackControlConfiguration
    ) -> Bool {
        !isRawBypassed(playback) && speakerIR.enabled
    }
}

enum MasterVolumeControlMode: String, Equatable, Sendable {
    case softwareDSP
    case device
}

struct MasterVolumeDeviceCapabilities: Equatable, Sendable {
    var volumeReadable = false
    var volumeWritable = false
    var muteReadable = false
    var muteWritable = false

    static let softwareOnly = MasterVolumeDeviceCapabilities()

    var controlMode: MasterVolumeControlMode {
        volumeReadable && volumeWritable ? .device : .softwareDSP
    }

    var usesDeviceMute: Bool {
        muteReadable && muteWritable
    }
}

/// How far one intercepted volume-key press moves the software master volume.
/// Control plane only (main thread); never read on the audio callback.
enum MasterVolumeKeyStep: Equatable, Sendable {
    /// 1/denominator of the slider's range per press.
    case fraction(denominator: Int)
    /// A fixed change in attenuation on the software taper. Presses land on
    /// whole multiples of the step (−1, −2 … or −0.5, −1 …), up to 0 dB.
    case decibels(Double)

    /// The lowest level a dB step lands on; one more press down is silence,
    /// and the first press up from silence returns here.
    static let decibelFloor = -80.0

    var isValid: Bool {
        switch self {
        case .fraction(let denominator): return [16, 32, 64].contains(denominator)
        case .decibels(let step): return step.isFinite && step > 0 && step <= 12
        }
    }

    /// E16 S2: a quarter of this step, for Option-Shift presses.
    var quartered: MasterVolumeKeyStep {
        switch self {
        case .fraction(let denominator): return .fraction(denominator: denominator * 4)
        case .decibels(let step): return .decibels(step / 4)
        }
    }

    /// The level after one press up (`direction` 1) or down (−1).
    func level(afterPress direction: Double, from level: Double) -> Double {
        let range = MasterVolumeConfiguration.levelRange
        switch self {
        case .fraction(let denominator):
            return min(max(level + direction / Double(denominator), range.lowerBound), range.upperBound)
        case .decibels(let step):
            // The tolerance keeps a level already on the grid from snapping
            // to itself after the level ↔ dB round trip.
            let tolerance = 1e-6
            guard let current = MasterVolumeConfiguration.softwareTaperDB(forLevel: level) else {
                return direction > 0
                    ? MasterVolumeConfiguration.level(forSoftwareTaperDB: Self.decibelFloor)
                    : range.lowerBound
            }
            if direction > 0 {
                let target = max(
                    (((current + tolerance) / step).rounded(.up)) * step,
                    Self.decibelFloor
                )
                return MasterVolumeConfiguration.level(forSoftwareTaperDB: min(target, 0))
            }
            let target = (((current - tolerance) / step).rounded(.down)) * step
            guard target >= Self.decibelFloor - tolerance else { return range.lowerBound }
            return MasterVolumeConfiguration.level(forSoftwareTaperDB: target)
        }
    }
}

struct MasterVolumeConfiguration: Equatable, Sendable {
    static let levelRange = 0.0...1.0
    /// Software volume follows perceived loudness (Stevens' power law: loudness
    /// in sones doubles per +10 dB). The slider position is relative loudness,
    /// so gain = level^(1 / (2 log10 2)) ≈ level^1.661, i.e. 10 dB per halving
    /// of the position: 50% ≈ −10 dB (half as loud), 25% ≈ −20 dB, 75% ≈
    /// −4.2 dB. A 1/16 key step is ≈ 0.9 dB near full scale and coarser toward
    /// silence, like a console fader. Device-mode outputs use the driver's own
    /// volume scalar and are unaffected.
    static let softwareTaperExponent = n60_measure_volume_taper_exponent()
    /// The cubic taper (gain = level³) used before the loudness taper. Saved
    /// levels written under it are converted through their dB value.
    static let legacyCubicTaperExponent = 3.0

    var level: Double = 1.0
    var muted = false

    static func softwareTaperGain(forLevel level: Double) -> Double {
        n60_measure_volume_taper_gain(level)
    }

    /// The slider level whose taper gives `decibels` (≤ 0), the inverse of
    /// `softwareTaperDB`: level = 10^(dB / (20 × exponent)).
    static func level(forSoftwareTaperDB decibels: Double) -> Double {
        n60_measure_volume_taper_level(decibels)
    }

    /// Attenuation shown beside the percentage, nil at silence.
    static func softwareTaperDB(forLevel level: Double) -> Double? {
        let gain = softwareTaperGain(forLevel: level)
        guard gain > 0 else { return nil }
        return n60_measure_gain_to_db(gain)
    }

    /// Bottom of the dB-linear fader, the same floor the dB key steps use.
    static let decibelFaderFloor = MasterVolumeKeyStep.decibelFloor

    /// Fader position (0…1) for `level` on the dB-linear fader shown in the
    /// dB step modes: position is linear in dB, as on a DAW fader, from
    /// `decibelFaderFloor` at the bottom to 0 dB at the top; silence is 0.
    /// Only the slider mapping changes, so a level keeps its gain when the
    /// step mode changes.
    static func decibelFaderPosition(forLevel level: Double) -> Double {
        guard let decibels = softwareTaperDB(forLevel: level) else { return 0 }
        return min(max(1 - decibels / decibelFaderFloor, 0), 1)
    }

    /// The inverse of `decibelFaderPosition`: position 0 is silence.
    static func level(forDecibelFaderPosition position: Double) -> Double {
        guard position.isFinite, position > 0 else { return 0 }
        return level(forSoftwareTaperDB: decibelFaderFloor * (1 - min(position, 1)))
    }

    func softwareGain(for capabilities: MasterVolumeDeviceCapabilities) -> Float {
        let volumeGain = capabilities.controlMode == .device
            ? 1.0
            : Self.softwareTaperGain(forLevel: level)
        let muteGain = muted && !capabilities.usesDeviceMute ? 0.0 : 1.0
        return Float(volumeGain * muteGain)
    }
}

/// Per-output persistence for the software (DSP) master volume. Device-mode
/// outputs own their volume in hardware and are never stored here.
protocol MasterVolumePersisting: AnyObject {
    /// The volume to restore when this output is first synchronized, or nil to
    /// keep the current in-memory configuration.
    func restoredSoftwareVolume(forOutputUID uid: String) -> MasterVolumeConfiguration?
    func storeSoftwareVolume(_ configuration: MasterVolumeConfiguration, forOutputUID uid: String)
    /// E39 S8: whether a volume was ever stored for this output, as opposed to the first-use level.
    func hasStoredSoftwareVolume(forOutputUID uid: String) -> Bool
}

extension MasterVolumePersisting {
    func hasStoredSoftwareVolume(forOutputUID uid: String) -> Bool { restoredSoftwareVolume(forOutputUID: uid) != nil }
}

final class UserDefaultsMasterVolumeStore: MasterVolumePersisting {
    /// Level used the first time a software-volume output is seen: −18 dB
    /// (≈ 29% on the loudness taper), never full scale into an amplifier that
    /// has no volume control of its own.
    static let firstUseSoftwareLevel = MasterVolumeConfiguration.level(forSoftwareTaperDB: -18)
    static let defaultsKey = "audio.masterVolume.softwareByOutputUID"
    /// Marks an entry saved under the loudness taper. Entries without it were
    /// saved under the cubic taper and are converted at the same dB, so an
    /// update never makes playback louder.
    static let taperKey = "taper"
    static let loudnessTaperValue = "loudness"

    /// The loudness-taper level giving the same gain a cubic-taper level gave.
    static func loudnessLevel(fromCubicLevel level: Double) -> Double {
        guard level > 0 else { return 0 }
        let decibels = n60_measure_power_law_db(level, MasterVolumeConfiguration.legacyCubicTaperExponent)
        return MasterVolumeConfiguration.level(forSoftwareTaperDB: decibels)
    }

    let defaults: UserDefaults

    init(defaults: UserDefaults = ProductProcessEnvironment.preferences) {
        self.defaults = defaults
    }

    func hasStoredSoftwareVolume(forOutputUID uid: String) -> Bool {
        defaults.dictionary(forKey: Self.defaultsKey)?[uid] != nil
    }

    func restoredSoftwareVolume(forOutputUID uid: String) -> MasterVolumeConfiguration? {
        guard let entry = defaults.dictionary(forKey: Self.defaultsKey)?[uid] as? [String: Any],
              let level = entry["level"] as? Double,
              level.isFinite,
              MasterVolumeConfiguration.levelRange.contains(level) else {
            return MasterVolumeConfiguration(level: Self.firstUseSoftwareLevel, muted: false)
        }
        let isLoudness = entry[Self.taperKey] as? String == Self.loudnessTaperValue
        return MasterVolumeConfiguration(
            level: isLoudness ? level : Self.loudnessLevel(fromCubicLevel: level),
            muted: entry["muted"] as? Bool ?? false
        )
    }

    func storeSoftwareVolume(_ configuration: MasterVolumeConfiguration, forOutputUID uid: String) {
        guard configuration.level.isFinite,
              MasterVolumeConfiguration.levelRange.contains(configuration.level) else { return }
        var entries = defaults.dictionary(forKey: Self.defaultsKey) ?? [:]
        entries[uid] = [
            "level": configuration.level,
            "muted": configuration.muted,
            Self.taperKey: Self.loudnessTaperValue,
        ]
        defaults.set(entries, forKey: Self.defaultsKey)
    }
}

enum MasterVolumeConfigurationError: Error, LocalizedError, Equatable {
    case invalidLevel(Double)

    var errorDescription: String? {
        switch self {
        case .invalidLevel(let level):
            return "Master volume \(level) is outside the supported 0...1 range."
        }
    }
}

extension PlaybackControlConfiguration {
    /// True when a playback/image control would change the signal. Disabled
    /// controls are inert even when their parameters differ from defaults.
    /// Global bypass is reported separately.
    var hasActiveImageProcessing: Bool {
        abs(balance) > 1.0e-9
            || monoOutput
            || (speakerCrossfeedEnabled && speakerCrossfeedAmount > 0)
            || abs(interChannelDelayMs) > 1.0e-9
            || auditionMode != .processed
    }
}

enum AuditionMode: String, CaseIterable, Identifiable, Sendable {
    case processed
    case reference

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .processed: return "Processed"
        case .reference: return "Reference"
        }
    }

    var cType: N60AuditionMode {
        switch self {
        case .processed: return N60AuditionModeProcessed
        case .reference: return N60AuditionModeReference
        }
    }
}

struct PlaybackControlConfiguration: Equatable, Sendable {
    static let balanceRange = -1.0...1.0
    static let speakerCrossfeedRange = 0.0...0.5
    static let interChannelDelayRange = -20.0...20.0
    /// E14 S2: upmix strength, 0 (the input, delayed) to 1 (full spread). Default 0.5.
    static let upmixStrengthRange = 0.0...1.0
    static let defaultUpmixStrength = 0.5

    var balance: Double
    var speakerCrossfeedEnabled: Bool
    var speakerCrossfeedAmount: Double
    var interChannelDelayMs: Double
    var globalBypassed: Bool
    var auditionMode: AuditionMode
    /// E14 S2 (`e14.upmixer`): the system upmix. The builder adds the UPMIX stage only when every condition of
    /// `UnifiedGraphUpmix.plan` holds; on is a topology rebuild, strength is live.
    var upmixEnabled: Bool
    var upmixStrength: Double
    /// E38 S27: the Mono switch (`L+R` summed to half on both outputs; the core's IMAGE true-mono mode, glided over 5 ms).
    /// It runs ahead of the output gain and balance, so a balance still shifts the summed pair. Stored with the playback
    /// system state like balance.
    var monoOutput: Bool
    /// E38 S27: session-only. Once Mono has been used the graph keeps the (parked) IMAGE stage, so switching it off glides
    /// back over 5 ms instead of dropping the stage and stepping. Never stored; the graph is unchanged until Mono is first used.
    var monoStageHeld: Bool

    init(
        balance: Double = 0,
        speakerCrossfeedEnabled: Bool = false,
        speakerCrossfeedAmount: Double = 0,
        interChannelDelayMs: Double = 0,
        globalBypassed: Bool = false,
        flatAuditionEnabled: Bool = false,
        auditionMode: AuditionMode? = nil,
        upmixEnabled: Bool = false,
        upmixStrength: Double = PlaybackControlConfiguration.defaultUpmixStrength,
        monoOutput: Bool = false,
        monoStageHeld: Bool = false
    ) {
        self.balance = balance
        self.speakerCrossfeedEnabled = speakerCrossfeedEnabled
        self.speakerCrossfeedAmount = speakerCrossfeedAmount
        self.interChannelDelayMs = interChannelDelayMs
        self.globalBypassed = globalBypassed
        self.auditionMode = auditionMode ?? (flatAuditionEnabled ? .reference : .processed)
        self.upmixEnabled = upmixEnabled
        self.upmixStrength = upmixStrength
        self.monoOutput = monoOutput
        self.monoStageHeld = monoStageHeld
    }

    var flatAuditionEnabled: Bool {
        get { auditionMode == .reference }
        set { auditionMode = newValue ? .reference : .processed }
    }

    var balanceLinearGains: (left: Float, right: Float) {
        let clamped = min(max(balance, Self.balanceRange.lowerBound), Self.balanceRange.upperBound)
        if clamped < 0 {
            return (1.0, Float(1.0 + clamped))
        }
        if clamped > 0 {
            return (Float(1.0 - clamped), 1.0)
        }
        return (1.0, 1.0)
    }
}

extension PlaybackControlConfiguration {
    /// True when `other` differs from `self` in the Mono switch or its held stage and nothing else (E38 S27 part 3, G162).
    /// Such an edit puts the IMAGE stage into the graph or takes the parked stage out, so both graphs carry the same programme;
    /// an equal-power crossfade of two copies of one signal swells 3 dB, so the host uses the linear fade law for it.
    func differsOnlyInMono(from other: PlaybackControlConfiguration) -> Bool {
        guard self != other else { return false }
        var a = self
        a.monoOutput = other.monoOutput
        a.monoStageHeld = other.monoStageHeld
        return a == other
    }
}

enum PlaybackControlConfigurationError: Error, LocalizedError, Equatable {
    case invalidBalance(Double)
    case invalidSpeakerCrossfeed(Double)
    case invalidInterChannelDelay(Double)
    case invalidUpmixStrength(Double)

    var errorDescription: String? {
        switch self {
        case .invalidBalance(let value):
            return "Channel balance \(value) is outside the supported -1...+1 range."
        case .invalidSpeakerCrossfeed(let value):
            return "Speaker crossfeed \(value) is outside the supported 0...0.5 range."
        case .invalidInterChannelDelay(let value):
            return "Inter-channel delay \(value) ms is outside the supported -20...+20 ms range."
        case .invalidUpmixStrength(let value):
            return "Upmix strength \(value) is outside the supported 0...1 range."
        }
    }
}
