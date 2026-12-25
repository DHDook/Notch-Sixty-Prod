import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S51 (G120): Levels by ear trims every speaker of a layout of three or more channels. The setup model, the profile
/// controller and the engine are the production ones; the running session is the engine's hardware-free one, built from
/// the profile the setup wrote, and its graph is rendered.
@MainActor
final class SystemSetupSpeakerTrimsTests: XCTestCase {
    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    // MARK: Fixtures

    /// The simple setup at Levels by ear, for Stereo + sub (three channels) or a wide layout on its own outputs.
    private func atLevels(_ rig: OfflineSetupRig, layout: OutputProgramLayout? = nil, channels: Int = 6) {
        let model = rig.model
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        if let layout {
            model.chooseLayout(layout)
            model.chooseChannelCount(channels)
            model.chooseBass(.dspToSubOutputs)
            model.chooseSubwooferCount(1)
        } else {
            model.chooseSimpleSpeakers(withSub: true)
        }
        model.next()
        XCTAssertEqual(model.step, .levels, model.message ?? "")
    }

    /// Starts the engine on the profile it holds, as Start does, without Core Audio.
    @discardableResult
    private func startPlaying(_ rig: OfflineSetupRig) throws -> CoreAudioNChannelTransportSession {
        let engine = rig.engine
        let output = try XCTUnwrap(engine.selectedOutputDevice)
        let bass = engine.bassManagementConfiguration
        let plan = try XCTUnwrap(engine.outputDeviceProfileConfiguration).makeLivePlan(
            availableDevices: engine.outputDevices, sampleRate: rig.rate, selectedOutputUID: output.uid,
            bassManagementEnabled: bass.enabled)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rig.rate, gainConfiguration: engine.gainConfiguration, bassManagementConfiguration: bass)
        let labels = Self.labels.prefix(plan.programLayout.roles.count)
        let descriptions = labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: rig.rate, gainConfiguration: engine.gainConfiguration, bassManagementConfiguration: bass))
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: output, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rig.rate, unifiedGraphConfiguration: configuration)
        try engine.installTestingNChannelSession(session)
        return session
    }

    /// Renders the running graph; `sineLane` carries a 1 kHz tone as programme, every other input is silent.
    private func render(_ rig: OfflineSetupRig, seconds: Double = 0.4, sineLane: Int? = nil) throws -> [[Float]] {
        let host = try XCTUnwrap(rig.engine.nChannelTransportSession?.unifiedGraphReadback)
        XCTAssertTrue(host.waitForDeferredBuilds())
        let frames = Int(rig.rate * seconds)
        var lanes: [[Float]] = []
        var start = 0
        while start < frames {
            let n = min(512, frames - start)
            var planar = [[Float]](repeating: [Float](repeating: 0, count: n), count: Int(host.spec.inputChannels))
            if let sineLane {
                for i in 0..<n { planar[sineLane][i] = Float(0.1 * sin(2 * .pi * 1_000 * Double(start + i) / rig.rate)) }
            }
            let out = try host.processOffline(input: planar, frames: n)
            if lanes.isEmpty { lanes = [[Float]](repeating: [], count: out.count) }
            for lane in out.indices { lanes[lane] += out[lane] }
            start += n
        }
        return lanes
    }

    /// RMS in dB over the second half, past the ramps.
    private func rmsDB(_ x: [Float]) -> Double {
        let tail = x.suffix(x.count / 2)
        let power = tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, tail.count))
        return 10 * log10(max(power, 1e-30))
    }

    private func trim(_ rig: OfflineSetupRig, _ role: OutputProgramRole) -> Double? {
        rig.model.speakersToTrim.first { $0.role == role }?.trimDB
    }

    /// Waits for a setup change (output groups on) to finish.
    private func settle(_ model: SystemSetupFlowModel) {
        let end = Date().addingTimeInterval(20)
        while model.isChangingSetup, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(model.isChangingSetup)
    }

    // MARK: End to end, at every rate

    func testANudgeMovesTheToneAndTheMusicOfThatSpeakerOnlyAtEveryRate() throws {
        for rate in SignalPathFixtures.rates {
            let rig = try OfflineSetupRig(rate: rate, seats: 1, outputChannels: 6)
            defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            let model = rig.model
            atLevels(rig)
            let session = try startPlaying(rig)
            let host = try XCTUnwrap(session.unifiedGraphReadback)
            let label = "\(rate) Hz"
            XCTAssertEqual(model.speakersToTrim.map(\.role), [.frontLeft, .frontRight], label)

            let musicBefore = rmsDB(try render(rig, sineLane: 0)[0])
            model.playByEarTone(lane: 0)
            XCTAssertTrue(model.noiseIsPlaying, "\(label): \(model.message ?? "")")
            let toneBefore = try render(rig, seconds: 1)
            XCTAssertLessThan(rmsDB(toneBefore[1]), -100, "\(label): only the chosen speaker plays")

            for _ in 0..<6 { model.nudgeSpeakerTrim(.frontLeft, byDB: -1) }
            XCTAssertNil(model.message, label)
            XCTAssertEqual(trim(rig, .frontLeft), -6, label)
            XCTAssertEqual(model.level.levelDB, -30, "\(label): the shown tone level is not the trim")
            let toneAfter = try render(rig, seconds: 1)
            XCTAssertEqual(rmsDB(toneAfter[0]) - rmsDB(toneBefore[0]), -6, accuracy: 0.7, "\(label): the tone follows the trim")
            let peak = toneBefore[0].map(abs).max() ?? 0
            XCTAssertLessThanOrEqual(toneAfter[0].map(abs).max() ?? 1, peak * 1.3, "\(label): no jump up on the way down")

            // The lowest trim still leaves a playable tone, and coming back up is one step at a time.
            model.nudgeSpeakerTrim(.frontLeft, byDB: -18)
            XCTAssertTrue(model.noiseIsPlaying, "\(label): \(model.message ?? "")")
            model.nudgeSpeakerTrim(.frontLeft, byDB: 18)
            XCTAssertEqual(trim(rig, .frontLeft), -6, label)
            model.stopNoise()
            XCTAssertFalse(model.noiseIsPlaying, label)
            _ = try render(rig)
            XCTAssertEqual(rmsDB(try render(rig, sineLane: 0)[0]) - musicBefore, -6, accuracy: 0.05, "\(label): so does the music")
            XCTAssertEqual(rmsDB(try render(rig, sineLane: 1)[1]) - musicBefore, 0, accuracy: 0.05, "\(label): the other speaker stays")

            XCTAssertTrue(rig.engine.nChannelTransportSession === session, "\(label): playback was not restarted")
            XCTAssertTrue(session.unifiedGraphReadback === host, label)
            let stored = rig.profiles.selectedSystemProfile?.state.outputDeviceProfile
            XCTAssertEqual(stored, rig.engine.outputDeviceProfileConfiguration, "\(label): stored where it plays from")
            // A later graph edit keeps the trim.
            var gain = rig.engine.gainConfiguration
            gain.outputGainDB = -3
            try rig.engine.replaceGainConfiguration(gain)
            _ = try render(rig)
            XCTAssertEqual(rmsDB(try render(rig, sineLane: 0)[0]) - musicBefore, -9, accuracy: 0.05, label)
        }
    }

    // MARK: The engine's live edit

    func testARefusedLiveTrimLeavesTheEarlierOnePlayingAndStored() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
        atLevels(rig)
        let session = try startPlaying(rig)
        rig.model.nudgeSpeakerTrim(.frontRight, byDB: -2)
        let before = rig.engine.outputDeviceProfileConfiguration
        let plan = session.routePlan
        session.testingRepublishFailure = .configurationChangeRequiresRestart
        rig.model.nudgeSpeakerTrim(.frontRight, byDB: -1)
        XCTAssertNotNil(rig.model.message)
        XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration, before)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.outputDeviceProfile, before)
        XCTAssertEqual(session.routePlan, plan)
        XCTAssertEqual(trim(rig, .frontRight), -2, "the page shows what plays")
    }

    func testOtherProfileChangesStillNeedAStoppedSession() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
        atLevels(rig)
        try startPlaying(rig)
        let playing = try XCTUnwrap(rig.engine.outputDeviceProfileConfiguration)
        var delayed = playing
        delayed.speakerAssignments[0].calibration = SemanticSpeakerCalibration(trimDB: -1, delayMilliseconds: 2)
        var off = playing
        off.enabled = false
        for refused in [delayed, off, nil] {
            XCTAssertThrowsError(try rig.engine.replaceOutputDeviceProfileConfiguration(refused))
            XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration, playing)
        }
        var loud = playing
        loud.speakerAssignments[0].calibration = SemanticSpeakerCalibration(trimDB: 3)
        XCTAssertThrowsError(try rig.engine.replaceOutputDeviceProfileConfiguration(loud), "a trim never boosts")
        XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration, playing)
    }

    // MARK: The step

    func testEverySpeakerOfASurroundLayoutHasATrimInsideTheRange() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 8)
        defer { rig.tearDown() }
        atLevels(rig, layout: .fiveOne)
        let model = rig.model
        XCTAssertEqual(model.speakersToTrim.map(\.role), [.frontLeft, .frontRight, .frontCenter, .sideLeft, .sideRight])
        XCTAssertFalse(model.simpleCanTrim)
        for speaker in model.speakersToTrim {
            XCTAssertEqual(model.noiseChannels.first { $0.index == speaker.lane }?.name, speaker.role.displayName)
            XCTAssertFalse(speaker.canRaise, "a trim only turns a speaker down")
        }
        model.nudgeSpeakerTrim(.sideRight, byDB: 1)
        XCTAssertEqual(trim(rig, .sideRight), 0)
        model.nudgeSpeakerTrim(.sideRight, byDB: -100)
        XCTAssertEqual(trim(rig, .sideRight), SemanticSpeakerCalibration.trimRangeDB.lowerBound)
        XCTAssertEqual(model.speakersToTrim.first { $0.role == .sideRight }?.canLower, false)
        XCTAssertTrue(model.simpleSummaryLines.contains("Side Right speaker trim: -24.0 dB"))
    }

    func testTheToneKeepsItsLevelFromSpeakerToSpeaker() {
        var plan = SystemSetupLevelPlan()
        plan.selectByEarTarget(lane: 0, isLFE: false)
        XCTAssertEqual(plan.levelDB, -30)
        plan.raise()
        plan.selectByEarTarget(lane: 3, isLFE: true)
        XCTAssertEqual(plan.levelDB, -30, "the LFE keeps a level of its own")
        plan.selectByEarTarget(lane: 2, isLFE: false)
        XCTAssertEqual(plan.levelDB, -27, "the same level on the next speaker")
        XCTAssertEqual(plan.target, .lane(2))
    }

    func testATwoChannelPairKeepsItsOwnTrims() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
        defer { rig.tearDown() }
        let model = rig.model
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.chooseSimpleSpeakers(withSub: false)
        model.next()
        XCTAssertTrue(model.simpleCanTrim)
        XCTAssertTrue(model.speakersToTrim.isEmpty)
        XCTAssertEqual(model.byEarToneTrimDB, 0)
        model.nudgeSpeakerTrim(.frontLeft, byDB: -3)
        XCTAssertNil(model.choices.byEarTrims)
    }

    // MARK: Going back, closing, resuming, cancelling

    func testTrimsSurviveSpeakersBeingAppliedAgainAndAResumeAndCancelPutsTheEarlierSettingsBack() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.tearDown() }
        let model = rig.model
        let earlier = rig.engine.outputDeviceProfileConfiguration
        atLevels(rig)
        model.nudgeSpeakerTrim(.frontRight, byDB: -4)
        model.back()
        model.next()
        XCTAssertEqual(model.step, .levels, model.message ?? "")
        XCTAssertEqual(trim(rig, .frontRight), -4, "applying Speakers again keeps the trim")

        model.closeForLater()
        XCTAssertNil(model.restoreFailure)
        XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration, earlier, "closing puts the earlier settings back")
        model.begin(preset: .simple)
        XCTAssertEqual(model.step, .levels, model.message ?? "")
        XCTAssertEqual(trim(rig, .frontRight), -4, "resuming plays and shows the trim")
        XCTAssertEqual(trim(rig, .frontLeft), 0)

        model.cancel()
        XCTAssertNil(model.restoreFailure)
        XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration, earlier)
    }

    func testCancelAndCloseWhilePlayingPutTheEarlierTrimsBack() throws {
        for (closes, groups) in [(false, false), (true, false), (false, true), (true, true)] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
            defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = groups
            atLevels(rig)
            model.nudgeSpeakerTrim(.frontLeft, byDB: -3)
            model.next()
            model.save()
            let session = try startPlaying(rig)
            let earlier = rig.engine.outputDeviceProfileConfiguration
            atLevels(rig)  // the same speakers while they play
            model.nudgeSpeakerTrim(.frontLeft, byDB: -5)
            model.nudgeSpeakerTrim(.frontRight, byDB: -2)
            XCTAssertEqual(trim(rig, .frontLeft), -8)
            model.back()
            model.next()
            XCTAssertEqual(trim(rig, .frontLeft), -8, "Speakers again, while they play: \(model.message ?? "")")
            if closes { model.closeForLater() } else { model.cancel() }
            settle(model)
            XCTAssertNil(model.restoreFailure)
            XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration, earlier)
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.outputDeviceProfile, earlier)
            // G201: only trims differ, so they go back live, with output groups on or off.
            XCTAssertEqual(session.routePlan.speakerCalibrations[.frontLeft]?.trimDB, -3)
            XCTAssertTrue(rig.engine.nChannelTransportSession === session)
            guard closes else { continue }
            model.begin(preset: .simple)
            settle(model)
            XCTAssertEqual(model.step, .levels, model.message ?? "")
            XCTAssertEqual(trim(rig, .frontLeft), -8)
            XCTAssertEqual(trim(rig, .frontRight), -2)
            XCTAssertEqual(session.routePlan.speakerCalibrations[.frontRight]?.trimDB, -2, "and plays")
            XCTAssertTrue(rig.engine.nChannelTransportSession === session)
        }
    }

    /// First run: the earlier system is a two-channel one, so nothing in it knows the trims.
    func testApplyingSpeakersAgainWhilePlayingNeverPutsATrimBackToZeroInBetween() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
        let model = rig.model
        XCTAssertNil(rig.engine.outputDeviceProfileConfiguration)
        atLevels(rig)
        let session = try startPlaying(rig)
        model.nudgeSpeakerTrim(.frontLeft, byDB: -8)
        // The trims are already in the profile that is written, so no publish may ask for others on the way.
        session.testingRepublishFailureCount = 100
        session.testingRepublishFailure = .configurationChangeRequiresRestart
        defer { session.testingRepublishFailure = nil }
        model.back()
        model.next()
        XCTAssertEqual(model.step, .levels, model.message ?? "")
        XCTAssertEqual(session.routePlan.speakerCalibrations[.frontLeft]?.trimDB, -8)
        XCTAssertEqual(trim(rig, .frontLeft), -8)
    }

    func testATrimIsKeptWhenTheAppEndsWithoutClosing() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.tearDown() }
        atLevels(rig)
        rig.model.nudgeSpeakerTrim(.frontRight, byDB: -4)
        let session = try XCTUnwrap(rig.model.sessions.load(key: rig.model.sessionKey))
        XCTAssertEqual(session.flow.choices.byEarTrims?.map(\.trimDB), [-4])
    }

    func testSavedTrimsAreShownWhenTheSetupIsOpenedAgain() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.tearDown() }
        let model = rig.model
        atLevels(rig)
        model.nudgeSpeakerTrim(.frontLeft, byDB: -3)
        model.next()
        model.save()
        XCTAssertTrue(model.summary?.lines.contains("Front Left speaker trim: -3.0 dB") == true)
        atLevels(rig)
        XCTAssertEqual(trim(rig, .frontLeft), -3)
    }

    func testARunClosedAtDoneComesBackWithItsTrimsPlaying() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.tearDown() }
        let model = rig.model
        atLevels(rig)
        model.nudgeSpeakerTrim(.frontRight, byDB: -4)
        model.next()
        XCTAssertEqual(model.step, .save)
        model.closeForLater()
        model.begin(preset: .simple)
        XCTAssertTrue([.levels, .save].contains(model.step), "resumed at \(model.step), which Simple does not show")
        XCTAssertEqual(trim(rig, .frontRight), -4)
        let trims = rig.engine.outputDeviceProfileConfiguration?.speakerAssignments.map { $0.calibration?.trimDB ?? 0 }
        XCTAssertEqual(trims?.contains(-4), true)
        if model.step == .levels { model.next() }
        model.save()
        XCTAssertTrue(model.summary?.lines.contains("Front Right speaker trim: -4.0 dB") == true)
    }

    func testByEarTrimsGoOnlyToTheSpeakerTheyWereSetFor() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.tearDown() }
        atLevels(rig)
        rig.model.nudgeSpeakerTrim(.frontLeft, byDB: -3)
        var profile = try XCTUnwrap(rig.engine.outputDeviceProfileConfiguration)
        profile.speakerAssignments[0].calibration?.trimDB = 0
        XCTAssertEqual(rig.model.puttingBackByEarTrims(profile)?.speakerAssignments[0].calibration?.trimDB, -3)
        var moved = profile
        moved.speakerAssignments[0].destination.channelIndex = 5
        XCTAssertNil(rig.model.puttingBackByEarTrims(moved), "another output")
        rig.model.flow.choices.alignmentApplied = true
        XCTAssertNil(rig.model.puttingBackByEarTrims(profile), "a measured alignment is newer")
    }

    // MARK: The two-channel pair (G199, G200)

    private func atPairLevels(_ rig: OfflineSetupRig) {
        let model = rig.model
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.chooseSimpleSpeakers(withSub: false)
        model.next()
        XCTAssertEqual(model.step, .levels, model.message ?? "")
        XCTAssertTrue(model.simpleCanTrim)
    }

    func testATwoChannelRunClosedAtLevelsOrDoneComesBackWithItsTrimsPlayingAtEveryRate() throws {
        for rate in SignalPathFixtures.rates {
            for (atDone, groups) in [(false, false), (true, false), (false, true), (true, true)] {
                let label = "\(rate) Hz, done \(atDone), groups \(groups)"
                let rig = try OfflineSetupRig(rate: rate, seats: 1, outputChannels: 2)
                defer { rig.tearDown() }
                let model = rig.model
                model.outputGroupsEnabled = groups
                let earlier = rig.engine.appliedStereoAlignment
                atPairLevels(rig)
                settle(model)
                for _ in 0..<4 { model.nudgeSimpleTrim(.right, byDB: -1) }
                if atDone { model.next() }
                model.closeForLater()
                settle(model)
                XCTAssertNil(model.restoreFailure, label)
                XCTAssertEqual(rig.engine.appliedStereoAlignment, earlier, label)
                model.begin(preset: .simple)
                settle(model)
                XCTAssertEqual(model.step, atDone ? .save : .levels, "\(label): \(model.message ?? "")")
                XCTAssertEqual(rig.engine.appliedStereoAlignment?.right.trimDB, -4, "\(label): the trim plays")
                XCTAssertEqual(model.simpleTrimDB(.right), -4, label)
                if !atDone { model.next() }
                model.save()
                XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.systemArrangement?.stereoAlignment?.right.trimDB,
                               -4, "\(label): Save keeps it")
                XCTAssertEqual(rig.engine.appliedStereoAlignment?.right.trimDB, -4, label)
            }
        }
    }

    func testATrimTurnedDownElsewhereAfterCloseIsNotUndoneByResuming() throws {
        for groups in [false, true] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
            defer { rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = groups
            atPairLevels(rig)
            settle(model)
            model.nudgeSimpleTrim(.right, byDB: -4)
            model.nudgeSimpleTrim(.left, byDB: -2)
            model.closeForLater()
            settle(model)
            // As the Speakers page does: the right one goes further down.
            var arrangement = try XCTUnwrap(SystemArrangementMigration.migrated(
                rig.profiles.captureSystemState(), detectedChannelCount: 2).systemArrangement
                ?? model.sessions.load(key: model.sessionKey)?.flow.choices.arrangement)
            var feeds = StereoBassAlignment()
            feeds.right.trimDB = -12
            arrangement.stereoAlignment = feeds
            try rig.profiles.replaceSelectedSystemArrangement(arrangement)
            try rig.engine.applyStereoAlignment(feeds)
            model.begin(preset: .simple)
            settle(model)
            XCTAssertEqual(rig.engine.appliedStereoAlignment?.right.trimDB, -12, "groups \(groups)")
            XCTAssertEqual(model.simpleTrimDB(.right), -12, "groups \(groups)")
            XCTAssertEqual(model.simpleTrimDB(.left), -2, "the untouched one keeps the run's trim, groups \(groups)")
        }
    }

    func testAChangeMadeElsewhereAfterCloseIsNotOverwrittenByResuming() throws {
        for groups in [false, true] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
            defer { rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = groups
            atPairLevels(rig)
            settle(model)
            model.closeForLater()
            settle(model)
            var bass = rig.profiles.captureSystemState().bassManagement
            bass.frequencyHz = 120
            try rig.engine.replaceBassManagementConfiguration(bass)
            model.begin(preset: .simple)
            settle(model)
            XCTAssertEqual(rig.profiles.captureSystemState().bassManagement.frequencyHz, 120, "groups \(groups)")
            // With groups on, resuming writes nothing by itself; without, it would have to, so the run waits for Next.
            if !groups { XCTAssertEqual(model.step, .topology) }
        }
    }

    func testAToneLevelRaisedOnOneSpeakerOfAPairIsUsedOnTheOtherToo() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
        defer { rig.tearDown() }
        let model = rig.model
        atPairLevels(rig)
        model.playByEarTone(lane: 0)  // offline the pair has no session for the tone; the level plan is what is under test
        XCTAssertEqual(model.level.target, .lane(0))
        let start = model.level.levelDB
        model.raiseByEarTone()
        let raised = model.level.levelDB
        XCTAssertGreaterThan(raised, start)
        model.playByEarTone(lane: 1)
        XCTAssertEqual(model.level.target, .lane(1))
        XCTAssertEqual(model.level.levelDB, raised, "one level for every speaker, as in a wide layout")
        model.lowerByEarTone()
        model.playByEarTone(lane: 0)
        XCTAssertEqual(model.level.levelDB, start, "the left one does not keep the higher level it had")
        model.stopNoise()
    }

    // MARK: Cancel while playing (G201) and Speakers applied again (G203)

    func testAFirstRunCancelOrCloseWhilePlayingStopsAndPutsTheEarlierSystemBack() throws {
        for closes in [false, true] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
            defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = false
            let earlier = rig.profiles.captureSystemState()
            atLevels(rig)
            model.nudgeSpeakerTrim(.frontLeft, byDB: -3)
            try startPlaying(rig)
            if closes { model.closeForLater() } else { model.cancel() }
            XCTAssertFalse(rig.engine.transportActive, "stopped, not restarted")
            XCTAssertTrue(model.earlierSettingsAreBack, model.restoreFailure ?? "no message")
            XCTAssertEqual(model.restoreFailure?.contains("Press Start"), true)
            XCTAssertNil(model.restoreRetry)
            XCTAssertNil(rig.engine.outputDeviceProfileConfiguration)
            XCTAssertEqual(rig.profiles.captureSystemState().bassManagement, earlier.bassManagement)
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.outputDeviceProfile, earlier.outputDeviceProfile)
        }
    }

    func testCancelWithSilenceWhenOffNeverTearsTheMutedOutputDown() throws {
        for switchedOff in [false, true] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
            defer { rig.engine.endProcessingOffHold(); rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = false
            atLevels(rig)
            try startPlaying(rig)
            rig.engine.transport.processingOffHoldAllowed = true
            if switchedOff { rig.engine.switchProcessingOff() }
            var rebuilds = 0
            rig.engine.transport.processingOffRestart = { rebuilds += 1 }
            model.cancel()
            XCTAssertEqual(rebuilds, 1, "the profile write rebuilds the muted session, switched off \(switchedOff)")
            XCTAssertTrue(rig.engine.transport.processingOffHold, "held, not stopped, switched off \(switchedOff)")
        }
    }

    /// The app quit without Close: the run's speakers are still in use, so nothing was "changed on another page".
    func testResumingWithTheRunsSpeakersStillInUseStaysAtItsStep() throws {
        for channels in [2, 6] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: channels)
            defer { rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = false
            if channels == 2 { atPairLevels(rig) } else { atLevels(rig) }
            settle(model)
            let step = model.step
            model.putBackSimpleSpeakers()
            XCTAssertEqual(model.step, step, "\(channels) channels")
        }
    }

    func testARefusedSpeakersChangeLeavesTheEarlierCrossoverAndArrangement() throws {
        for atTheEnd in [false, true] {
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
            defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = false
            atLevels(rig)
            let session = try startPlaying(rig)
            model.nudgeSpeakerTrim(.frontLeft, byDB: -3)
            let before = rig.profiles.captureSystemState()
            let bass = rig.engine.bassManagementConfiguration
            model.back()
            model.topologyPreset.crossoverHz += 20
            if atTheEnd {
                AudioIOEngine.batchEndFailureForTesting = LiveNChannelTransportError.configurationChangeRequiresRestart
            } else {
                session.testingRepublishFailure = .configurationChangeRequiresRestart
            }
            defer { AudioIOEngine.batchEndFailureForTesting = nil; session.testingRepublishFailure = nil }
            model.next()
            XCTAssertEqual(model.step, .topology)
            XCTAssertNotNil(model.message)
            XCTAssertEqual(rig.engine.bassManagementConfiguration, bass, "at the end: \(atTheEnd)")
            XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration, before.outputDeviceProfile)
            let stored = try XCTUnwrap(rig.profiles.selectedSystemProfile?.state)
            XCTAssertEqual(stored.bassManagement, before.bassManagement)
            XCTAssertEqual(stored.systemArrangement, before.systemArrangement)
            XCTAssertEqual(stored.outputDeviceProfile, before.outputDeviceProfile)
            // The next try goes through.
            session.testingRepublishFailure = nil
            model.next()
            XCTAssertEqual(model.step, .levels, model.message ?? "")
            XCTAssertNotEqual(rig.engine.bassManagementConfiguration, bass)
            XCTAssertEqual(trim(rig, .frontLeft), -3)
        }
    }

    // MARK: Screen fit (AGENTS.md section 13)

    func testTheLargestLayoutFitsAt1280x800And1920x1000() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 18)
        defer { rig.tearDown() }
        atLevels(rig, layout: .nineOneSix, channels: 18)
        XCTAssertEqual(rig.model.speakersToTrim.count, 15)
        for (width, height) in [(CGFloat(1_280), CGFloat(800)), (1_920, 1_000)] {
            let page = HostedPage(
                SystemSetupLevelsByEarStep(model: rig.model).frame(width: width, alignment: .topLeading),
                size: CGSize(width: width, height: height))
            var views = 0
            func walk(_ view: NSView) {
                let frame = view.convert(view.bounds, to: page.hosting)
                if !(view is NSScroller), frame.width > 0 {
                    views += 1
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(type(of: view)) at \(width)")
                    XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(type(of: view)) at \(width)")
                }
                view.subviews.forEach(walk)
            }
            walk(page.hosting)
            XCTAssertGreaterThan(views, 1)
        }
        let ideal = NSHostingView(rootView: SystemSetupLevelsByEarStep(model: rig.model).fixedSize(horizontal: false, vertical: true)
            .frame(width: 600)).fittingSize
        XCTAssertLessThanOrEqual(ideal.width, 600.5, "the rows need no more than a narrow sheet")
    }
}
