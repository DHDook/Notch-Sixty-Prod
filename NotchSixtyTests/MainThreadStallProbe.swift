import Darwin
import Foundation

/// E38 S22 (I9): a main-thread stall probe for tests. E38 S23 (G89): the pass mark is the longest stretch of main-thread
/// CPU time between two heartbeats, which host load does not inflate (a loaded host delays the main thread but does not
/// make it compute more), so the check does not flake on CI. A design on the main thread computes in one stretch and
/// shows its whole cost; gather, commit and persist are short stretches.
///
/// Total main-thread CPU is not the pass mark: the test host is the app, and its own main-thread work (run-loop
/// wakeups, UI and timers) is spread thinly over the whole test, about 40 ms per second on a fast Mac and several
/// times that on CI, so a long off-main design added 0.3-0.6 s of it on CI while no design ran on the main thread.
/// `mainThreadCPU` still reports the total for messages.
///
/// The heartbeat also records the longest wall-clock gap between beats. That catches a main thread that blocks without
/// computing (waiting on a semaphore for the design, say); its budget is generous so scheduling delay on a busy host
/// stays far below it.
@MainActor
final class MainThreadStallProbe {
    /// The most main-thread CPU time one stretch of the work may cost.
    static let budget: TimeInterval = 0.25
    /// The longest the main thread may go without running a heartbeat.
    static let blockingBudget: TimeInterval = 2.0

    private let interval: TimeInterval
    private var timer: DispatchSourceTimer?
    private var lastBeat: UInt64 = 0
    private var cpuAtStart: UInt64 = 0
    private var cpuAtLastBeat: UInt64 = 0
    private(set) var longestGap: TimeInterval = 0
    /// The most main-thread CPU time between two heartbeats (the pass mark).
    private(set) var longestBurst: TimeInterval = 0
    /// All main-thread CPU time between `start` and `stop`, the test host's own work included.
    private(set) var mainThreadCPU: TimeInterval = 0
    private(set) var beats = 0

    init(interval: TimeInterval = 0.02) {
        self.interval = interval
    }

    /// CPU time of the calling thread, in nanoseconds (the probe is main-actor isolated, so the main thread's).
    static func threadCPUNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    func start() {
        longestGap = 0
        longestBurst = 0
        mainThreadCPU = 0
        beats = 0
        lastBeat = DispatchTime.now().uptimeNanoseconds
        cpuAtStart = Self.threadCPUNanoseconds()
        cpuAtLastBeat = cpuAtStart
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.beat() }
        }
        self.timer = timer
        timer.resume()
    }

    /// Stops the heartbeat and returns the longest main-thread CPU stretch; the stretch and gap since the last beat
    /// count.
    @discardableResult
    func stop() -> TimeInterval {
        beat()
        timer?.cancel()
        timer = nil
        mainThreadCPU = Double(Self.threadCPUNanoseconds() &- cpuAtStart) / 1e9
        return longestBurst
    }

    /// Nil when the main thread stayed responsive (no long CPU stretch, no long block), else why not.
    func failure(_ label: String) -> String? {
        if longestBurst >= Self.budget {
            return "\(label): main thread computed \(longestBurst) s in one stretch (budget \(Self.budget) s; "
                + "\(mainThreadCPU) s in all)"
        }
        if longestGap >= Self.blockingBudget {
            return "\(label): main thread blocked \(longestGap) s (budget \(Self.blockingBudget) s)"
        }
        return nil
    }

    private func beat() {
        let cpu = Self.threadCPUNanoseconds()
        let now = DispatchTime.now().uptimeNanoseconds
        longestBurst = max(longestBurst, Double(cpu &- cpuAtLastBeat) / 1e9)
        longestGap = max(longestGap, Double(now &- lastBeat) / 1e9)
        cpuAtLastBeat = cpu
        lastBeat = now
        beats += 1
    }
}
