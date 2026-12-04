import Foundation

/// The compiled MIMO treatment FIR matrix and its limits (the PR74 Swift compiler that built it was deleted in E23
/// S9; `MIMORoomTreatmentCoreDesigner` builds taps in the core). Control plane only.
struct MIMORoomTreatmentFIRCompileConfiguration: Equatable, Sendable {
    var tapCount = 4_096
    var transitionWidthHz = 15.0
    var maximumEdgeEnergyFraction = 0.12
    var maximumCoefficientOvershootDB = 0.35
    var maximumColumnPowerOvershootDB = 0.35
    var maximumPerSourcePowerOvershootDB = 0.35

    static let conservative = MIMORoomTreatmentFIRCompileConfiguration()
}

struct MIMORoomTreatmentFIRCompileDiagnostics: Equatable, Sendable {
    let maximumEdgeEnergyFraction: Double
    let maximumCoefficientMagnitude: Double
    let maximumColumnPower: Double
    let maximumPerSourcePower: Double
    let maximumCoefficientOvershootDB: Double
    let maximumColumnPowerOvershootDB: Double
    let maximumPerSourcePowerOvershootDB: Double
}

struct MIMORoomTreatmentFIRProgram: Equatable, Sendable {
    let sampleRate: Double
    let sources: [MultichannelCalibrationSource]
    let tapCount: Int
    let declaredLatencyFrames: Int
    let engineLatencyFrames: Int
    /// Flattened [output source][input target][tap].
    let taps: [Float]
    let diagnostics: MIMORoomTreatmentFIRCompileDiagnostics

    var totalLatencyFrames: Int {
        declaredLatencyFrames + engineLatencyFrames
    }

    var simulationOnly: Bool { true }

    func tap(
        outputSourceIndex: Int,
        inputTargetIndex: Int,
        tapIndex: Int
    ) -> Float? {
        let count = sources.count
        guard outputSourceIndex >= 0,
              outputSourceIndex < count,
              inputTargetIndex >= 0,
              inputTargetIndex < count,
              tapIndex >= 0,
              tapIndex < tapCount else {
            return nil
        }
        let offset =
            ((outputSourceIndex * count + inputTargetIndex) * tapCount)
            + tapIndex
        return taps[offset]
    }
}
