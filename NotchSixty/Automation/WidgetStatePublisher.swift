import AppKit
import Combine
import Foundation
import WidgetKit

// E16 S3 (behind `e16.automation`): writes the widget state file into the shared app group and asks WidgetKit to reload.
// It is the production consumer of `ControlSnapshotPublisher` (G2). The app reads the same `ControlService.snapshot` the
// intents and the remote panel read; this file only mirrors it. Nothing here touches audio or the render path.

@MainActor
protocol WidgetReloading: AnyObject {
    func reload()
}

@MainActor
final class SystemWidgetReloader: WidgetReloading {
    func reload() {
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetShared.statusWidgetKind)
        for kind in WidgetShared.allControlKinds { ControlCenter.shared.reloadControls(ofKind: kind) }
    }
}

/// Turns a burst of file writes into at most one reload per `minimumInterval`, with a trailing reload so the last change
/// always lands.
struct WidgetReloadCoalescer {
    let minimumInterval: TimeInterval
    private var lastReload: Date?
    private(set) var hasPending = false

    init(minimumInterval: TimeInterval = 1) { self.minimumInterval = minimumInterval }

    /// A file was written. True when a reload should happen now.
    mutating func fileWritten(at now: Date) -> Bool {
        if let lastReload, now.timeIntervalSince(lastReload) < minimumInterval {
            hasPending = true
            return false
        }
        lastReload = now
        hasPending = false
        return true
    }

    /// True when a held reload may go now.
    mutating func flush(at now: Date) -> Bool {
        guard hasPending else { return false }
        if let lastReload, now.timeIntervalSince(lastReload) < minimumInterval { return false }
        lastReload = now
        hasPending = false
        return true
    }
}

@MainActor
final class WidgetStatePublisher {
    private let service: ControlService
    private let snapshots: ControlSnapshotPublisher
    private let store: WidgetStateStore
    private let reloader: WidgetReloading
    private let clock: ControlClock
    private var coalescer: WidgetReloadCoalescer
    private var cancellables = Set<AnyCancellable>()
    private var timer: Timer?
    private let terminationName: Notification.Name
    private var lastEnabled: Bool?
    private var lastPresets: [ControlStateSnapshot.Named] = []
    private var lastSnapshot: ControlStateSnapshot?
    private(set) var writeCount = 0

    init(
        service: ControlService,
        store: WidgetStateStore = WidgetStateStore(),
        reloader: WidgetReloading? = nil,
        clock: ControlClock = SystemControlClock(),
        reloadInterval: TimeInterval = 1,
        terminationName: Notification.Name = NSApplication.willTerminateNotification
    ) {
        self.terminationName = terminationName
        self.service = service
        self.store = store
        self.reloader = reloader ?? SystemWidgetReloader()
        self.clock = clock
        self.snapshots = ControlSnapshotPublisher(service: service, clock: clock)
        self.coalescer = WidgetReloadCoalescer(minimumInterval: reloadInterval)
    }

    /// Writes the first file, then follows changes at up to 10 per second.
    func start(timerInterval: TimeInterval? = 0.1) {
        snapshots.publisher
            .sink { [weak self] snapshot in
                self?.lastSnapshot = snapshot
                self?.writeFile(running: true)
            }
            .store(in: &cancellables)
        tick()
        if let timerInterval {
            timer = Timer.scheduledTimer(withTimeInterval: timerInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
        NotificationCenter.default.mainActorSink(for: terminationName) { [weak self] in self?.stop() }
            .store(in: &cancellables)
    }

    /// One poll: publishes a changed snapshot (coalesced), a changed flag or preset list, and a held reload.
    func tick() {
        snapshots.stateMayHaveChanged()
        snapshots.flush()
        let enabled = service.isAutomationEnabled
        let presets = service.presets.map { ControlStateSnapshot.Named(id: $0.id, name: $0.name) }
        if enabled != lastEnabled || presets != lastPresets { writeFile(running: true) }
        if coalescer.flush(at: clock.now) { reloader.reload() }
    }

    /// The app is quitting: say so, so the widget shows "Open Notch Sixty" instead of stale state.
    func stop() {
        timer?.invalidate()
        timer = nil
        writeFile(running: false)
    }

    private func writeFile(running: Bool) {
        let enabled = service.isAutomationEnabled
        let presets = service.presets.map { ControlStateSnapshot.Named(id: $0.id, name: $0.name) }
        lastEnabled = enabled
        lastPresets = presets
        let file = WidgetStateFile(
            automationEnabled: enabled,
            appRunning: running,
            writtenAt: clock.now,
            snapshot: enabled ? (lastSnapshot ?? service.snapshot) : nil,
            presets: presets)
        guard store.write(file) else { return }
        writeCount += 1
        if !running { reloader.reload() }
        else if coalescer.fileWritten(at: clock.now) { reloader.reload() }
    }
}

extension WidgetCommand {
    /// The one place a widget action becomes a control command. No case maps to arming or output selection.
    var controlCommand: ControlCommand {
        switch self {
        case .setProcessing(let on): return .setProcessing(on)
        case .setMuted(let muted): return .setMuted(muted)
        case .setRoomCorrection(let on): return .setRoomCorrection(on)
        case .selectPreset(let id): return .selectPreset(id)
        }
    }
}

extension AutomationRuntime {
    /// Starts the widget file and routes widget intents through the control service.
    func startWidgetState(service: ControlService) {
        WidgetCommandBridge.handler = { command in
            await service.perform(command.controlCommand).refusalReason
        }
        let publisher = WidgetStatePublisher(service: service)
        widgetState = publisher
        publisher.start()
    }
}
