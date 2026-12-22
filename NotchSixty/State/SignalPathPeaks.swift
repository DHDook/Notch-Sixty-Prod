import Foundation

// E31 S7 part 3 (G11): what the Signal path page shows at the five meter points of the chain.

/// One of the five meter points, in chain order. Three are meter stages; two are the analyser taps after the EQ and after
/// the dynamics, which record the left and right channels of a stereo graph.
enum SignalPathMeterPoint: String, CaseIterable, Sendable {
    case input, afterEQ, afterDynamics, program, output

    var stageKind: UInt32 {
        switch self {
        case .input: return N60_STAGE_METER_IN.rawValue
        case .afterEQ: return N60_STAGE_ANALYSER_TAP_EQ.rawValue
        case .afterDynamics: return N60_STAGE_ANALYSER_TAP_DYN.rawValue
        case .program: return N60_STAGE_METER_OUT.rawValue
        case .output: return N60_STAGE_FINAL_METER.rawValue
        }
    }

    var title: String {
        switch self {
        case .input: return "Input"
        case .afterEQ: return "After EQ"
        case .afterDynamics: return "After dynamics"
        case .program: return "Before room and output"
        case .output: return "Output"
        }
    }
}

/// The measured peak margin at one point: how far the loudest peak of any lane stayed below full scale since the chain last
/// changed.
struct SignalPathPeakMargin: Equatable, Sendable {
    enum Value: Equatable, Sendable {
        /// The running graph has no meter at this point (the analyser taps on a multichannel or Virtual Speakers output). A
        /// point the overload step-down paused keeps the margin measured before.
        case notMeasured
        /// Nothing louder than the meters' floor was seen yet.
        case silent
        case margin(db: Double, lane: Int)
    }

    var point: SignalPathMeterPoint
    var value: Value

    /// "6.2 dB", with the loudest lane named when there is more than one to choose from.
    func text(laneLabels: [String]) -> String {
        switch value {
        case .notMeasured: return "Not measured"
        case .silent: return "—"
        case .margin(let db, let lane):
            let figure = String(format: "%.1f dB", db)
            guard laneLabels.count > 2, lane < laneLabels.count else { return figure }
            return figure + " · " + laneLabels[lane]
        }
    }
}

/// Holds the highest peak per point and lane and turns it into margins.
struct SignalPathPeakHold: Equatable, Sendable {
    private var held: [UInt32: [Double]] = [:]

    mutating func reset() { held = [:] }

    mutating func merge(_ live: SignalPathLive) {
        for (kind, peaks) in live.peakDBFS {
            let before = held[kind] ?? []
            held[kind] = peaks.enumerated().map { lane, peak in lane < before.count ? max(before[lane], peak) : peak }
        }
    }

    /// The five margins for a graph that carries the stage kinds in `present`.
    func margins(present: Set<UInt32>) -> [SignalPathPeakMargin] {
        SignalPathMeterPoint.allCases.map { point in
            guard present.contains(point.stageKind) else { return SignalPathPeakMargin(point: point, value: .notMeasured) }
            guard let loudest = held[point.stageKind]?.enumerated().max(by: { $0.element < $1.element }),
                  loudest.element > SignalPathLive.floorDB else { return SignalPathPeakMargin(point: point, value: .silent) }
            return SignalPathPeakMargin(point: point, value: .margin(db: 0 - loudest.element, lane: loudest.offset))
        }
    }
}

/// The left and right peaks at the two analyser taps while the Signal path page is on screen. The taps are rings, so each
/// read takes one and a half read intervals and no peak falls between two; the ring holds less than the page's interval at
/// high rates, so this reads faster there. Main actor; the core finds the peak.
@MainActor
final class SignalPathTapPeaks {
    static let bothTaps: UInt8 = 0b11
    private nonisolated static let pageInterval = 0.25
    private nonisolated static let overlap = 1.5

    private let source: EQProgramAnalysisSource
    private let sampleRate: () -> Double
    /// True while the overload step-down has paused the analysers: the taps stay idle.
    private let isPaused: () -> Bool
    private var task: Task<Void, Never>?
    private var holding = false
    private var pending: [UInt32: [Float]] = [:]

    init(source: EQProgramAnalysisSource, sampleRate: @escaping () -> Double, isPaused: @escaping () -> Bool) {
        self.source = source
        self.sampleRate = sampleRate
        self.isPaused = isPaused
    }

    /// The frames of one read and the seconds between two at `sampleRate`.
    nonisolated static func plan(sampleRate: Double) -> (frames: Int, interval: Double) {
        let largest = Int(UnifiedGraphAnalyserTaps.capacityFrames) / 2
        let wanted = Int((sampleRate * pageInterval * overlap).rounded(.up))
        let frames = min(max(wanted, 256), largest)
        return (frames, min(pageInterval, Double(frames) / max(sampleRate, 1) / overlap))
    }

    func begin() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.poll() else { return }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    func end() {
        task?.cancel()
        task = nil
        pending = [:]
        release()
    }

    /// The Equalizer and Meters pages use the same demand. The one that opens as this page closes may have set its own
    /// already; releasing then would leave its curve without audio.
    private func release() {
        guard holding else { return }
        holding = false
        if source.analyserTapDemand == Self.bothTaps { source.setAnalyserTapDemand(0) }
    }

    /// One read of both taps (also called by tests). Returns the seconds to the next one. The demand is set again
    /// whenever nothing holds it: a restarted session starts without it, and a page that is closing may clear it after this one
    /// opened. A demand another page set since then is left alone.
    @discardableResult
    func poll() -> Double {
        let rate = sampleRate()
        guard source.isAnalysisRunning, rate > 0 else { return Self.pageInterval }
        guard !isPaused() else {
            release()
            return Self.pageInterval
        }
        source.setAnalyserTapsInstalled(true)
        if !holding || source.analyserTapDemand == 0 {
            holding = true
            source.setAnalyserTapDemand(Self.bothTaps)
        }
        let plan = Self.plan(sampleRate: rate)
        guard source.analyserTapsAvailable else { return plan.interval }
        for point in [SignalPathMeterPoint.afterEQ, .afterDynamics] {
            guard let window = source.analyserTapWindow(afterDynamics: point == .afterDynamics, frames: plan.frames),
                  window.sampleRate == rate else { continue }
            let peaks = [window.left, window.right].map { lane in
                lane.withUnsafeBufferPointer { n60_measure_peak_abs($0.baseAddress, UInt64($0.count)) }
            }
            let before = pending[point.stageKind] ?? [0, 0]
            pending[point.stageKind] = [max(before[0], peaks[0]), max(before[1], peaks[1])]
        }
        return plan.interval
    }

    /// The peaks since the last take, by stage kind; empty when nothing was read since.
    func take() -> [UInt32: [Float]] {
        defer { pending = [:] }
        return pending
    }
}

/// The chain a spec describes, for "is this still the same chain": every value counts except those that move while it stays
/// the same one, which are the head pose of a Virtual Speakers stage (its first three parameters) and the demand of the
/// analyser taps, which only record. A head profile can hold 64 MB of responses, so nothing is copied: the spec is kept as it
/// was published, and two chains that share a stage's storage are equal without a look at it (E31 S7 part 4, G34).
struct SignalPathChain: Equatable {
    let spec: UnifiedGraphSpec

    static func == (a: Self, b: Self) -> Bool {
        guard a.spec.stages.count == b.spec.stages.count else { return false }
        var (left, right) = (a.spec, b.spec)
        left.stages = []
        right.stages = []
        return left == right && zip(a.spec.stages, b.spec.stages).allSatisfy(sameStage)
    }

    private static func sameStage(_ a: UnifiedGraphStageSpec, _ b: UnifiedGraphStageSpec) -> Bool {
        guard a.params.count == b.params.count else { return false }
        var (left, right) = (a, b)
        left.params = []
        right.params = []
        guard left == right else { return false }
        let moving: Int
        switch a.kind {
        case N60_STAGE_BINAURAL.rawValue where a.params.count >= 5: moving = 3
        case N60_STAGE_ANALYSER_TAP_EQ.rawValue, N60_STAGE_ANALYSER_TAP_DYN.rawValue: moving = a.params.count
        default: moving = 0
        }
        return a.params.withUnsafeBytes { x in
            b.params.withUnsafeBytes { y in
                let skip = moving * MemoryLayout<Float>.stride
                guard let p = x.baseAddress, let q = y.baseAddress, p != q, x.count > skip else { return true }
                return memcmp(p + skip, q + skip, x.count - skip) == 0
            }
        }
    }
}
