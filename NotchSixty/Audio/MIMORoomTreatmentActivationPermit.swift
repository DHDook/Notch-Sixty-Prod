import Foundation

struct MIMORoomTreatmentActivationPermit: Equatable, Sendable {
    let issuedAt: Date
    let hardwareConfirmedAt: Date
    let sampleRate: Double
    let sources: [MultichannelCalibrationSource]
    let tapCount: Int
    let declaredLatencyFrames: Int
    let engineLatencyFrames: Int
    let totalLatencyFrames: Int
    let verifiedSpatialRMSErrorImprovementDB: Double

    private init(
        issuedAt: Date,
        hardwareConfirmedAt: Date,
        sampleRate: Double,
        sources: [MultichannelCalibrationSource],
        tapCount: Int,
        declaredLatencyFrames: Int,
        engineLatencyFrames: Int,
        totalLatencyFrames: Int,
        verifiedSpatialRMSErrorImprovementDB: Double
    ) {
        self.issuedAt = issuedAt
        self.hardwareConfirmedAt = hardwareConfirmedAt
        self.sampleRate = sampleRate
        self.sources = sources
        self.tapCount = tapCount
        self.declaredLatencyFrames = declaredLatencyFrames
        self.engineLatencyFrames = engineLatencyFrames
        self.totalLatencyFrames = totalLatencyFrames
        self.verifiedSpatialRMSErrorImprovementDB =
            verifiedSpatialRMSErrorImprovementDB
    }

    /// The only product-side permit factory.
    ///
    /// A permit is a control-plane proof object only. It does not arm a runtime,
    /// publish a graph, start Core Audio or write to physical outputs.
    static func make(
        firProgram: MIMORoomTreatmentFIRProgram,
        sourceSafety: [MIMORoomTreatmentSourceSafetyDeclaration],
        verification: MIMORoomTreatmentVerificationReport?,
        hardwareAcceptance: MIMORoomTreatmentHardwareAcceptance?,
        issuedAt: Date = Date()
    ) -> MIMORoomTreatmentActivationPermit? {
        let compilerLimits =
            MIMORoomTreatmentFIRCompileConfiguration.conservative
        guard firProgram.sampleRate.isFinite,
              firProgram.sampleRate > 0,
              !firProgram.sources.isEmpty,
              firProgram.sources.count <= Int(N60_MIMO_FIR_MAX_CHANNELS),
              firProgram.tapCount >= 512,
              firProgram.tapCount <= Int(N60_MIMO_FIR_MAX_TAPS),
              firProgram.tapCount.isMultiple(of: 2),
              firProgram.tapCount.nonzeroBitCount == 1,
              firProgram.taps.count
                == firProgram.sources.count
                    * firProgram.sources.count
                    * firProgram.tapCount,
              firProgram.taps.allSatisfy(\.isFinite),
              firProgram.declaredLatencyFrames == firProgram.tapCount / 2,
              firProgram.engineLatencyFrames
                == Int(N60_MIMO_FIR_PARTITION_FRAMES),
              firProgram.totalLatencyFrames
                == firProgram.declaredLatencyFrames
                    + firProgram.engineLatencyFrames,
              firProgram.diagnostics.maximumEdgeEnergyFraction
                <= compilerLimits.maximumEdgeEnergyFraction,
              firProgram.diagnostics.maximumCoefficientOvershootDB
                <= compilerLimits.maximumCoefficientOvershootDB,
              firProgram.diagnostics.maximumColumnPowerOvershootDB
                <= compilerLimits.maximumColumnPowerOvershootDB,
              firProgram.diagnostics.maximumPerSourcePowerOvershootDB
                <= compilerLimits.maximumPerSourcePowerOvershootDB else {
            return nil
        }

        let gate = MIMORoomTreatmentDeploymentGate().evaluate(
            firProgram: firProgram,
            sourceSafety: sourceSafety,
            verification: verification,
            hardwareAcceptance: hardwareAcceptance
        )
        guard gate.status == .eligibleForFutureLiveIntegration,
              gate.blockingReasons.isEmpty,
              let verification,
              verification.accepted,
              verification.sources == firProgram.sources,
              abs(verification.sampleRate - firProgram.sampleRate) < 0.5,
              let hardwareAcceptance,
              hardwareAcceptance.isComplete,
              hardwareAcceptance.sourceCount == firProgram.sources.count,
              abs(hardwareAcceptance.sampleRate - firProgram.sampleRate) < 0.5 else {
            return nil
        }

        return MIMORoomTreatmentActivationPermit(
            issuedAt: issuedAt,
            hardwareConfirmedAt: hardwareAcceptance.confirmedAt,
            sampleRate: firProgram.sampleRate,
            sources: firProgram.sources,
            tapCount: firProgram.tapCount,
            declaredLatencyFrames: firProgram.declaredLatencyFrames,
            engineLatencyFrames: firProgram.engineLatencyFrames,
            totalLatencyFrames: firProgram.totalLatencyFrames,
            verifiedSpatialRMSErrorImprovementDB:
                verification.spatialRMSErrorImprovementDB
        )
    }
}
