import Foundation

// E38 S22: the simple setup (no microphone, no measurement). Every choice goes through the same production wiring the
// full flow uses: `SystemSetupArrangementPlanner` builds the arrangement, `SystemArrangementApplier` applies it with the
// crossover, and trims go through `SystemArrangementApplier.editStereoAlignment`. Swift only gathers choices; there is
// no maths here.

extension SystemSetupFlowModel {
    /// True when the arrangement has a subwoofer (or mono bass sent to one): the crossover can be edited.
    var simpleHasSub: Bool {
        guard let arrangement else { return false }
        return arrangement.bass == .dspToSubOutputs || arrangement.bass == .dspMonoToMains
    }

    /// Two channels carry the speakers and the sub's bass, as the Speakers step does for 2.1 on a two-channel output.
    var simpleSubIsMonoBassOnPair: Bool { arrangement?.bass == .dspMonoToMains }

    /// Stereo, or Stereo + sub. The crossover stays at its default (80 Hz) until edited.
    func chooseSimpleSpeakers(withSub: Bool) {
        chooseLayout(.stereo)
        if withSub {
            if detectedChannelCount >= 3 {
                chooseChannelCount(3)
                chooseBass(.dspToSubOutputs)
                chooseSubwooferCount(1)
            } else {
                chooseChannelCount(2)
                chooseBass(.dspMonoToMains)
            }
        } else {
            chooseChannelCount(2)
            chooseBass(.fullRange)
            chooseSubwooferCount(0)
        }
    }

    /// The summary's extra lines for the simple setup: the crossover and any trims the user set.
    var simpleSummaryLines: [String] {
        var lines: [String] = []
        if simpleHasSub { lines.append("Crossover: \(Int(topologyPreset.crossoverHz)) Hz (bass below it goes to the subwoofer)") }
        for side in [SpeakerFeedRow.Side.left, .right] where simpleCanTrim && simpleTrimDB(side) != 0 {
            lines.append("\(side == .left ? "Left" : "Right") speaker trim: \(String(format: "%+.1f", simpleTrimDB(side))) dB")
        }
        for speaker in speakersToTrim where speaker.trimDB != 0 {
            lines.append("\(speaker.role.displayName) speaker trim: \(String(format: "%+.1f", speaker.trimDB)) dB")
        }
        lines.append("Nothing was measured. Measure my room for better sound adds room correction and aligned bass.")
        return lines
    }

    // MARK: Levels by ear

    /// Plays the test tone on one speaker (or the sub) inside the safe range, or stops it when it is already playing there.
    func playByEarTone(lane: Int) {
        if noiseIsPlaying, level.target == .lane(lane) { stopNoise(); return }
        // G200: a level raised on one speaker is used on the other too, in a pair as in a wide layout.
        stopNoise()
        if noiseIsPlaying { return }
        selectByEarTarget(lane: lane)
        toggleNoiseIfStopped()
    }

    func raiseByEarTone() { raiseLevel() }
    func lowerByEarTone() { lowerByEarLevel() }

    /// Whether the left and right trim nudge is available: a two-channel pair carries per-feed trims. With an active
    /// crossover the pair's trims do not play, so the speakers' rows of the routing show instead (E38 S53).
    var simpleCanTrim: Bool {
        engine.speakerRoutingConfiguration?.enabled != true
            && SystemSetupAdaptiveSteps.isFeedSession(arrangement, outputGroups: outputGroupsEnabled)
    }

    func simpleTrimDB(_ side: SpeakerFeedRow.Side) -> Double {
        let alignment = arrangement?.stereoAlignment ?? StereoBassAlignment()
        return side == .left ? alignment.left.trimDB : alignment.right.trimDB
    }

    /// Nudges one speaker's trim by `deltaDB`, clamped to the feed calibration range, through the production applier.
    func nudgeSimpleTrim(_ side: SpeakerFeedRow.Side, byDB deltaDB: Double) {
        guard simpleCanTrim else { return }
        let range = SpeakerFeedCalibration.trimRangeDB
        let wanted = min(max(simpleTrimDB(side) + deltaDB, range.lowerBound), range.upperBound)
        do {
            try editStereoAlignment { alignment in
                if side == .left { alignment.left.trimDB = wanted } else { alignment.right.trimDB = wanted }
            }
            noteByEarPairTrim(side, wanted)
            message = nil
        } catch { message = error.localizedDescription }
    }
}
