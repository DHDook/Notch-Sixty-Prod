import Darwin
import Foundation

/// E38 S22 (I9): a main-thread stall probe for tests. E38 S23 (G89): the pass mark is the main thread's own CPU time
/// while the work runs, which a loaded host does not inflate (it delays the main thread but does not make it compute
/// more), so the check does not flake under CI load. A design on the main thread burns its whole cost there; work kept
/// on the main actor (gather, commit, persist) stays far below the budget.
///
/// A main-queue heartbeat every `interval` also records the longest wall-clock gap between beats. That gap catches a
/// main thread that blocks without computing (waiting on a semaphore for the design, say); its budget is generous so
/// scheduling delay on a busy host stays far below it.
@MainActor
final class MainThreadStallProbe {
    /// The most main-thread CPU time the off-main work may cost.
    static let budget: TimeInterval = 0.25
    /// The longest the main thread may go without running a heartbeat.
    static let blockingBudget: TimeInterval = 2.0

    private let interval: TimeInterval
    private var timer: DispatchSourceTimer?
    private var lastBeat: UInt64 = 0
    private var cpuAtStart: UInt64 = 0
    private(set) var longestGap: TimeInterval = 0
    private(set) var mainThreadCPU: TimeInterval = 0
    private(set) var beats = 0

    init(interval: TimeInterval = 0.002) {
        self.interval = interval
    }

    /// CPU time of the calling thread, in nanoseconds (the probe is main-actor isolated, so the main thread's).
    static func threadCPUNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    func start() {
        longestGap = 0
        mainThreadCPU = 0
        beats = 0
        lastBeat = DispatchTime.now().uptimeNanoseconds
        cpuAtStart = Self.threadCPUNanoseconds()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .microseconds(500))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.beat() }
        }
        self.timer = timer
        timer.resume()
    }

    /// Stops the heartbeat and returns the main thread's CPU time since `start`; `longestGap` holds the longest gap,
    /// including the gap from the last beat to now.
    @discardableResult
    func stop() -> TimeInterval {
        beat()
        timer?.cancel()
        timer = nil
        mainThreadCPU = Double(Self.threadCPUNanoseconds() &- cpuAtStart) / 1e9
        return mainThreadCPU
    }

    /// Nil when the main thread stayed responsive (CPU and blocking both under budget), else why not.
    func failure(_ label: String) -> String? {
        if mainThreadCPU >= Self.budget {
            return "\(label): main thread computed \(mainThreadCPU) s (budget \(Self.budget) s)"
        }
        if longestGap >= Self.blockingBudget {
            return "\(label): main thread blocked \(longestGap) s (budget \(Self.blockingBudget) s)"
        }
        return nil
    }

    private func beat() {
        let now = DispatchTime.now().uptimeNanoseconds
        longestGap = max(longestGap, Double(now &- lastBeat) / 1e9)
        lastBeat = now
        beats += 1
    }
}
