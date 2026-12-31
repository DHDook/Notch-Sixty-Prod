import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S53 (G202, G231): Levels by ear on an output with an active crossover and on a group of devices. The setup model,
/// the profile controller and the engine are the production ones; the running session is the engine's hardware-free routed
/// one, and its graph is rendered.
@MainActor
final class SystemSetupRoutedTrimsTests: XCTestCase {
    private static let second = "e38-second-dac"
    private let flags = FeatureFlags()

    override func tearDown() async throws {
        DriverPathForTests.release()
        flags.resetOverrides()
    }

    // MARK: Fixtures

    /// A two-way stereo pair on outputs 1 to 4 of the reference interface, its tweeters guarded. Woofers sit at -6 dB and
    /// tweeters at -12 dB, so there is room to turn them up again.
    private static func twoWay() -> SpeakerRoutingConfiguration {
        func output(_ channel: UInt32) -> PhysicalOutputEndpoint {
            PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: channel)
        }
        var routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [output(0), output(1)]),
                    .init(lane: 1, name: "Right", endpoints: [output(2), output(3)])], crossoverHz: [2_000])!
        for s in routing.speakers.indices {
            routing.speakers[s].ways[0].trimDB = -6
            routing.speakers[s].ways[1].trimDB = -12
            routing.speakers[s].ways[1].limiter = RoutingLimiter(ceilingDB: -9)
            routing.speakers[s].ways[1].powerLimit = RoutingPowerLimit(levelDB: -12, timeConstantMilliseconds: 1_500)
        }
        return routing
    }

    private func rig(rate: Double = 48_000) throws -> OfflineSetupRig {
        let rig = try OfflineSetupRig(rate: rate, seats: 1, outputChannels: 4)
        try rig.profiles.replaceSelectedSystemSpeakerRouting(Self.twoWay())
        return rig
    }

    private func atLevels(_ rig: OfflineSetupRig) {
        let model = rig.model
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.chooseSimpleSpeakers(withSub: false)
        model.next()
        settle(model)
        XCTAssertEqual(model.step, .levels, model.message ?? "")
    }

    private func settle(_ model: SystemSetupFlowModel) {
        let end = Date().addingTimeInterval(20)
        while model.isChangingSetup, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(model.isChangingSetup)
    }

    @discardableResult
    private func startPlaying(
        _ rig: OfflineSetupRig, layout: OutputProgramLayout = .stereo
    ) throws -> CoreAudioNChannelTransportSession {
        let engine = rig.engine
        let output = try XCTUnwrap(engine.selectedOutputDevice)
        let routing = try XCTUnwrap(engine.speakerRoutingConfiguration)
        let plan = try routing.makeLivePlan(
            programLayout: layout, availableDevices: engine.outputDevices, sampleRate: rig.rate,
            selectedOutputUID: output.uid, bassManagementEnabled: false)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rig.rate, gainConfiguration: engine.gainConfiguration,
            bassManagementConfiguration: engine.bassManagementConfiguration)
        let labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right]
            + (layout == .stereo ? [] : [kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen])
        let descriptions = labels.map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: plan, sampleRate: rig.rate, inputs: engine.currentLiveGraphInputs)
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: output, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rig.rate, unifiedGraphConfiguration: configuration)
        try engine.installTestingNChannelSession(session)
        return session
    }

    /// The four driver outputs of the running graph; `sine` puts a tone on a program lane, every other input is silent.
    private func render(_ rig: OfflineSetupRig, seconds: Double = 0.4, sine: (lane: Int, hz: Double)? = nil) throws -> [[Float]] {
        let host = try XCTUnwrap(rig.engine.nChannelTransportSession?.unifiedGraphReadback)
        XCTAssertTrue(host.waitForDeferredBuilds())
        let frames = Int(rig.rate * seconds)
        var lanes: [[Float]] = []
        var start = 0
        while start < frames {
            let n = min(512, frames - start)
            var planar = [[Float]](repeating: [Float](repeating: 0, count: n), count: Int(host.spec.inputChannels))
            if let sine {
                for i in 0..<n { planar[sine.lane][i] = Float(0.1 * sin(2 * .pi * sine.hz * Double(start + i) / rig.rate)) }
            }
            let out = try host.processOffline(input: planar, frames: n)
            if lanes.isEmpty { lanes = [[Float]](repeating: [], count: out.count) }
            for lane in out.indices { lanes[lane] += out[lane] }
            start += n
        }
        return Array(lanes.suffix(4))
    }

    private func rmsDB(_ x: [Float]) -> Double {
        let tail = x.suffix(x.count / 2)
        let power = tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, tail.count))
        return 10 * log10(max(power, 1e-30))
    }

    /// The level of each driver: a low tone for the woofers, a high one for the tweeters.
    private func drivers(_ rig: OfflineSetupRig) throws -> [Double] {
        var levels: [Double] = []
        for output in 0..<4 {
            let sine = (lane: output / 2, hz: output % 2 == 0 ? 300.0 : 8_000.0)
            _ = try render(rig, sine: sine)
            levels.append(rmsDB(try render(rig, sine: sine)[output]))
        }
        return levels
    }

    private func trim(_ rig: OfflineSetupRig, _ role: OutputProgramRole) -> Double? {
        rig.model.speakersToTrim.first { $0.role == role }?.trimDB
    }

    private func wayTrims(_ rig: OfflineSetupRig) -> [Double] {
        rig.engine.speakerRoutingConfiguration?.speakers.filter { $0.source.kind == .program }
            .flatMap(\.ways).map(\.trimDB) ?? []
    }

    private func untrimmed(_ routing: SpeakerRoutingConfiguration?) -> SpeakerRoutingConfiguration? {
        var routing = routing
        for s in routing.map({ Array($0.speakers.indices) }) ?? [] {
            for w in routing!.speakers[s].ways.indices { routing!.speakers[s].ways[w].trimDB = 0 }
        }
        return routing
    }

    // MARK: End to end, at every rate

    func testANudgeMovesBothDriversOfThatSpeakerOnlyAndKeepsItsProtectionAtEveryRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in SignalPathFixtures.rates {
            let rig = try rig(rate: rate)
            defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            let model = rig.model
            let label = "\(rate) Hz"
            atLevels(rig)
            let session = try startPlaying(rig)
            XCTAssertFalse(model.simpleCanTrim, "\(label): a pair's own trims would not play")
            XCTAssertEqual(model.speakersToTrim.map(\.role), [.frontLeft, .frontRight], label)
            XCTAssertEqual(trim(rig, .frontLeft), -6, "\(label): the loudest driver")
            let routing = rig.engine.speakerRoutingConfiguration
            let before = try drivers(rig)

            model.playByEarTone(lane: 0)
            XCTAssertTrue(model.noiseIsPlaying, "\(label): \(model.message ?? "")")
            let toneBefore = try render(rig, seconds: 1)
            for _ in 0..<3 { model.nudgeSpeakerTrim(.frontLeft, byDB: -1) }
            XCTAssertNil(model.message, label)
            let toneAfter = try render(rig, seconds: 1)
            XCTAssertEqual(rmsDB(toneAfter[0]) - rmsDB(toneBefore[0]), -3, accuracy: 0.7, "\(label): the tone follows once")
            XCTAssertLessThan(rmsDB(toneAfter[2]), -100, "\(label): the other speaker is silent")
            model.stopNoise()

            let after = try drivers(rig)
            for output in 0..<4 {
                XCTAssertEqual(after[output] - before[output], output < 2 ? -3 : 0, accuracy: 0.1, "\(label) output \(output)")
            }
            XCTAssertEqual(wayTrims(rig), [-9, -15, -6, -12], "\(label): the drivers keep their balance")
            XCTAssertEqual(untrimmed(rig.engine.speakerRoutingConfiguration), untrimmed(routing),
                           "\(label): crossover, limiter and power limit are untouched")
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.speakerRouting, rig.engine.speakerRoutingConfiguration, label)
            XCTAssertTrue(rig.engine.nChannelTransportSession === session, "\(label): playback was not restarted")
        }
    }

    // MARK: Range

    func testATrimNeverGoesAboveZeroOrBelowTheFloor() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        atLevels(rig)
        for _ in 0..<40 { model.nudgeSpeakerTrim(.frontLeft, byDB: 1) }
        XCTAssertEqual(trim(rig, .frontLeft), 0)
        XCTAssertEqual(Array(wayTrims(rig).prefix(2)), [0, -6])
        XCTAssertFalse(try XCTUnwrap(model.speakersToTrim.first).canRaise)
        for _ in 0..<40 { model.nudgeSpeakerTrim(.frontLeft, byDB: -1) }
        XCTAssertEqual(trim(rig, .frontLeft), -24)
        XCTAssertEqual(Array(wayTrims(rig).prefix(2)), [-24, -30])
        XCTAssertFalse(try XCTUnwrap(model.speakersToTrim.first).canLower)
        XCTAssertNil(model.message)
    }

    // MARK: Cancel, Close and resume

    func testCancelAndClosePutTheDriversBackAndResumePlaysTheTrimsAgain() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for (playing, groups) in [(false, false), (true, false), (false, true), (true, true)] {
            flags.setEnabled(groups, for: .multiDAC)
            let rig = try rig()
            defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = groups
            let label = "playing \(playing), groups \(groups)"
            if playing { try startPlaying(rig) }
            let session = rig.engine.nChannelTransportSession
            let earlier = rig.engine.speakerRoutingConfiguration
            atLevels(rig)
            model.nudgeSpeakerTrim(.frontLeft, byDB: -5)
            model.nudgeSpeakerTrim(.frontRight, byDB: 2)
            let trimmed = wayTrims(rig)
            XCTAssertEqual(trimmed, [-11, -17, -4, -10], "\(label): \(model.message ?? "")")
            model.back()
            model.next()
            settle(model)
            XCTAssertEqual(wayTrims(rig), trimmed, "\(label): Speakers again keeps them")

            model.closeForLater()
            settle(model)
            XCTAssertNil(model.restoreFailure, label)
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, earlier, "\(label): Close puts the drivers back")
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.speakerRouting, earlier, label)

            model.begin(preset: .simple)
            settle(model)
            XCTAssertEqual(model.step, .levels, "\(label): \(model.message ?? "")")
            XCTAssertEqual(wayTrims(rig), trimmed, "\(label): resuming plays the trims")

            model.cancel()
            settle(model)
            XCTAssertNil(model.restoreFailure, label)
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, earlier, "\(label): Cancel too")
            XCTAssertTrue(rig.engine.nChannelTransportSession === session, label)
        }
    }

    func testADriverTurnedDownElsewhereAfterCloseIsNotUndoneByResuming() throws {
        for groups in [false, true] {
            flags.setEnabled(groups, for: .multiDAC)
            let rig = try rig()
            defer { rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = groups
            atLevels(rig)
            model.nudgeSpeakerTrim(.frontLeft, byDB: 3)
            model.closeForLater()
            settle(model)
            var elsewhere = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            elsewhere.speakers[0].ways[1].trimDB = -20
            try rig.profiles.replaceSelectedSystemSpeakerRouting(elsewhere)
            model.begin(preset: .simple)
            settle(model)
            XCTAssertEqual(Array(wayTrims(rig).prefix(2)), [-3, -20], "groups \(groups): \(model.message ?? "")")
            guard !groups else { continue }
            model.cancel()
            XCTAssertEqual(Array(wayTrims(rig).prefix(2)), [-6, -20], "Cancel does not turn it up again")
        }
    }

    private func turnDownTweeter(_ rig: OfflineSetupRig) throws {
        var elsewhere = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        elsewhere.speakers[0].ways[1].trimDB = -20
        try rig.profiles.replaceSelectedSystemSpeakerRouting(elsewhere)
    }

    func testADriverTurnedDownElsewhereDuringTheRunStaysDown() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        atLevels(rig)
        model.nudgeSpeakerTrim(.frontLeft, byDB: 3)
        try turnDownTweeter(rig)
        model.back()
        model.next()
        XCTAssertEqual(Array(wayTrims(rig).prefix(2)), [-3, -20], "Speakers again: \(model.message ?? "")")
        model.cancel()
        // With groups, Cancel puts the whole earlier setup back (E39 S6g): the level from before the run, not above it.
        let tweeter: Double = FeatureFlags().isEnabled(.multiDAC) ? -12 : -20
        XCTAssertEqual(Array(wayTrims(rig).prefix(2)), [-6, tweeter])
    }

    /// Outputs exchanged after a nudge: each driver gets its own level back, never the other one's.
    func testExchangedOutputsNeverGiveADriverTheOthersLevel() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        atLevels(rig)
        model.nudgeSpeakerTrim(.frontLeft, byDB: 3)
        var exchanged = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        let woofer = exchanged.speakers[0].ways[0].endpoint
        exchanged.speakers[0].ways[0].endpoint = exchanged.speakers[0].ways[1].endpoint
        exchanged.speakers[0].ways[1].endpoint = woofer
        let trims = try XCTUnwrap(model.choices.byEarTrims)
        let undone = SystemSetupFlowModel.undoingByEarRoutingTrims(exchanged, layout: .stereo, trims: trims)
        XCTAssertEqual(undone.speakers[0].ways.map(\.trimDB), [-6, -12])
        // Resuming: a driver that moved to another output keeps the level it has.
        XCTAssertNil(model.puttingBackByEarRoutingTrims(
            SystemSetupFlowModel.undoingByEarRoutingTrims(exchanged, layout: .stereo, trims: trims), layout: .stereo))
    }

    /// Setting an unfinished run aside, and a Cancel while another system plays, give the drivers back too.
    func testAnUnfinishedRunSetAsideAndACancelFromAnotherSystemPutTheDriversBack() throws {
        let crashed = try rig()
        defer { crashed.tearDown() }
        let earlier = crashed.engine.speakerRoutingConfiguration
        atLevels(crashed)
        crashed.model.nudgeSpeakerTrim(.frontLeft, byDB: 3)
        let reopened = SystemSetupFlowModel(
            engine: crashed.engine, profiles: crashed.profiles, microphone: crashed.microphone,
            calibration: crashed.calibration,
            sessions: SystemSetupSessionStore(directory: crashed.root.appendingPathComponent("sessions")),
            roomProjectsDirectory: crashed.root.appendingPathComponent("RoomCorrection"),
            abxDirectory: crashed.root.appendingPathComponent("ABX"), abxSwitchHold: 0)
        reopened.begin(preset: .full)
        XCTAssertEqual(crashed.engine.speakerRoutingConfiguration, earlier, reopened.message ?? "")

        let away = try rig()
        defer { away.tearDown() }
        let own = away.profiles.saveCurrentSystemProfile(named: "Speakers")
        let other = away.profiles.saveCurrentSystemProfile(named: "Desk")
        XCTAssertEqual(away.profiles.selectSystemProfile(own), .applied)
        let had = away.engine.speakerRoutingConfiguration
        atLevels(away)
        away.model.nudgeSpeakerTrim(.frontLeft, byDB: 3)
        XCTAssertEqual(away.profiles.selectSystemProfile(other), .applied)
        away.model.cancel()
        let stored = away.profiles.systemProfiles.first { $0.id == own }?.state.speakerRouting
        XCTAssertEqual(stored, had, away.model.message ?? "")
    }

    /// E39 S6c (G23): a wide routing with its own layout and no device profile. The centre lane is the third one, which
    /// stereo does not have.
    func testACancelFromAnotherSystemPutsAWideRoutingsCentreDriversBack() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        var wide = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        wide.programLayout = .fiveOne
        wide.speakers[1].source.index = 2
        let way = wide.speakers[1].ways[0]
        let record = SystemSetupByEarTrim(
            role: .frontCenter, destination: way.endpoint, trimDB: way.trimDB, isRoutedWay: true,
            driver: "\(way.name)|\(way.role?.rawValue ?? "")|\(way.highPass != nil)|\(way.lowPass != nil)",
            earlierDB: way.trimDB - 3)
        try rig.profiles.replaceSelectedSystemSpeakerRouting(wide)
        let own = rig.profiles.saveCurrentSystemProfile(named: "Speakers")
        let snapshot = rig.profiles.captureSystemState()

        XCTAssertNil(rig.model.storeEarlierSettings(
            snapshot, for: .init(id: own, name: "Speakers"), byEarTrims: [record]))

        let stored = try XCTUnwrap(rig.profiles.systemProfiles.first { $0.id == own }?.state.speakerRouting)
        XCTAssertEqual(stored.speakers[1].ways[0].trimDB, way.trimDB - 3)
        XCTAssertEqual(stored.speakers[0], wide.speakers[0])
    }

    /// E38 S54 (G235): the real Cancel of a crossover output wider than stereo on one device, from its own system and
    /// from another one, playing or not, puts the centre speaker's drivers back.
    func testCancelOfAWideCrossoverPutsTheCentreDriversBackFromItsOwnAndFromAnotherSystem() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for (away, playing) in [(false, false), (false, true), (true, false), (true, true)] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
            defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            func output(_ channel: UInt32) -> PhysicalOutputEndpoint {
                PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: channel)
            }
            var routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
                mains: [.init(lane: 0, name: "Left", endpoints: [output(0), output(1)]),
                        .init(lane: 1, name: "Right", endpoints: [output(2), output(3)]),
                        .init(lane: 2, name: "Centre", endpoints: [output(4), output(5)])], crossoverHz: [2_000]))
            for s in routing.speakers.indices {
                routing.speakers[s].ways[1].limiter = RoutingLimiter(ceilingDB: -9)
                routing.speakers[s].ways[1].powerLimit = RoutingPowerLimit(levelDB: -12, timeConstantMilliseconds: 1_500)
            }
            routing.programLayout = .threeOne  // as a wide arrangement compiles it; no driver takes the LFE lane
            try rig.profiles.replaceSelectedSystemSpeakerRouting(routing)
            let own = rig.profiles.saveCurrentSystemProfile(named: "Speakers")
            let other = rig.profiles.saveCurrentSystemProfile(named: "Desk")
            XCTAssertEqual(rig.profiles.selectSystemProfile(own), .applied)
            let earlier = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)

            let model = rig.model
            model.begin(preset: .simple)
            model.chooseOutput(uid: OfflineSetupRig.outputUID)
            model.next()
            model.next()
            settle(model)
            XCTAssertEqual(model.step, .levels, model.message ?? "")
            if playing { try startPlaying(rig, layout: .threeOne) }
            XCTAssertEqual(model.speakersToTrim.map(\.role), [.frontLeft, .frontRight, .frontCenter])
            model.nudgeSpeakerTrim(.frontCenter, byDB: -4)
            XCTAssertNil(model.message)
            XCTAssertNotEqual(rig.engine.speakerRoutingConfiguration?.speakers[2], earlier.speakers[2])

            if away { XCTAssertEqual(rig.profiles.selectSystemProfile(other), .applied) }
            model.cancel()
            settle(model)
            XCTAssertNil(model.restoreFailure)
            let back = away
                ? rig.profiles.systemProfiles.first { $0.id == own }?.state.speakerRouting
                : rig.engine.speakerRoutingConfiguration
            XCTAssertEqual(back, earlier, "away \(away), playing \(playing)")
        }
    }

    /// E39 S6c (G147), flag on: the real Cancel of a 5.1 group, from its own system and from another one, puts the
    /// centre speaker's level back.
    func testCancelOfAWideGroupPutsTheCentreBackFromItsOwnAndFromAnotherSystem() throws {
        try requireGraduated(.multiDAC)
        flags.setEnabled(true, for: .multiDAC)
        for away in [false, true] {
            let rig = try OfflineSetupRig(
                rate: 48_000, seats: 1, outputChannels: 4,
                extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil)])
            defer { rig.tearDown() }
            let group = OutputGroup(
                members: [
                    OutputGroupMember(deviceUID: OfflineSetupRig.outputUID, detectedChannelCount: 4, channelsInUse: 4),
                    OutputGroupMember(deviceUID: Self.second, detectedChannelCount: 2, channelsInUse: 2),
                ], leaderUID: OfflineSetupRig.outputUID)
            var choices = SystemSetupSpeakerChoices()
            choices.layout = .fiveOne
            choices.bass = .dspToSubOutputs
            let arrangement = SystemSetupArrangementPlanner.arrangement(
                deviceUID: OfflineSetupRig.outputUID, detectedChannelCount: 4, channelsInUse: 4, choices: choices,
                group: group)
            try SystemArrangementApplier.apply(
                arrangement, base: rig.profiles.captureSystemState(),
                topologyPreset: SystemSetupTopologyPreset.current(from: rig.profiles.captureSystemState()),
                profiles: rig.profiles, engine: rig.engine, allowsOutputGroups: true)
            let earlier = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            let own = rig.profiles.saveCurrentSystemProfile(named: "Speakers")
            let other = rig.profiles.saveCurrentSystemProfile(named: "Desk")
            XCTAssertEqual(rig.profiles.selectSystemProfile(own), .applied)

            let model = rig.model
            model.outputGroupsEnabled = true
            model.begin(preset: .simple)
            model.chooseOutput(uid: OfflineSetupRig.outputUID)
            model.next()
            model.next()
            settle(model)
            XCTAssertEqual(model.step, .levels, model.message ?? "")
            model.nudgeSpeakerTrim(.frontCenter, byDB: -4)
            XCTAssertNil(model.message)
            XCTAssertNotEqual(rig.engine.speakerRoutingConfiguration, earlier)

            if away { XCTAssertEqual(rig.profiles.selectSystemProfile(other), .applied) }
            model.cancel()
            settle(model)
            XCTAssertNil(model.restoreFailure)
            let back = away
                ? rig.profiles.systemProfiles.first { $0.id == own }?.state.speakerRouting
                : rig.engine.speakerRoutingConfiguration
            XCTAssertEqual(back, earlier, away ? "from another system" : "from its own system")
        }
    }

    // MARK: Full setup (G231)

    func testAFullSetupNeverAppliesByEarTrimsAgainAndCancelStillUndoesThem() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        atLevels(rig)
        model.nudgeSpeakerTrim(.frontLeft, byDB: -5)
        model.openFullSetup()
        // A later level (as a measured alignment sets it) is not overwritten when Speakers is applied again.
        var measured = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        measured.speakers[0].ways[0].trimDB = -2
        try rig.profiles.replaceSelectedSystemSpeakerRouting(measured)
        model.back()
        model.next()
        XCTAssertEqual(wayTrims(rig).first, -2, model.message ?? "")
        model.cancel()
        // With groups, Cancel puts the whole earlier setup back (E39 S6g), which is quieter than the later level here.
        let woofer: Double = FeatureFlags().isEnabled(.multiDAC) ? -6 : -2
        XCTAssertEqual(Array(wayTrims(rig).prefix(2)), [woofer, -12], "the nudged tweeter goes back, nothing gets louder")
    }

    // MARK: A group of devices

    func testAGroupOfDevicesHasTrimsThatCloseAndResumeKeep() throws {
        try requireGraduated(.multiDAC)
        flags.setEnabled(true, for: .multiDAC)
        let rig = try OfflineSetupRig(
            rate: 48_000, seats: 1, outputChannels: 2,
            extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil)])
        defer { rig.tearDown() }
        let group = OutputGroup(
            members: [
                OutputGroupMember(deviceUID: OfflineSetupRig.outputUID, detectedChannelCount: 2, channelsInUse: 2),
                OutputGroupMember(deviceUID: Self.second, detectedChannelCount: 2, channelsInUse: 2),
            ], leaderUID: OfflineSetupRig.outputUID)
        var choices = SystemSetupSpeakerChoices()
        choices.bass = .dspToSubOutputs
        let arrangement = SystemSetupArrangementPlanner.arrangement(
            deviceUID: OfflineSetupRig.outputUID, detectedChannelCount: 2, channelsInUse: 2, choices: choices, group: group)
        try SystemArrangementApplier.apply(
            arrangement, base: rig.profiles.captureSystemState(),
            topologyPreset: SystemSetupTopologyPreset.current(from: rig.profiles.captureSystemState()),
            profiles: rig.profiles, engine: rig.engine, allowsOutputGroups: true)
        let earlier = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)

        let model = rig.model
        model.outputGroupsEnabled = true
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.next()
        settle(model)
        XCTAssertEqual(model.step, .levels, model.message ?? "")
        XCTAssertEqual(model.speakersToTrim.map(\.role), [.frontLeft, .frontRight])
        XCTAssertFalse(model.simpleCanTrim)
        model.nudgeSpeakerTrim(.frontRight, byDB: -4)
        XCTAssertNil(model.message)
        XCTAssertEqual(wayTrims(rig), [0, -4])
        model.closeForLater()
        settle(model)
        XCTAssertNil(model.restoreFailure)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, earlier)
        model.begin(preset: .simple)
        settle(model)
        XCTAssertEqual(model.step, .levels, model.message ?? "")
        XCTAssertEqual(wayTrims(rig), [0, -4])
        model.back()
        model.next()
        settle(model)
        XCTAssertEqual(wayTrims(rig), [0, -4], model.message ?? "")
    }
}
