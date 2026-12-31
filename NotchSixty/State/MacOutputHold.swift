import Foundation
import Observation

// E36 S10 (G59; owner, 28 Dec 2026): in normal capture, picking an output in Notch Sixty also moves the Mac's own output.
// The tap is scoped to the selected device, so an app left playing to the old one would be heard unprocessed and at full
// level. While the output moves, a holding tap keeps every other app silent:
//
//   hold up and running, stop, move the Mac's output, start on the new device, close the hold.
//
// Only an explicit pick in the Dashboard's picker moves the Mac's output. With processing off and the Mac kept silent the
// same order moves the silent session instead, and processing stays off (G64; owner, 28 Dec 2026). Not yet proven by ear (the bench check is B15 in
// docs/epics/E36.md). Control plane, main actor; no wait blocks the main thread.

/// What `LiveOutputSwitch` does around its stop and start on the tap path.
@MainActor
protocol OutputSwitchProtecting: AnyObject {
    /// Silences other apps. False when that could not be done, and nothing is left behind.
    func raise() async -> Bool
    /// Moves the Mac's output to `uid` where it should follow the pick; true when there is nothing to move.
    func move(to uid: String) async -> Bool
    /// Puts the Mac's output back where it was before `move`.
    func moveBack() async -> Bool
    /// The session runs: give apps time to follow, then let them be heard. False, and the hold stays, unless the session
    /// still runs on `uid` and the Mac's output is where it belongs.
    func release(onto uid: String, whileOff: Bool) async -> Bool
    /// Closes the hold at once: processing is stopped by the user's own choice.
    func releaseNow()
    /// Keeps the Mac silent until the user acts. `whileOff`: processing was off when the change began.
    func keep(whileOff: Bool)
    /// A pick while nothing plays: the Mac's output moves when processing next starts.
    func notePick(_ uid: String?)
    /// The Mac is being kept silent after a change that failed.
    var isKeeping: Bool { get }
    /// True while macOS plays to a real output other than the one the silent session holds.
    var macPlaysElsewhere: Bool { get }
    /// Quit has begun; the switch must start nothing more.
    var isShutDown: Bool { get }
}

@MainActor
@Observable
final class MacOutputHold: OutputSwitchProtecting {
    struct Timing {
        var poll: Duration = .milliseconds(5)
        /// Measured first callback 27 to 37 ms.
        var firstCallback: Duration = .seconds(2)
        /// Measured move 8 to 33 ms.
        var moveConfirmed: Duration = .seconds(3)
        var running: Duration = .seconds(5)
        /// Apps re-route on macOS's notice, after the property already reads the new device. No measurement says how long
        /// that takes, so this is an allowance: half a second after the confirmed move before the hold may close.
        var appsFollow: Duration = .milliseconds(500)
        /// The reader runs every few milliseconds; one that has not run again by now has stopped.
        var alive: Duration = .milliseconds(500)
        /// How often a kept hold is checked.
        var keptCheck: Duration = .seconds(1)
        /// A start that has not returned by now is reported; the hold stays up.
        var slowStart: Duration = .seconds(30)
    }

    static let keptMessage = "Notch Sixty is keeping your Mac silent so nothing plays unprocessed. Press Start, or choose "
        + "No Output or quit Notch Sixty to release the sound (turn your amplifier down first)."
    static let lostMessage = "Notch Sixty can no longer keep your Mac silent. Turn your amplifier down, then press Start."
    static let notMovedMessage = "Your Mac is still silent: macOS would not move its sound output to the output Notch Sixty "
        + "is using. Turn your amplifier down, then press Stop to hear your Mac, or choose another output."
    static let separateDriversMessage = "Notch Sixty is keeping your Mac silent because its sound output feeds separate "
        + "speaker drivers. Choose another sound output in System Settings, or turn the virtual audio driver on. Quitting "
        + "Notch Sixty releases the sound (turn your amplifier down first)."
    static let slowMessage = "The output is taking a long time to start. Your Mac is kept silent; quit Notch Sixty to "
        + "release the sound (turn your amplifier down first)."

    let timing: Timing
    /// Shown under the picker while there is something the user has to know.
    private(set) var message: String?
    private(set) var isKeeping = false
    /// E36 G67: said at launch when the Mac plays somewhere else than the output Notch Sixty is set to. Nothing is moved.
    private(set) var launchNote: String?
    @ObservationIgnored private var launchWatch: Task<Void, Never>?
    @ObservationIgnored private(set) var isShutDown = false
    @ObservationIgnored private var keptWhileOff = false
    /// E36 S13: set by `ProductController`: outputs that feed separate drivers. The Mac's output is never moved onto one.
    @ObservationIgnored var separateDriverUIDs: () -> Set<String> = { [] }
    /// E36 S13 (note 14): the hold covers the Mac playing to separate drivers. It ends only when the Mac plays elsewhere or
    /// at Quit, whatever the silencing switch or a Stop says.
    @ObservationIgnored private var guardsDrivers = false
    /// G72: processing runs with a DAC group but the Mac plays elsewhere than its leader, so it is kept silent until the
    /// Mac is there. Outlives the group being left: the Mac must then be on the output in use.
    @ObservationIgnored private var isAwaitingMac = false

    @ObservationIgnored private weak var engine: AudioIOEngine?
    @ObservationIgnored private let output: any SystemOutputControlling
    @ObservationIgnored private let makeTap: () -> any HoldingTap
    @ObservationIgnored private weak var driver: DriverInputCoordinator?
    @ObservationIgnored private let followsMacOS: () -> Bool
    @ObservationIgnored private var tap: (any HoldingTap)?
    @ObservationIgnored private var movedFrom: String?
    @ObservationIgnored private var movedAt: ContinuousClock.Instant?
    @ObservationIgnored private var pending: (uid: String, defaultAtPick: String?)?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var isSettling = false
    /// Where our own last confirmed move put the Mac's output; nil while this switch or Start has not moved it.
    @ObservationIgnored private var expected: String?
    /// Rises whenever the hold is given up or taken anew, so that a check still waiting cannot bring a mute back.
    @ObservationIgnored private var generation = 0

    init(
        engine: AudioIOEngine, output: any SystemOutputControlling, makeTap: @escaping () -> any HoldingTap,
        driver: DriverInputCoordinator?, followsMacOS: @escaping () -> Bool, timing: Timing = Timing()
    ) {
        self.engine = engine
        self.output = output
        self.makeTap = makeTap
        self.driver = driver
        self.followsMacOS = followsMacOS
        self.timing = timing
        // A waiting driver must not take the output over while this switch is moving it.
        driver?.appIsSwitchingOutput = { [weak engine] in engine?.transport.outputSwitchInProgress == true }
    }

    var isHolding: Bool { tap != nil }
    var isKeptWhileOff: Bool { isKeeping && keptWhileOff }

    /// The Mac plays into the virtual driver, so a pick changes only where Notch Sixty plays.
    var driverHoldsMacOutput: Bool { output.defaultOutputUID() == N60_VD_DEVICE_UID }

    /// Why no pick may move things now; nil when one may.
    var blocker: String? {
        driver?.isChangingPath == true
            ? "The virtual audio driver is still being switched, so the output was not changed. Try again in a moment." : nil
    }

    // MARK: Separate drivers without the driver (E36 S13)

    /// Silences the Mac while its output feeds separate drivers.
    func guardSeparateDrivers() async {
        guard !isShutDown, macFeedsSeparateDrivers else { return }
        guardsDrivers = true
        guard await ensureHolding() else {
            message = Self.lostMessage
            return
        }
        if macFeedsSeparateDrivers { keep(whileOff: false) } else { releaseNow() }
    }

    /// Starts the holding tap before returning, so it is up before the caller's blocking fade and restart (G79).
    /// `guardSeparateDrivers` then confirms that it runs.
    func startGuardNow() {
        guard !isShutDown, macFeedsSeparateDrivers else { return }
        guardsDrivers = true
        guard tap == nil else { return }
        let new = makeTap()
        if new.start() { tap = new }
    }

    private var macFeedsSeparateDrivers: Bool {
        output.defaultOutputUID().map { separateDriverUIDs().contains($0) } ?? false
    }

    // MARK: A switch while playing

    func raise() async -> Bool {
        guard !isShutDown else { return false }
        dismissLaunchNote()
        movedFrom = nil
        movedAt = nil
        expected = nil
        let wasKeeping = isKeeping
        let wasAwaiting = isAwaitingMac
        isKeeping = false
        isAwaitingMac = false
        message = nil
        watchdog?.cancel()
        generation += 1
        guard await ensureHolding() else {
            if wasKeeping {
                keep(whileOff: keptWhileOff)  // refused: the Mac is as silent as before, and still says so
                isAwaitingMac = wasAwaiting
                if engine?.transport.processingOffHoldAllowed == false { silencingTurnedOff() }
            }
            return false
        }
        watchdog?.cancel()
        watchdog = Task { [weak self, limit = timing.slowStart] in
            try? await Task.sleep(for: limit)
            if !Task.isCancelled, let self, tap != nil, !isKeeping { message = Self.slowMessage }
        }
        return true
    }

    /// A hold whose reader is running now: the one there is, or a new one in its place.
    private func ensureHolding() async -> Bool {
        let asked = generation
        if let current = tap {
            let seen = current.runCount
            if await wait(timing.alive, until: { current.runCount != seen }), tap === current { return true }
        }
        guard asked == generation, !Task.isCancelled, !isShutDown else { return false }
        let new = makeTap()
        guard new.start() else { return false }
        guard await wait(timing.firstCallback, until: { new.runCount > 0 }), asked == generation, !isShutDown else {
            new.close()
            return false
        }
        // The new one mutes before the old one goes, so nothing is heard in between.
        if let old = tap, old !== new { old.close() }
        tap = new
        return true
    }

    /// Whether the Mac's output follows a pick of `uid`: not under Follow macOS, not with the driver, not while the tap is on
    /// a separate programme source, not for a group, and not when it is there already.
    private func follows(_ uid: String) -> Bool {
        guard let engine, !followsMacOS(), engine.activeOutputGroup == nil,
              engine.processingOffSilenceTarget?.uid == uid, !separateDriverUIDs().contains(uid) else { return false }
        // An output that cannot be read could not be put back, so it is not moved.
        guard let current = output.defaultOutputUID() else { return false }
        return current != uid && current != N60_VD_DEVICE_UID
    }

    func move(to uid: String) async -> Bool {
        guard follows(uid) else { return true }
        movedFrom = output.defaultOutputUID()
        guard await set(uid) else { return false }
        return await ensureHolding()  // the move must not have stopped the reader
    }

    func moveBack() async -> Bool {
        // E36 S13: the Mac is never put back on separate drivers; where the user picked, it stays.
        guard let before = movedFrom, !separateDriverUIDs().contains(before) else { return true }
        // Asked even when it reads as not moved: an unconfirmed move may still be on its way, and this replaces it.
        return await set(before)
    }

    private func set(_ uid: String) async -> Bool {
        guard !isShutDown else { return false }
        driver?.appWillMoveOutput(to: uid)  // our own move, not the user's: said before macOS can announce it
        var confirmed = false
        defer { driver?.appMovedOutput(to: confirmed ? uid : nil) }
        guard output.setDefaultOutput(uid: uid) else {
            if uid != movedFrom { movedFrom = nil }  // refused outright: nothing is on its way, so nothing to put back
            return false
        }
        confirmed = await wait(timing.moveConfirmed, until: { self.output.defaultOutputUID() == uid })
        if confirmed { (movedAt, expected) = (.now, uid) }
        return confirmed
    }

    func release(onto uid: String, whileOff: Bool = false) async -> Bool {
        if let movedAt { try? await Task.sleep(until: movedAt + timing.appsFollow, clock: .continuous) }
        // Checked last, after every wait: a setup change, a lost session or another move may have come in between.
        // While processing is off the silent session counts too (its published state reads `idle`).
        guard let engine, whileOff ? engine.transportRunning : engine.lifecycleState == .running,
              engine.routeConfiguration.selectedOutputUID == uid,
              expected == nil || output.defaultOutputUID() == expected,
              !(guardsDrivers && macFeedsSeparateDrivers) else { return false }
        releaseNow()
        return true
    }

    func releaseNow() {
        // E36 S13: while the Mac still feeds separate drivers, only Quit releases it.
        if guardsDrivers, !isShutDown, macFeedsSeparateDrivers { return keep(whileOff: false) }
        guardsDrivers = false
        expected = nil
        close()
        isKeeping = false
        isAwaitingMac = false
        message = nil
    }

    func keep(whileOff: Bool) {
        guard tap != nil, !isShutDown else { return }
        keptWhileOff = whileOff && engine?.lifecycleState != .running
        watchdog?.cancel()
        isKeeping = true
        isAwaitingMac = false
        message = guardsDrivers ? Self.separateDriversMessage : keptText
        watchdog = Task { [weak self, every = timing.keptCheck] in
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard !Task.isCancelled, let self, isKeeping else { return }
                let holding = await ensureHolding()
                guard !Task.isCancelled, isKeeping else { return }
                if guardsDrivers {
                    if holding, output.defaultOutputUID() != nil, !macFeedsSeparateDrivers { return releaseNow() }
                    message = holding ? Self.separateDriversMessage : Self.lostMessage
                    continue
                }
                noteAwaitedMac()
                message = !holding ? Self.lostMessage
                    : engine?.lifecycleState != .running ? keptText : isAwaitingMac ? awaitingText : Self.notMovedMessage
                if holding, !isSettling { await releaseIfMacArrived() }
            }
        }
    }

    // MARK: Processing runs for a DAC group, the Mac elsewhere (G72)

    /// Where the Mac has to play before a kept hold may end: the group's leader, else the output in use.
    private var macTarget: String? {
        engine?.activeOutputGroup?.leaderUID ?? engine?.routeConfiguration.selectedOutputUID
    }

    private func noteAwaitedMac() {
        guard let engine, engine.lifecycleState == .running, !engine.transport.outputSwitchInProgress,
              engine.activeOutputGroup != nil, let target = macTarget, !macIsOn(target) else { return }
        keptWhileOff = false
        expected = nil  // no move of ours to check: `macIsOn` decides
        isAwaitingMac = true
    }

    /// Releases once the Mac is confirmed on the target and the group's own capture runs there.
    private func releaseIfMacArrived() async {
        guard isAwaitingMac, let engine, let target = macTarget, macIsOn(target),
              engine.lifecycleState == .running, !engine.transport.outputSwitchInProgress else { return }
        let asked = generation
        try? await Task.sleep(for: timing.appsFollow)  // apps re-route on macOS's notice, after the property reads it
        // Checked again: the Mac may have moved on, or the group may have changed, meanwhile.
        guard !Task.isCancelled, asked == generation, isAwaitingMac, !engine.transport.outputSwitchInProgress,
              macTarget == target, macIsOn(target), let selected = engine.routeConfiguration.selectedOutputUID
        else { return }
        _ = await release(onto: selected)
    }

    private var awaitingText: String {
        let name = engine?.outputDevices.first { $0.uid == macTarget }?.name
        return "Notch Sixty is playing, and keeps your Mac silent so nothing plays unprocessed. In System Settings, set "
            + "your Mac's sound output to \(name.map { "\u{201C}\($0)\u{201D}" } ?? "the group's main device"). "
            + "The sound is then released by itself."
    }

    /// G70: for a DAC group No Output is refused, so only the leader is pointed to.
    private var keptText: String {
        guard let engine, let group = engine.activeOutputGroup else { return Self.keptMessage }
        return Self.groupKeptMessage(leader: engine.outputDevices.first { $0.uid == group.leaderUID }?.name)
    }

    static func groupKeptMessage(leader: String?) -> String {
        "Notch Sixty is keeping your Mac silent so nothing plays unprocessed. In System Settings, set your Mac's sound "
            + "output to \(leader.map { "\u{201C}\($0)\u{201D}" } ?? "the group's main device"), then press Start in "
            + "Notch Sixty."
    }

    private func close() {
        generation += 1
        watchdog?.cancel()
        watchdog = nil
        tap?.close()
        tap = nil
    }

    /// "Silence the Mac when processing is off" switched off: a hold kept for that silence has nothing left to do.
    func silencingTurnedOff() {
        // With processing running the hold is covering for an output the session does not mute: it stays. One waiting
        // for the Mac (G72) is that silence carried on after Start, so it ends too.
        if !guardsDrivers, isAwaitingMac || (isKeptWhileOff && engine?.lifecycleState == .idle) { releaseNow() }
    }

    /// Stop, asked for by the user while the Mac is kept silent, releases it. During a switch the switch itself answers.
    func userStopped() {
        if isKeeping, !guardsDrivers { releaseNow() }
    }

    // MARK: At launch

    /// Called once the launch starts are done. The note goes when dismissed, or when what it says is no longer so.
    func noteLaunch() {
        dismissLaunchNote()
        launchNote = launchMismatch()
        guard launchNote != nil else { return }
        launchWatch = Task { [weak self, every = timing.keptCheck] in
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard !Task.isCancelled, let self, launchNote != nil else { return }
                guard let now = launchMismatch() else { return dismissLaunchNote() }
                if now != launchNote { launchNote = now }
            }
        }
    }

    func dismissLaunchNote() {
        launchWatch?.cancel()
        launchWatch = nil
        launchNote = nil
    }

    /// True while macOS plays to a real output other than the one the silent session holds.
    var macPlaysElsewhere: Bool {
        guard !followsMacOS(), let target = engine?.processingOffSilenceTarget?.uid,
              let current = output.defaultOutputUID() else { return false }
        return current != target && current != N60_VD_DEVICE_UID
    }

    /// Whether macOS plays to `uid` or into the driver. False when its output cannot be read.
    func macIsOn(_ uid: String) -> Bool {
        let current = output.defaultOutputUID()
        return current == uid || current == N60_VD_DEVICE_UID
    }

    /// Nil unless the Mac is being kept silent for the selected output and macOS plays to another one.
    private func launchMismatch() -> String? {
        guard let engine, !isShutDown, !followsMacOS(), engine.transport.processingOffHoldAllowed,
              engine.lifecycleState == .idle, !engine.isOnDriverInputPath, engine.activeOutputGroup == nil,
              macPlaysElsewhere, let selected = engine.processingOffSilenceTarget, let current = output.defaultOutputUID()
        else { return nil }
        let name = engine.outputDevices.first { $0.uid == current }.map { "\u{201C}\($0.name)\u{201D}" } ?? "another output"
        return "Your Mac is playing to \(name), not to \u{201C}\(selected.name)\u{201D}, the output Notch Sixty is set "
            + "to, so its sound is not silenced. Set your Mac's sound output to \u{201C}\(selected.name)\u{201D} in "
            + "System Settings, or choose another output here."
    }

    func shutdown() {
        dismissLaunchNote()
        isShutDown = true
        pending = nil
        releaseNow()
    }

    // MARK: A pick while stopped, and Start

    func notePick(_ uid: String?) {
        dismissLaunchNote()
        pending = nil
        guard let uid else { return releaseNow() }
        driver?.userPickedOutput(uid)
        let current = output.defaultOutputUID()
        if current != uid, current != N60_VD_DEVICE_UID, !followsMacOS() { pending = (uid, current) }
    }

    /// Every session that starts, however it was started: only a kept hold has anything to do.
    func sessionRunning() {
        if isKeeping { Task { [weak self] in await self?.processingStarted() } }
    }

    /// A start the user (or a setup change) asked for has run. The session on the new output is up, so its tap already mutes
    /// what arrives there; then the Mac's output follows a pick made while stopped.
    func processingStarted() async {
        guard let engine, !isSettling, !engine.transport.outputSwitchInProgress, engine.lifecycleState == .running
        else { return }
        isSettling = true
        defer { isSettling = false }
        if isKeeping {
            // The hold stays until the Mac plays where the session listens. Processing has run: no longer kept for the
            // sake of silence while off.
            keptWhileOff = false
            pending = nil
            guard let selected = engine.routeConfiguration.selectedOutputUID else { return }
            noteAwaitedMac()  // G72: a DAC group's Mac is never moved, so it is waited for
            if isAwaitingMac {
                message = awaitingText
                await releaseIfMacArrived()
                return
            }
            if follows(selected) {
                let asked = generation
                // A Stop while the move was awaited has released the hold; it is not taken up again.
                guard await set(selected), asked == generation, await ensureHolding() else { return }
            } else {
                expected = nil  // the Mac's output is not ours to place, so there is nothing to check it against
            }
            _ = await release(onto: selected)
            return
        }
        guard let pick = pending else { return }
        pending = nil
        // Changed by the user or by macOS since the pick: theirs stands.
        guard engine.routeConfiguration.selectedOutputUID == pick.uid, output.defaultOutputUID() == pick.defaultAtPick,
              follows(pick.uid) else { return }
        let asked = generation
        let moved = await set(pick.uid)
        expected = nil  // nothing is held against this move
        // A later switch or release has taken over: a late failure here is not news.
        if !moved, asked == generation {
            message = "Notch Sixty could not move your Mac's sound output. Choose "
                + "\(engine.selectedOutputDevice?.name ?? "the output") in System Settings."
        }
    }

    /// Polls without blocking the main thread, for at most `limit`.
    private func wait(_ limit: Duration, until done: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + limit
        while !done() {
            // A cancelled task no longer sleeps, so polling on would spin the main thread.
            if ContinuousClock.now >= end || isShutDown || Task.isCancelled { return false }
            try? await Task.sleep(for: timing.poll)
        }
        return true
    }
}

extension MacOutputHold {
    /// The real devices. An XCTest host gets inert ones, so no test can move this Mac's output or create a tap on it.
    static func production(
        engine: AudioIOEngine, driver: DriverInputCoordinator?, followsMacOS: @escaping () -> Bool
    ) -> MacOutputHold {
        let testing = ProductProcessEnvironment.isHostingTests
        return MacOutputHold(
            engine: engine,
            output: testing ? InertSystemOutput() as any SystemOutputControlling : CoreAudioSystemOutputController(),
            makeTap: { testing ? InertHoldingTap() as any HoldingTap : CoreAudioHoldingTap() },
            driver: driver, followsMacOS: followsMacOS)
    }
}

/// For an XCTest host only: an output that exists in memory, so a pick in an app-hosted test moves nothing real.
final class InertSystemOutput: SystemOutputControlling {
    private var uid: String?
    func defaultOutputUID() -> String? { uid }
    func setDefaultOutput(uid: String) -> Bool { self.uid = uid; return true }
    func isDevicePresent(uid: String) -> Bool { false }
}

/// For an XCTest host only.
final class InertHoldingTap: HoldingTap {
    private var count = 0
    var runCount: Int { count += 1; return count }
    func start() -> Bool { true }
    func close() {}
}
