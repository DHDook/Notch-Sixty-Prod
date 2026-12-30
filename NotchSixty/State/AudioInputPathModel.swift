import Combine
import Foundation

/// E36 S4: which capture path the user wants. The tap is the default and never changes unless the user chooses the driver.
enum AudioInputPath: String, Equatable, Sendable {
    case processTap
    case virtualDriver
}

/// What one driver status shows in Settings: pure text and the actions on offer, so every status is testable without a view.
struct AudioInputPathPresentation: Equatable {
    enum Action: Equatable {
        case openDownloadPage
        case recheck
    }

    let headline: String
    let detail: String
    let actions: [Action]
    /// The driver switch is available only when the app can take the driver path.
    let canSwitchToDriver: Bool
    /// Why the switch is greyed out, shown beside it so a click that does nothing is explained; nil when it works.
    var switchUnavailableReason: String? { canSwitchToDriver ? nil : headline }
    /// E36 S7: a non-blocking notice when the installed driver still works but is older than this app's current protocol.
    /// Pure text from the version the driver reports; the app never fetches a version list (it makes no network request).
    let updateNotice: String?

    init(status: DriverStatus, currentVersion: UInt32 = VirtualDeviceProtocol.currentVersion) {
        canSwitchToDriver = status.isUsable
        switch status {
        case .installed(let version), .inUse(let version):
            updateNotice = version < currentVersion
                ? "A newer driver is available (installed protocol \(version), current \(currentVersion)). The installed driver still works. Run the new installer yourself to update; Notch Sixty never updates it."
                : nil
        case .needsUpdate, .notInstalled, .unknownVersion, .leaseRefused:
            updateNotice = nil
        }
        switch status {
        case .notInstalled:
            headline = "Driver not installed"
            detail = "The optional Notch Sixty virtual audio driver is not on this Mac. Audio keeps using the default capture path."
            actions = [.openDownloadPage, .recheck]
        case .installed(let version):
            headline = "Driver installed (protocol \(version))"
            detail = "Ready. Choose it in the Dashboard's Input picker to send other apps' audio through the driver instead of the default capture path."
            actions = version < currentVersion ? [.openDownloadPage, .recheck] : [.recheck]
        case .needsUpdate(let version):
            headline = "Driver needs an update (protocol \(version))"
            detail = "The installed driver is older than this app accepts. Download the current installer and run it; Notch Sixty never installs or updates the driver itself."
            actions = [.openDownloadPage, .recheck]
        case .unknownVersion(let version):
            headline = "Unknown driver version (\(version))"
            detail = "This app does not speak that driver version. Update Notch Sixty, or reinstall the matching driver. The driver path stays off."
            actions = [.openDownloadPage, .recheck]
        case .inUse(let version):
            headline = "Driver in use (protocol \(version))"
            detail = "Audio is flowing through the driver."
            actions = version < currentVersion ? [.openDownloadPage, .recheck] : [.recheck]
        case .leaseRefused(let code):
            headline = "Driver refused the connection (error \(code))"
            detail = "The driver is installed and the right version, but it did not accept this app. Check again, or reinstall the driver."
            actions = [.openDownloadPage, .recheck]
        }
    }

    /// E36 S7 (G22): the programme layouts the driver carries. 3.1, 5.1.2 and 9.1.6 have no protocol code (decided: they stay
    /// on the tap path; a new code would need a driver protocol bump for layouts almost nothing sends).
    static let supportedLayoutsNote =
        "The driver carries stereo, 5.1, 7.1, 5.1.4 and 7.1.4 programs. 3.1, 5.1.2 and 9.1.6 are not supported on the driver path; use the default capture path for them."

    static let switchLocationNote = "Turn the driver on or off with the Input picker on the Dashboard."

    static let crashWarning =
        "If Notch Sixty stops unexpectedly while the driver path is on, macOS goes back to a real output within a few seconds and plays it unprocessed. With active speakers (no passive crossover) that can be very loud or unbalanced, so turn the volume down before using the driver path."

    /// E36 S7 placeholder (owner, 28 Nov 2026): the driver repository's releases page. The repository may be private, so the
    /// link works only for the owner until the official public download location exists (E18 replaces this constant). The
    /// app only opens the page in the browser; it never downloads, installs or runs the installer.
    static let driverDownloadPage = URL(string: "https://github.com/DHDook/Notch-Sixty-Prod-Driver/releases")

    static let sheetTitle = "Set up the virtual audio driver"
    static let sheetBody =
        "The driver is an optional add-on that gives Notch Sixty its own audio input without the capture indicator. Notch Sixty works fully without it. It is a separate download with its own installer: you run the installer yourself, and Notch Sixty only detects it. The app never downloads, installs, updates or removes the driver."
    static let downloadUnavailable = "The download page is not published yet."
}

/// E36 G57: the path the Dashboard names as in use; the text of the Input picker's choices (E36 S10).
struct DashboardInputPresentation: Equatable {
    let text: String
    let help: String

    init(driverInUse: Bool) {
        text = driverInUse ? "Virtual driver" : "System capture"
        help = driverInUse
            ? "Notch Sixty hears the audio your apps send to the virtual audio driver, which is the Mac's sound output while the driver is in use."
            : "Notch Sixty hears the audio your apps send to the selected output."
    }
}

/// Drives the "Audio input path" Settings section. The status comes from an injected closure (the read-only driver probe in
/// production, a fake in tests). With a `coordinator` (E36 S5) the switch goes through `switchingInput`, the default-output
/// takeover and the lease; without one (S4 tests) it only calls `onSwitch`.
@MainActor
final class AudioInputPathModel: ObservableObject {
    @Published private(set) var status: DriverStatus
    @Published private(set) var selectedPath: AudioInputPath = .processTap
    @Published var isShowingSetupSheet = false
    /// Set while the driver path is chosen but the driver is missing, stale or refused; never a silent tap fallback.
    @Published private(set) var waitingMessage: String?
    let coordinator: DriverInputCoordinator?
    /// E36 S3b: the engine half of the switch; the product controller attaches the engine once it exists.
    var engineSwitcher: DriverEngineSwitcher?
    /// E36 S8: told after every switch and poll, so the processing-off coordinator follows the input path.
    var onPathActivity: (() -> Void)?
    /// E36 S6b: automatic sample-rate following (off by default); nil in tests that do not need it.
    var rateFollower: DriverRateFollower?
    @Published private(set) var rateFollowingEnabled = false
    /// E36 G74: how far the reported delay moved under something playing; nil hides the note.
    @Published private(set) var delayChangeSeconds: Double?
    private var delayWatch = DriverDelayWatch()
    /// The off-main playback read in flight; one at a time.
    private(set) var playbackRead: Task<Void, Never>?
    private let playbackProbe: @Sendable () -> Bool
    private let now: () -> TimeInterval

    let downloadURL: URL?
    private let probe: () -> DriverStatus
    private let openURL: (URL) -> Void
    private let onSwitch: (AudioInputPath) -> Void
    private let outputObserver: (any DefaultOutputChangeObserving)?

    init(
        probe: @escaping () -> DriverStatus,
        downloadURL: URL?,
        openURL: @escaping (URL) -> Void,
        onSwitch: @escaping (AudioInputPath) -> Void = { _ in },
        coordinator: DriverInputCoordinator? = nil,
        outputObserver: (any DefaultOutputChangeObserving)? = nil,
        playbackProbe: @escaping @Sendable () -> Bool = DriverPlaybackProbe.system,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.playbackProbe = playbackProbe
        self.now = now
        self.outputObserver = outputObserver
        self.coordinator = coordinator
        self.probe = probe
        self.downloadURL = downloadURL
        self.openURL = openURL
        self.onSwitch = onSwitch
        status = probe()
    }

    var presentation: AudioInputPathPresentation { AudioInputPathPresentation(status: status) }
    var canOpenDownloadPage: Bool { downloadURL != nil }
    /// E36 G57: the driver is really carrying the audio, not merely chosen, waiting beside the tap or refused.
    var driverInUse: Bool {
        guard selectedPath == .virtualDriver, waitingMessage == nil, case .inUse = status else { return false }
        return true
    }
    var dashboardInput: DashboardInputPresentation { DashboardInputPresentation(driverInUse: driverInUse) }
    /// E36 S10: the Dashboard offers the choice only while the path is watched; false leaves it the plain line.
    var offersDriverPath: Bool { coordinator != nil && isMonitoring }
    /// The driver can be chosen, or already is (so it can be shown, and the tap chosen instead).
    var canChooseDriver: Bool { status.isUsable || selectedPath == .virtualDriver }
    /// A chosen driver that is not carrying the audio says so, so the picker never passes it off as in use; the caption
    /// below the row says what carries the audio meanwhile.
    var driverChoiceTitle: String {
        selectedPath == .virtualDriver && !driverInUse
            ? "Virtual driver (waiting)" : DashboardInputPresentation(driverInUse: true).text
    }
    /// Why the choice is waiting, or why the driver cannot be chosen.
    var dashboardInputCaption: String? {
        if let waitingMessage { return waitingMessage }
        if selectedPath == .processTap, let reason = presentation.switchUnavailableReason {
            return "Virtual audio driver not available. \(reason); see Settings."
        }
        return nil
    }
    /// Every driver-only feature with its availability and "Needs the driver" note (E36 S6a; one registry).
    var unlocks: [DriverUnlockPresentation] { DriverUnlockRegistry.presentation(path: selectedPath, status: status) }

    /// Whether rate following can act now: the driver path is on and the driver is in use.
    var rateFollowingAvailable: Bool {
        DriverUnlockRegistry.isAvailable(.automaticRateFollowing, path: selectedPath, status: status)
    }

    func setRateFollowing(_ enabled: Bool) {
        rateFollower?.isEnabled = enabled
        rateFollowingEnabled = rateFollower?.isEnabled ?? false
        engineSwitcher?.setFollowsPlayerRate(rateFollowingEnabled)
    }

    func refresh() {
        refreshStatusAndPath()
        // After the status and path are current, so a driver that just went away stops following at once.
        // A DAC that refuses the player's rate leaves the two apart, which plays as silence: bring the driver back.
        if case .failed? = rateFollower?.tick(driverInUse: rateFollowingAvailable) {
            engineSwitcher?.setFollowsPlayerRate(false)
            engineSwitcher?.setFollowsPlayerRate(rateFollowingEnabled)
        }
        updateDelayNote()
    }

    func dismissDelayNote() {
        delayWatch.dismiss()
        set(\.delayChangeSeconds, delayWatch.changeSeconds)
    }

    /// Off the driver path the note goes at once and nothing is read.
    private func updateDelayNote() {
        guard driverInUse, coordinator?.reportedDelaySeconds != nil else { return observeDelay(playing: false) }
        guard playbackRead == nil else { return }
        let probe = playbackProbe
        playbackRead = Task { @MainActor [weak self] in
            let playing = await Task.detached(priority: .utility) { probe() }.value
            self?.observeDelay(playing: playing)
            self?.playbackRead = nil
        }
    }

    private func observeDelay(playing: Bool) {
        delayWatch.update(
            delaySeconds: coordinator?.reportedDelaySeconds, driverInUse: driverInUse, playing: playing, now: now())
        set(\.delayChangeSeconds, delayWatch.changeSeconds)
    }

    /// Assigns only a different value, so the two-second poll announces nothing while nothing changes.
    private func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AudioInputPathModel, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    private func refreshStatusAndPath() {
        set(\.status, probe())
        if let coordinator {
            coordinator.reconcile()
            publish(coordinator)
            return
        }
        // A driver that went away or became unusable cannot stay selected in the UI.
        if selectedPath == .virtualDriver, !status.isUsable { set(\.selectedPath, .processTap) }
    }

    /// The choice stands while waiting; only the coordinator takes the driver path back.
    private func publish(_ coordinator: DriverInputCoordinator) {
        set(\.waitingMessage, coordinator.statusMessage)
        set(\.selectedPath, coordinator.path)
        onPathActivity?()
    }

    /// The macOS default output changed (listener; the poll is the backup).
    func defaultOutputChanged() {
        guard let coordinator else { return }
        coordinator.defaultOutputChanged()
        set(\.status, probe())
        publish(coordinator)
        if !driverInUse { observeDelay(playing: false) }
    }

    func openDownloadPage() {
        guard let url = downloadURL else { return }
        openURL(url)
    }

    /// The switch. Refuses the driver path when the status does not allow it.
    func select(_ path: AudioInputPath) {
        if path == .virtualDriver, !status.isUsable { return }
        guard path != selectedPath else { return }
        launchChoiceSettled = true  // the user's own choice stands over the remembered one
        if let coordinator {
            selectedPath = coordinator.switchTo(path)
            waitingMessage = coordinator.statusMessage
            status = probe()
            onPathActivity?()
            if !driverInUse { observeDelay(playing: false) }
            return
        }
        selectedPath = path
        onSwitch(path)
        onPathActivity?()
    }

    private var launchChoiceSettled = false

    /// E36 G58: a remembered driver choice still to be applied. Monitoring runs only with the driver feature on.
    var hasRememberedChoiceToApply: Bool {
        !launchChoiceSettled && monitorTask != nil && selectedPath == .processTap && coordinator?.remembersDriver == true
    }

    /// Launch, before anything starts: recovers from a crash and drops a remembered driver choice whose output was changed
    /// while the app was closed (E36 S10).
    func recoverAtLaunch() {
        guard let coordinator else { return }
        coordinator.recoverAfterCrash()
        publish(coordinator)
    }

    /// Launch: takes the remembered driver path before `start` (what launch starts anyway), so processing never starts on
    /// the tap first. `start` is given true when the path was taken. The driver stays the Mac's output only if a session
    /// then runs; otherwise, and when `blocker` or the driver refuses, the app is on normal capture with a message, the
    /// choice is kept, and `afterFallback` runs if a taken path had to be given up. Once per run.
    func applyingRememberedChoice(
        blocker: () -> String?, sessionRunning: () -> Bool, afterFallback: () -> Void = {},
        start: (_ tookDriver: Bool) async -> Void
    ) async {
        guard hasRememberedChoiceToApply, let coordinator else { return await start(false) }
        launchChoiceSettled = true
        var failure = blocker()
        let tookDriver: Bool
        if failure == nil {
            failure = coordinator.restoreRememberedDriver()
            tookDriver = failure == nil
            set(\.status, probe())
            publish(coordinator)
        } else {
            tookDriver = false
        }
        // A takeover macOS has not announced yet (G49) is waited for, so nothing starts on the tap first and the session
        // check below still happens. The listener engages it; the poll gives up.
        while coordinator.isAwaitingTakeover, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        await start(tookDriver && coordinator.path == .virtualDriver)
        if tookDriver {
            // Lost or switched off meanwhile: the coordinator has already said so.
            guard coordinator.path == .virtualDriver, !coordinator.isAwaitingTakeover, !sessionRunning() else { return }
            failure = "No audio session could be kept running on it."
        }
        guard let failure, coordinator.remembersDriver, tookDriver || coordinator.path == .processTap else { return }
        coordinator.declineRemembered(failure)
        set(\.status, probe())
        publish(coordinator)
        if tookDriver { afterFallback() }
    }

    private var monitorTask: Task<Void, Never>?
    @Published private(set) var isMonitoring = false

    /// Re-checks the driver every two seconds, so a driver that vanishes or returns is noticed without opening Settings.
    func startMonitoring(everySeconds interval: Double = 2) {
        guard monitorTask == nil else { return }
        isMonitoring = true
        outputObserver?.start { [weak self] in
            Task { @MainActor [weak self] in self?.defaultOutputChanged() }
        }
        monitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                self?.refresh()
            }
        }
    }

    func stopMonitoring() {
        outputObserver?.stop()
        monitorTask?.cancel()
        monitorTask = nil
        isMonitoring = false
    }

    /// Production wiring (E36 S5): real Core Audio status, system output and persisted previous-output record.
    /// `latencySource` supplies the total added delay plus the DAC latency; production passes `LipSyncLatencySource` (E31 S3,
    /// closes E36 G13).
    static func production(
        openURL: @escaping (URL) -> Void, latencySource: @escaping () -> DriverLatencyInputs?
    ) -> AudioInputPathModel {
        let access = SystemHALPropertyStore()
        let driver = DriverStatusModel(
            discovery: DriverDiscovery(access: access),
            lease: DriverLeaseWriter(access: access))
        let switcher = DriverEngineSwitcher(request: {
            guard let plugIn = driver.plugIn, let group = DriverCaptureAttachment.appGroupID() else { return nil }
            return DriverCaptureSelection.Request(
                plugIn: plugIn, appGroupID: group, access: access,
                followsPlayerRate: { UserDefaultsRateFollowingStore().isEnabled })
        })
        let coordinator = DriverInputCoordinator(
            driver: driver, output: CoreAudioSystemOutputController(), store: UserDefaultsPreviousOutputStore(),
            hooks: switcher.hooks, latency: DriverLatencyReporter(access: access), latencySource: latencySource,
            choice: UserDefaultsDriverChoiceStore())
        let model = AudioInputPathModel(
            probe: { driver.refresh() }, downloadURL: AudioInputPathPresentation.driverDownloadPage, openURL: openURL, coordinator: coordinator,
            outputObserver: CoreAudioDefaultOutputChangeObserver())
        model.engineSwitcher = switcher
        let follower = DriverRateFollower(
            store: UserDefaultsRateFollowingStore(),
            ports: DriverRateFollowingSystem.ports(engine: { [weak switcher] in switcher?.rateFollowingEngine }))
        model.rateFollower = follower
        model.rateFollowingEnabled = follower.isEnabled
        return model
    }
}
