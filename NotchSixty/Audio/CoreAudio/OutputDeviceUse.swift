import CoreAudio
import os

/// E30 G30: which devices a measurement, a level session or a clock-offset probe drives outside the engine, and which are
/// having their sample rate changed, so neither starts while the other runs: a sweep would play at a rate it was not made
/// for. The two measurement transports claim their devices for as long as they are open; `changeOutputDeviceRate` claims
/// the output and the devices that share its rate.
///
/// A claim on an aggregate or Multi-Output Device covers the devices inside it too (G47), and one on a member blocks the
/// aggregate. What an aggregate consists of is read once, when the claim is made.
///
/// Control plane only, never an audio callback. Any thread (a lock guards the two tables): transports are built and closed
/// off the main thread too. It knows device IDs, not rates or channels, and adds no latency.
final class OutputDeviceUse: Sendable {
    static let shared = OutputDeviceUse()

    private enum Kind { case measurement, rateChange }
    private struct Tables {
        var measured: [AudioDeviceID: Int] = [:]
        var changing: [AudioDeviceID: Int] = [:]
        mutating func add(_ kind: Kind, _ ids: Set<AudioDeviceID>, _ step: Int) {
            for id in ids {
                switch kind {
                case .measurement: measured[id] = Self.counted(measured[id], step)
                case .rateChange: changing[id] = Self.counted(changing[id], step)
                }
            }
        }
        private static func counted(_ count: Int?, _ step: Int) -> Int? {
            let next = (count ?? 0) + step
            return next > 0 ? next : nil
        }
    }
    private let tables = OSAllocatedUnfairLock(initialState: Tables())
    private let members: @Sendable (AudioDeviceID) -> [AudioDeviceID]

    /// `members`: the devices inside an aggregate, empty for any other; tests replace it.
    init(members: @escaping @Sendable (AudioDeviceID) -> [AudioDeviceID] = AggregateOutputMembers.deviceIDs(ofOutput:)) {
        self.members = members
    }

    /// Held while the devices are in use. `release()` may be called more than once; letting go of the claim releases it too.
    final class Claim: Sendable {
        private let onRelease: OSAllocatedUnfairLock<(@Sendable () -> Void)?>
        fileprivate init(_ release: @escaping @Sendable () -> Void) { onRelease = OSAllocatedUnfairLock(initialState: release) }
        func release() {
            let action = onRelease.withLock { stored in
                defer { stored = nil }
                return stored
            }
            action?()
        }
        deinit { release() }
    }

    /// Throws `OutputSampleRateError.rateChanging` while one of the devices is changing its rate.
    func beginMeasurement(_ deviceIDs: some Sequence<AudioDeviceID>) throws -> Claim {
        try claim(.measurement, Set(deviceIDs), refusal: .rateChanging) { $0.changing }
    }

    /// Throws `OutputSampleRateError.outputInUse` while a measurement uses one of the devices.
    func beginRateChange(_ deviceIDs: some Sequence<AudioDeviceID>) throws -> Claim {
        try claim(.rateChange, Set(deviceIDs), refusal: .outputInUse) { $0.measured }
    }

    private func claim(
        _ kind: Kind, _ devices: Set<AudioDeviceID>, refusal: OutputSampleRateError,
        blockedBy: @Sendable (Tables) -> [AudioDeviceID: Int]
    ) throws -> Claim {
        let ids = devices.union(devices.flatMap(members))  // Core Audio reads: before the lock
        let granted = tables.withLock { tables in
            guard blockedBy(tables).keys.allSatisfy({ !ids.contains($0) }) else { return false }
            tables.add(kind, ids, 1)
            return true
        }
        guard granted else { throw refusal }
        return Claim { [tables] in tables.withLock { $0.add(kind, ids, -1) } }
    }
}
