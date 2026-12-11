import Foundation

/// E38 S21 (I9): a main-thread stall probe for tests. It schedules a heartbeat on the main queue every
/// `interval` and records the longest gap between beats; a gap longer than the budget means the main thread was
/// blocked (a design ran on it) for about that long. The app has no main-thread watchdog; this is the test-side one.
@MainActor
final class MainThreadStallProbe {
    /// The longest the main thread may be blocked while a design runs. A design on the main thread takes from tens
    /// of milliseconds to seconds at high rates; work kept on the main actor (gather, commit, persist) stays far below.
    static let budget: TimeInterval = 0.25

    private let interval: TimeInterval
    private var timer: DispatchSourceTimer?
    private var lastBeat: UInt64 = 0
    private(set) var longestGap: TimeInterval = 0
    private(set) var beats = 0

    init(interval: TimeInterval = 0.002) {
        self.interval = interval
    }

    func start() {
        longestGap = 0
        beats = 0
        lastBeat = DispatchTime.now().uptimeNanoseconds
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .microseconds(500))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.beat() }
        }
        self.timer = timer
        timer.resume()
    }

    /// Stops the heartbeat and returns the longest gap, including the gap from the last beat to now.
    @discardableResult
    func stop() -> TimeInterval {
        beat()
        timer?.cancel()
        timer = nil
        return longestGap
    }

    private func beat() {
        let now = DispatchTime.now().uptimeNanoseconds
        longestGap = max(longestGap, Double(now &- lastBeat) / 1e9)
        lastBeat = now
        beats += 1
    }
}
