import XCTest
@testable import NotchSixty

/// E21 S15 part 3e (G104, G109): the Quiet Zone tonal maths and the speaker-driver bus scalars moved to the core. The
/// `Old*` helpers below are copies of the Swift that was replaced (kept only here, as the parity reference). The core
/// keeps the same operation order with floating-point contraction off, so most comparisons are exact; the FIR bin, tone
/// phasor and stereo solve allow a last-bit difference (1e-12 relative) because the optimised core build folds
/// `pow(x, 2)` to `x * x` and pairs `sin`/`cos` into one call. Inputs are seeded and cover the eight standard rates.
/// Nothing here arms, enables or authorises a live path.
final class QuietZoneMathsCoreParityTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    // MARK: Old Swift reference (copied from the pre-3e sources)

    private struct OldC: Equatable {
        var re: Double
        var im: Double
        var magnitude: Double { hypot(re, im) }
        var phase: Double { atan2(im, re) }
        var conjugate: OldC { OldC(re: re, im: -im) }
        static func + (a: OldC, b: OldC) -> OldC { OldC(re: a.re + b.re, im: a.im + b.im) }
        static func - (a: OldC, b: OldC) -> OldC { OldC(re: a.re - b.re, im: a.im - b.im) }
        static prefix func - (a: OldC) -> OldC { OldC(re: -a.re, im: -a.im) }
        static func * (a: OldC, b: OldC) -> OldC {
            OldC(re: a.re * b.re - a.im * b.im, im: a.re * b.im + a.im * b.re)
        }
        static func * (a: OldC, s: Double) -> OldC { OldC(re: a.re * s, im: a.im * s) }
        static func / (a: OldC, s: Double) -> OldC { OldC(re: a.re / s, im: a.im / s) }
        static func / (a: OldC, b: OldC) -> OldC {
            let d = b.re * b.re + b.im * b.im
            guard d.isFinite, d > 1.0e-24 else { return OldC(re: .nan, im: .nan) }
            return OldC(re: (a.re * b.re + a.im * b.im) / d, im: (a.im * b.re - a.re * b.im) / d)
        }
        var unitPhase: OldC? {
            let size = magnitude
            guard size.isFinite, size > 1.0e-12 else { return nil }
            return self / size
        }
        init(re: Double, im: Double) { self.re = re; self.im = im }
        init(_ z: ActiveQuietZoneComplex) { self.init(re: z.real, im: z.imaginary) }
        var new: ActiveQuietZoneComplex { ActiveQuietZoneComplex(real: re, imaginary: im) }
    }

    private static func oldFIRBin(_ ir: [Float], _ f: Double, _ rate: Double) -> OldC {
        let omega = 2 * Double.pi * f / rate
        var real = 0.0
        var imaginary = 0.0
        for (index, value) in ir.enumerated() {
            let phase = omega * Double(index)
            let sample = Double(value)
            real += sample * cos(phase)
            imaginary -= sample * sin(phase)
        }
        return OldC(re: real, im: imaginary)
    }

    private static func oldTonePhasor(_ samples: [Float], _ f: Double, _ rate: Double) -> OldC {
        let omega = 2 * Double.pi * f / rate
        let denominator = Double(samples.count - 1)
        var real = 0.0
        var imaginary = 0.0
        var windowSum = 0.0
        for index in samples.indices {
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / denominator)
            let sample = Double(samples[index]) * window
            let phase = omega * Double(index)
            real += sample * cos(phase)
            imaginary -= sample * sin(phase)
            windowSum += window
        }
        let scale = 2.0 / windowSum
        return OldC(re: real * scale, im: imaginary * scale)
    }

    private static func oldRefine(_ samples: [Float], _ rate: Double, _ coarse: Double) -> Double? {
        let strideLength = max(1, samples.count / 4_096)
        let radius = max(0.9, rate / Double(samples.count))
        let steps = 60
        let spacing = 2 * radius / Double(steps)
        var bestIndex = 0
        var powers: [Double] = []
        for step in 0...steps {
            let frequency = coarse - radius + Double(step) * spacing
            var re = 0.0
            var im = 0.0
            for frame in stride(from: 0, to: samples.count, by: strideLength) {
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(frame) / Double(samples.count - 1))
                let sample = Double(samples[frame]) * window
                let angle = 2 * Double.pi * frequency * Double(frame) / rate
                re += sample * cos(angle)
                im -= sample * sin(angle)
            }
            powers.append(re * re + im * im)
            if powers[step] > powers[bestIndex] { bestIndex = step }
        }
        guard bestIndex > 0, bestIndex < steps, powers[bestIndex].isFinite, powers[bestIndex] > 1.0e-12 else { return nil }
        let before = powers[bestIndex - 1]
        let center = powers[bestIndex]
        let after = powers[bestIndex + 1]
        let denominator = before - 2 * center + after
        let adjustment = abs(denominator) > 1.0e-12 ? max(-1, min(1, 0.5 * (before - after) / denominator)) : 0
        return coarse - radius + (Double(bestIndex) + adjustment) * spacing
    }

    private struct OldStereo: Equatable {
        var left: OldC
        var right: OldC
        var residual: OldC
        var scale: Double
        var reduction: Double
        var available: Double
    }

    private static func oldSolveStereo(
        d: OldC, l: OldC, r: OldC, available: Double, configuration c: ActiveQuietZoneConfiguration,
        mode: BassPlantConditioningMode
    ) -> OldStereo? {
        let pathPower = pow(l.magnitude, 2) + pow(r.magnitude, 2)
        guard d.magnitude > 1.0e-12, available > 0, pathPower > 1.0e-12 else { return nil }
        var left: OldC
        var right: OldC
        switch mode {
        case .free, .tikhonov:
            var lambdaScale = 1.0
            if case .tikhonov(let scale) = mode { lambdaScale = max(scale, 1) }
            let lambda = max(pathPower * c.regularization * lambdaScale, 1.0e-12)
            let denominator = pathPower + lambda
            left = -(l.conjugate * d) / denominator
            right = -(r.conjugate * d) / denominator
        case .commonMode:
            let summed = l + r
            let summedPower = pow(summed.magnitude, 2)
            guard summedPower > 1.0e-12 else { return nil }
            let lambda = max(summedPower * c.regularization, 1.0e-12)
            let weight = -(summed.conjugate * d) / (summedPower + lambda)
            left = weight
            right = weight
        }
        let perTone = pow(10, c.maximumPerSourceTonePeakDBFS / 20)
        let aggregate = min(pow(10, c.maximumAggregateSourcePeakDBFS / 20), available)
        let candidate = max(left.magnitude, right.magnitude)
        let permitted = min(perTone, aggregate)
        let safety = candidate > permitted ? permitted / candidate : 1.0
        left = left * safety
        right = right * safety
        let contribution = l * left + r * right
        let target = d.magnitude * pow(10, -c.targetReductionDB / 20)
        var targetScale = 1.0
        if (d + contribution).magnitude < target {
            var low = 0.0
            var high = 1.0
            for _ in 0..<48 {
                let middle = (low + high) * 0.5
                if (d + contribution * middle).magnitude <= target { high = middle } else { low = middle }
            }
            targetScale = high
            left = left * targetScale
            right = right * targetScale
        }
        let residual = d + l * left + r * right
        let reduction = 20 * log10(max(d.magnitude, 1.0e-15) / max(residual.magnitude, 1.0e-15))
        return OldStereo(left: left, right: right, residual: residual, scale: safety * targetScale,
                         reduction: reduction, available: aggregate)
    }

    private struct OldSeat {
        var weight: Double
        var d: OldC
        var left: OldC
        var right: OldC
    }

    private struct OldSpatial: Equatable {
        var left: OldC
        var right: OldC
        var weighted: Double
        var worst: Double
        var reductions: [Double]
        var before: [Double]
        var after: [Double]
        var applied: Double
    }

    private static func oldSpatial(
        _ seats: [OldSeat], regularization: Double, mode: BassPlantConditioningMode, perToneDB: Double,
        aggregateDB: Double, available: Double, maxRegression: Double, minWeighted: Double, target: Double
    ) -> OldSpatial? {
        let totalWeight = seats.reduce(0.0) { $0 + $1.weight }
        let pathPower = seats.reduce(0.0) {
            $0 + $1.weight * (pow($1.left.magnitude, 2) + pow($1.right.magnitude, 2))
        } / totalWeight
        guard pathPower.isFinite, pathPower > 1.0e-12 else { return nil }
        var leftOutput: OldC
        var rightOutput: OldC
        if case .commonMode = mode {
            let summedPower = seats.reduce(0.0) { $0 + $1.weight * pow(($1.left + $1.right).magnitude, 2) } / totalWeight
            let lambda = max(summedPower * regularization, 1.0e-12)
            var denominator = OldC(re: lambda, im: 0)
            var numerator = OldC(re: 0, im: 0)
            for seat in seats {
                let w = seat.weight / totalWeight
                let summed = seat.left + seat.right
                denominator = denominator + summed.conjugate * summed * w
                numerator = numerator - summed.conjugate * seat.d * w
            }
            leftOutput = numerator / denominator
            rightOutput = leftOutput
        } else {
            var lambdaScale = 1.0
            if case .tikhonov(let scale) = mode { lambdaScale = max(scale, 1) }
            let lambda = max(pathPower * regularization * lambdaScale, 1.0e-12)
            var a = OldC(re: lambda, im: 0)
            var b = OldC(re: 0, im: 0)
            var d = OldC(re: lambda, im: 0)
            var y0 = OldC(re: 0, im: 0)
            var y1 = OldC(re: 0, im: 0)
            for seat in seats {
                let w = seat.weight / totalWeight
                a = a + seat.left.conjugate * seat.left * w
                b = b + seat.left.conjugate * seat.right * w
                d = d + seat.right.conjugate * seat.right * w
                y0 = y0 - seat.left.conjugate * seat.d * w
                y1 = y1 - seat.right.conjugate * seat.d * w
            }
            let det = a * d - b * b.conjugate
            leftOutput = (d * y0 - b * y1) / det
            rightOutput = (a * y1 - b.conjugate * y0) / det
        }
        let maximum = min(pow(10, perToneDB / 20), pow(10, aggregateDB / 20), available)
        guard maximum > 0 else { return nil }
        let full = max(leftOutput.magnitude, rightOutput.magnitude)
        let hard = full > maximum ? maximum / full : 1.0
        leftOutput = leftOutput * hard
        rightOutput = rightOutput * hard
        func metrics(_ scale: Double) -> (Double, Double, [Double], [Double], [Double]) {
            var wb = 0.0
            var wa = 0.0
            var worst = Double.infinity
            var reductions: [Double] = []
            var before: [Double] = []
            var after: [Double] = []
            for seat in seats {
                let aft = seat.d + seat.left * leftOutput * scale + seat.right * rightOutput * scale
                let bp = pow(seat.d.magnitude, 2)
                let ap = pow(aft.magnitude, 2)
                wb += seat.weight * bp
                wa += seat.weight * ap
                let reduction = 10 * log10(max(bp, 1.0e-24) / max(ap, 1.0e-24))
                worst = min(worst, reduction)
                reductions.append(reduction)
                before.append(seat.d.magnitude)
                after.append(aft.magnitude)
            }
            return (10 * log10(max(wb, 1.0e-24) / max(wa, 1.0e-24)), worst, reductions, before, after)
        }
        var accepted: (Double, (Double, Double, [Double], [Double], [Double]))?
        for index in stride(from: 100, through: 1, by: -1) {
            let factor = Double(index) / 100
            let m = metrics(factor)
            if m.1 >= -maxRegression, m.0 >= minWeighted { accepted = (factor, m); break }
        }
        guard let accepted else { return nil }
        var chosen = accepted
        for index in stride(from: Int((accepted.0 * 100).rounded()) - 1, through: 1, by: -1) {
            let factor = Double(index) / 100
            let m = metrics(factor)
            if m.0 >= min(target, accepted.1.0), m.1 >= -maxRegression, m.0 >= minWeighted { chosen = (factor, m) }
        }
        return OldSpatial(left: leftOutput * chosen.0, right: rightOutput * chosen.0, weighted: chosen.1.0,
                          worst: chosen.1.1, reductions: chosen.1.2, before: chosen.1.3, after: chosen.1.4,
                          applied: hard * chosen.0)
    }

    private enum OldNoise {
        static func a(_ f: Double) -> Double {
            guard f > 0 else { return -200 }
            let f2 = f * f
            let ra = 12194.0 * 12194.0 * f2 * f2
                / ((f2 + 20.6 * 20.6) * sqrt((f2 + 107.7 * 107.7) * (f2 + 737.9 * 737.9)) * (f2 + 12194.0 * 12194.0))
            return 20 * log10(ra) + 2.0
        }
        static func c(_ f: Double) -> Double {
            guard f > 0 else { return -200 }
            let f2 = f * f
            let rc = 12194.0 * 12194.0 * f2 / ((f2 + 20.6 * 20.6) * (f2 + 12194.0 * 12194.0))
            return 20 * log10(rc) + 0.06
        }
        static func bark(_ f: Double) -> Double { 13 * atan(0.00076 * f) + 3.5 * atan(pow(f / 7500, 2)) }
        static func threshold(_ f: Double) -> Double {
            let k = max(f, 20) / 1000
            return 3.64 * pow(k, -0.8) - 6.5 * exp(-0.6 * pow(k - 3.3, 2)) + 0.001 * pow(k, 4)
        }
        static func barkToHz(_ z: Double) -> Double {
            var lo = 20.0, hi = 20_000.0
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                if bark(mid) < z { lo = mid } else { hi = mid }
            }
            return (lo + hi) / 2
        }
        static func loudness(_ bands: [(Double, Double)]) -> Double {
            let step = 0.25
            let grid = stride(from: step, through: 24.0, by: step).map { $0 }
            var excitation = [Double](repeating: 0, count: grid.count)
            for (f, level) in bands where f > 0 && level.isFinite {
                let z0 = bark(f)
                let upper = 24 + 0.23 / (f / 1000) - 0.2 * level
                for (i, z) in grid.enumerated() {
                    let slope = z < z0 ? 27 * (z0 - z) : max(upper, 3) * (z - z0)
                    excitation[i] += pow(10, (level - slope) / 10)
                }
            }
            var total = 0.0
            for (i, z) in grid.enumerated() where excitation[i] > 0 {
                let f = barkToHz(z)
                let eTQ = pow(10, threshold(f) / 10)
                let n = 0.08 * pow(eTQ, 0.23) * (pow(0.5 + 0.5 * excitation[i] / eTQ, 0.23) - 1)
                total += max(0, n) * step
            }
            return total * 1.73
        }
        static func sum(_ bands: [(Double, Double)], _ weight: (Double) -> Double) -> Double {
            let power = bands.reduce(0.0) { $0 + pow(10, ($1.1 + weight($1.0)) / 10) }
            return power > 0 ? 10 * log10(power) : -200
        }
    }

    private func assertNear(
        _ a: Double, _ b: Double, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(a, b, accuracy: 1.0e-12 * max(1, abs(b)), message, file: file, line: line)
    }

    private func assertNear(
        _ a: OldC, _ b: OldC, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) {
        let scale = max(1.0e-300, b.magnitude)
        XCTAssertLessThanOrEqual((a - b).magnitude, 1.0e-12 * scale, "\(message) \(a) vs \(b)", file: file, line: line)
    }

    // MARK: Seeded inputs

    private struct Rng {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func complex(_ scale: Double) -> OldC {
            OldC(re: (next() * 2 - 1) * scale, im: (next() * 2 - 1) * scale)
        }
    }

    private func tone(_ rate: Double, _ hz: Double, _ count: Int, _ rng: inout Rng) -> [Float] {
        let amplitude = 0.05 + rng.next() * 0.2
        let phase = rng.next() * 6
        return (0..<count).map {
            Float(amplitude * cos(2 * Double.pi * hz * Double($0) / rate + phase) + (rng.next() - 0.5) * 1.0e-3)
        }
    }

    // MARK: Tests

    func testComplexHelpersMatchOldSwift() {
        var rng = Rng(state: 7)
        for _ in 0..<500 {
            let a = rng.complex(3)
            let b = rng.complex(2)
            XCTAssertEqual(a.new.magnitude, a.magnitude)
            XCTAssertEqual(a.new.phaseRadians, a.phase)
            XCTAssertEqual(a.new.magnitudeDB, 20 * log10(max(a.magnitude, 1.0e-15)))
            XCTAssertEqual(OldC(a.new * b.new), a * b)
            XCTAssertEqual(OldC(a.new + b.new), a + b)
            XCTAssertEqual(OldC(a.new - b.new), a - b)
            XCTAssertEqual(OldC(a.new / b.new), a / b)
            XCTAssertEqual(OldC(a.new * 0.37), a * 0.37)
            XCTAssertEqual(OldC(a.new / 0.37), a / 0.37)
            XCTAssertEqual(a.new.unitPhase.map(OldC.init), a.unitPhase)
        }
        XCTAssertNil(ActiveQuietZoneComplex(real: 1.0e-13, imaginary: 0).unitPhase)
        XCTAssertTrue(OldC(ActiveQuietZoneComplex(real: 1, imaginary: 1) / ActiveQuietZoneComplex.zero).re.isNaN)
    }

    func testSecondaryPathAndTonePhasorMatchOldSwiftAtStandardRates() throws {
        let planner = ActiveQuietZonePlanner()
        var rng = Rng(state: 11)
        for rate in Self.rates {
            let ir = (0..<Int(rate / 100)).map { _ in Float(rng.next() * 2 - 1) * 0.1 }
            let f = 20 + rng.next() * 130
            let path = try planner.secondaryPath(impulseResponse: ir, frequencyHz: f, sampleRate: rate)
            assertNear(OldC(path), Self.oldFIRBin(ir, f, rate), "path \(rate)")
            let samples = tone(rate, f, Int(rate / 4), &rng)
            let phasor = try planner.tonePhasor(samples: samples, frequencyHz: f, sampleRate: rate)
            assertNear(OldC(phasor), Self.oldTonePhasor(samples, f, rate), "phasor \(rate)")
        }
    }

    func testStereoSolveMatchesOldSwift() throws {
        let planner = ActiveQuietZonePlanner()
        let configuration = ActiveQuietZoneConfiguration()
        var rng = Rng(state: 13)
        let modes: [BassPlantConditioningMode] = [.free, .tikhonov(lambdaScale: 3.5), .commonMode]
        var compared = 0
        for index in 0..<300 {
            let d = rng.complex(index % 3 == 0 ? 2 : 0.02)
            let l = rng.complex(1)
            let r = rng.complex(1)
            let available = 0.005 + rng.next() * 0.2
            let mode = modes[index % modes.count]
            let f = 40.0
            let old = Self.oldSolveStereo(d: d, l: l, r: r, available: available, configuration: configuration, mode: mode)
            let new = try? planner.solveStereo(
                frequencyHz: f, disturbance: d.new, leftSecondaryPath: l.new, rightSecondaryPath: r.new,
                availableInjectionPeak: available, configuration: configuration, bassConditioning: mode)
            guard let old else {
                XCTAssertNil(new)
                continue
            }
            let solution = try XCTUnwrap(new)
            assertNear(OldC(solution.leftOutput), old.left)
            assertNear(OldC(solution.rightOutput), old.right)
            assertNear(solution.safetyScale, old.scale)
            assertNear(solution.predictedReductionDB, old.reduction)
            XCTAssertEqual(solution.availableInjectionPeak, old.available)
            // The residual can be near zero (deep cancellation), so compare it against the disturbance scale.
            XCTAssertLessThanOrEqual((OldC(solution.predictedResidual) - old.residual).magnitude, 1.0e-12 * d.magnitude)
            compared += 1
        }
        XCTAssertGreaterThan(compared, 250)
        for (headroom, recovery) in [(-12.0, 0.0), (-3.0, 1.0), (-6.0, 6.0), (-0.5, 0.0)] {
            let program = pow(10, min(headroom + recovery, 0) / 20)
            let expected = min(max(1 - program, 0), pow(10, configuration.maximumAggregateSourcePeakDBFS / 20))
            XCTAssertEqual(
                try planner.availableInjectionPeak(
                    headroomAttenuationDB: headroom, ambientLevelRecoveryDB: recovery, configuration: configuration),
                expected)
        }
    }

    func testPhaseBasisAndRuntimeCoefficientMatchOldSwift() throws {
        let planner = ActiveQuietZonePlanner()
        var rng = Rng(state: 17)
        for _ in 0..<200 {
            let observed = rng.complex(0.5)
            let scheduled = rng.complex(0.05)
            let basis = try planner.oscillatorPhaseBasis(observedSourcePhasor: observed.new, scheduledCoefficient: scheduled.new)
            XCTAssertEqual(OldC(basis), (observed / scheduled).unitPhase)
            let phasor = rng.complex(0.1)
            let coefficient = try planner.runtimeCoefficient(sourcePhasorInMicrophoneBasis: phasor.new, oscillatorPhaseBasis: basis)
            XCTAssertEqual(OldC(coefficient), phasor * OldC(basis).unitPhase!.conjugate)
        }
        XCTAssertThrowsError(try planner.oscillatorPhaseBasis(
            observedSourcePhasor: .zero, scheduledCoefficient: ActiveQuietZoneComplex(real: 1, imaginary: 0)))
    }

    func testRuntimeTargetLimitsMatchOldSwift() {
        let configuration = ActiveQuietZoneConfiguration()
        let perTone = pow(10, configuration.maximumPerSourceTonePeakDBFS / 20)
        let aggregate = pow(10, configuration.maximumAggregateSourcePeakDBFS / 20)
        var rng = Rng(state: 19)
        for _ in 0..<300 {
            let count = 1 + Int(rng.next() * Double(configuration.maximumToneCount))
            let tones = (0..<count).map { index in
                ActiveQuietZoneRuntimeTone(
                    frequencyHz: 30 + Double(index) * 20,
                    leftOutput: rng.complex(perTone * 0.8).new,
                    rightOutput: rng.complex(perTone * 0.8).new)
            }
            let target = ActiveQuietZoneRuntimeTarget(tones: tones, transitionMilliseconds: 100, armGeneration: 1)
            let left = tones.map { OldC($0.leftOutput).magnitude }
            let right = tones.map { OldC($0.rightOutput).magnitude }
            let oldValid = left.allSatisfy { $0 <= perTone + 1.0e-9 } && right.allSatisfy { $0 <= perTone + 1.0e-9 }
                && left.reduce(0, +) <= aggregate + 1.0e-9 && right.reduce(0, +) <= aggregate + 1.0e-9
            XCTAssertEqual((try? target.validated(configuration: configuration)) != nil, oldValid)
            XCTAssertEqual(target.maximumSourceMagnitude, max(left.reduce(0.0) { $0 + $1 }, right.reduce(0.0) { $0 + $1 }))
        }
    }

    func testSpatialSolveMatchesOldSwift() {
        var rng = Rng(state: 23)
        let modes: [BassPlantConditioningMode] = [.free, .tikhonov(lambdaScale: 2), .commonMode]
        var compared = 0
        for index in 0..<200 {
            let count = 2 + index % 4
            let seats = (0..<count).map { _ in
                OldSeat(weight: 0.5 + rng.next(), d: rng.complex(0.03), left: rng.complex(1), right: rng.complex(1))
            }
            let mode = modes[index % modes.count]
            let options = (regularization: 0.01 + rng.next() * 0.1, available: 0.02 + rng.next() * 0.1,
                           maxRegression: 1.0, minWeighted: 2.0, target: 6 + rng.next() * 10)
            let old = Self.oldSpatial(
                seats, regularization: options.regularization, mode: mode, perToneDB: -24, aggregateDB: -18,
                available: options.available, maxRegression: options.maxRegression, minWeighted: options.minWeighted,
                target: options.target)
            var coreSeats = seats.map {
                n60_aqz_spatial_seat(weight: $0.weight, disturbance: $0.d.new.core, left: $0.left.new.core,
                                     right: $0.right.new.core)
            }
            var bassMode = N60_ANC_BASS_FREE
            var scale = 1.0
            if case .tikhonov(let s) = mode { bassMode = N60_ANC_BASS_TIKHONOV; scale = s }
            if case .commonMode = mode { bassMode = N60_ANC_BASS_COMMON }
            var coreOptions = n60_aqz_spatial_options(
                regularization: options.regularization, bassMode: bassMode, lambdaScale: scale, perTonePeakDBFS: -24,
                aggregatePeakDBFS: -18, availableInjectionPeak: options.available,
                maximumSeatRegressionDB: options.maxRegression, minimumWeightedReductionDB: options.minWeighted,
                targetReductionDB: options.target)
            var result = n60_aqz_spatial_result()
            var reductions = [Double](repeating: 0, count: count)
            var before = [Double](repeating: 0, count: count)
            var after = [Double](repeating: 0, count: count)
            let code = n60_aqz_spatial_solve(
                &coreSeats, UInt32(count), &coreOptions, &result, &reductions, &before, &after)
            guard let old else {
                XCTAssertNotEqual(code, N60_ANC_DESIGN_OK)
                continue
            }
            XCTAssertEqual(code, N60_ANC_DESIGN_OK)
            XCTAssertEqual(OldC(ActiveQuietZoneComplex(result.left)), old.left)
            XCTAssertEqual(OldC(ActiveQuietZoneComplex(result.right)), old.right)
            XCTAssertEqual(result.weightedReductionDB, old.weighted)
            XCTAssertEqual(result.worstSeatReductionDB, old.worst)
            XCTAssertEqual(result.appliedScale, old.applied)
            XCTAssertEqual(reductions, old.reductions)
            XCTAssertEqual(before, old.before)
            XCTAssertEqual(after, old.after)
            compared += 1
        }
        XCTAssertGreaterThan(compared, 50)
    }

    func testSpatialSurveyMathsMatchOldSwiftAtStandardRates() throws {
        let builder = ActiveQuietZoneSpatialSurveyBuilder()
        var rng = Rng(state: 29)
        for rate in Self.rates {
            let f = 40 + rng.next() * 80
            let samples = tone(rate, f, 16_384, &rng)
            let coarse = f + (rng.next() - 0.5)
            let refined = try? builder.refinedToneFrequency(samples: samples, sampleRate: rate, near: coarse)
            XCTAssertEqual(refined, Self.oldRefine(samples, rate, coarse), "refine \(rate)")
            let local = rng.complex(0.2)
            let first = UInt64(rng.next() * rate * 60)
            let offset = (-2 * Double.pi * f * (Double(first) / rate)).truncatingRemainder(dividingBy: 2 * Double.pi)
            let expected = local * OldC(re: cos(offset), im: sin(offset))
            XCTAssertEqual(OldC(ActiveQuietZoneComplex(n60_aqz_shared_clock_phasor(local.new.core, f, first, rate))),
                           expected, "shared clock \(rate)")
        }
        for _ in 0..<200 {
            let a = rng.complex(0.2)
            let b = rng.complex(0.2)
            var pair = n60_aqz_phasor_pair()
            XCTAssertEqual(n60_aqz_phasor_pair_stats(a.new.core, b.new.core, &pair), N60_ANC_DESIGN_OK)
            let angle = abs((b.unitPhase! * a.unitPhase!.conjugate).phase)
            XCTAssertEqual(pair.angleRadians, angle)
            XCTAssertEqual(pair.variationDB, abs(20 * log10(a.magnitude / b.magnitude)))
            XCTAssertEqual(pair.coherence, max(0, 1 - angle / 2))
            XCTAssertEqual(OldC(ActiveQuietZoneComplex(pair.average)), (a + b) / 2)
            let r0 = rng.complex(0.2)
            let r1 = rng.complex(0.2)
            var closure = n60_aqz_anchor_closure()
            XCTAssertEqual(n60_aqz_anchor_closure_stats(a.new.core, b.new.core, r0.new.core, r1.new.core, &closure),
                           N60_ANC_DESIGN_OK)
            let returnAnchor = (r0 + r1) / 2
            let oldClosure = abs((returnAnchor.unitPhase! * (a + b).unitPhase!.conjugate).phase)
            XCTAssertEqual(closure.closureRadians, oldClosure)
            XCTAssertEqual(closure.amplitudeDriftDB,
                           abs(20 * log10(returnAnchor.magnitude / max((a + b).magnitude / 2, 1.0e-12))))
            XCTAssertEqual(closure.closureCoherence, 1 - oldClosure / 2)
        }
    }

    func testNoiseSurveyMathsMatchOldSwift() {
        var rng = Rng(state: 31)
        for f in stride(from: 10.0, through: 20_000, by: 37.3) {
            XCTAssertEqual(QuietZoneNoiseWeighting.aWeightingDB(f), OldNoise.a(f))
            XCTAssertEqual(QuietZoneNoiseWeighting.cWeightingDB(f), OldNoise.c(f))
            XCTAssertEqual(QuietZoneNoiseWeighting.bark(f), OldNoise.bark(f))
            XCTAssertEqual(QuietZoneNoiseWeighting.thresholdInQuietDB(f), OldNoise.threshold(f))
        }
        XCTAssertEqual(QuietZoneNoiseWeighting.aWeightingDB(0), -200)
        for z in stride(from: 0.25, through: 24, by: 0.25) {
            XCTAssertEqual(QuietZoneNoiseSurvey.barkToHz(z), OldNoise.barkToHz(z))
        }
        let centers = [16.0, 20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000]
        for _ in 0..<20 {
            let bands = centers.map { ($0, 20 + rng.next() * 60) }
            XCTAssertEqual(QuietZoneNoiseSurvey.loudness(bands: bands), OldNoise.loudness(bands))
            let estimate = QuietZoneNoiseSurvey.annoyance(bands: bands)
            XCTAssertEqual(estimate.dBA, OldNoise.sum(bands, OldNoise.a))
            XCTAssertEqual(estimate.dBC, OldNoise.sum(bands, OldNoise.c))
            XCTAssertEqual(estimate.loudnessSone, OldNoise.loudness(bands))
        }
        // Classification and predicted reductions follow the old rules.
        for _ in 0..<300 {
            let center = centers[Int(rng.next() * Double(centers.count))]
            let floor = 20 + rng.next() * 30
            let band = QuietZoneSurveyBand(centerHz: center, levelDB: floor + rng.next() * 40,
                                           spreadDB: rng.next() * 4, floorDB: floor)
            let coherence: Double? = rng.next() < 0.5 ? nil : rng.next()
            let report = QuietZoneNoiseSurvey.survey(bands: [band], coherence: coherence)
            let excess = band.levelDB - band.floorDB
            let oldClass: QuietZoneNoiseClass = center < 20 ? .negligible : center > 150 ? .aboveEnvelope
                : excess < 6 ? .negligible : band.spreadDB <= 2 ? .cancellableTonal : .needsReference
            var reduction = 0.0
            switch oldClass {
            case .cancellableTonal: reduction = min(excess, 25)
            case .needsReference:
                if let coherence {
                    reduction = min(QuietZoneUpstreamAssessment.reductionBoundDB(coherence: coherence), excess)
                }
            default: break
            }
            XCTAssertEqual(report.findings.first?.noiseClass, oldClass)
            XCTAssertEqual(report.findings.first?.predictedReductionDB, max(0, reduction))
            XCTAssertEqual(QuietZoneNoiseSurvey.classify(band), oldClass)
            let oldMasking = oldClass == .aboveEnvelope && band.levelDB > OldNoise.threshold(center) + 6
            XCTAssertEqual(report.maskingSuggestionHz, oldMasking ? [center] : [])
        }
    }

    func testSpeakerDriverBusScalarsMatchOldSwiftAtStandardRates() {
        for rate in Self.rates {
            for (delay, trim, threshold) in [(0.0, 0.0, 0.0), (2.5, -6.0, -3.0), (12.345, 3.5, -0.1), (49.9, -20.0, -12.0)] {
                var scalars = N60SpeakerDriverBusScalars()
                let exact = delay * rate / 1_000.0
                let integer = floor(exact)
                let valid = integer >= 0 && integer < Double(N60_SPEAKER_DRIVER_MAX_DELAY_FRAMES)
                XCTAssertEqual(N60SpeakerDriverProcessingBusScalars(delay, trim, threshold, rate, &scalars), valid)
                guard valid else { continue }
                XCTAssertEqual(scalars.integerDelayFrames, UInt32(integer), "\(rate)")
                XCTAssertEqual(scalars.fractionalDelay, Float(exact - integer), "\(rate)")
                XCTAssertEqual(scalars.trimLinear, Float(pow(10.0, trim / 20.0)), "\(rate)")
                XCTAssertEqual(scalars.limiterThresholdLinear, Float(pow(10.0, threshold / 20.0)), "\(rate)")
                XCTAssertEqual(scalars.limiterReleaseCoefficient, Float(exp(-1.0 / (0.050 * rate))), "\(rate)")
            }
        }
    }

    /// E21 S15 part 3j (G114): the scalars reach the realtime snapshot through the production builder
    /// (`SpeakerDriverProcessingConfiguration.makeRealtimeSnapshot`) unchanged at every standard rate.
    func testSpeakerDriverSnapshotCarriesOldSwiftScalarsAtStandardRates() throws {
        let settings: [(SpeakerOutputBus, Double, Double, Double)] = [
            (.leftFullRange, 2.5, -6.0, -3.0), (.rightHigh, 12.345, 3.5, -0.1), (.subMono, 49.9, -20.0, -12.0),
        ]
        let configuration = SpeakerDriverProcessingConfiguration(buses: settings.map { bus, delay, trim, threshold in
            SpeakerDriverBusProcessingConfiguration(
                bus: bus, trimDB: trim, delayMilliseconds: delay, limiterEnabled: true, limiterThresholdDBFS: threshold)
        })
        for rate in Self.rates {
            let snapshot = try configuration.makeRealtimeSnapshot(sampleRate: rate)
            XCTAssertTrue(snapshot.valid, "\(rate)")
            withUnsafeBytes(of: snapshot.buses) { raw in
                let buses = raw.bindMemory(to: N60SpeakerDriverBusSnapshot.self)
                for (bus, delay, trim, threshold) in settings {
                    let state = buses[Int(bus.realtimeDriverIndex)]
                    let exact = delay * rate / 1_000.0
                    let integer = floor(exact)
                    XCTAssertEqual(state.integerDelayFrames, UInt32(integer), "\(bus) \(rate)")
                    XCTAssertEqual(state.fractionalDelay, Float(exact - integer), "\(bus) \(rate)")
                    XCTAssertEqual(state.trimLinear, Float(pow(10.0, trim / 20.0)), "\(bus) \(rate)")
                    XCTAssertEqual(state.limiterThresholdLinear, Float(pow(10.0, threshold / 20.0)), "\(bus) \(rate)")
                    XCTAssertEqual(state.limiterReleaseCoefficient, Float(exp(-1.0 / (0.050 * rate))), "\(bus) \(rate)")
                }
            }
        }
    }

    /// E21 S15 part 3j (G114): the noise-survey envelope has one source (anc_design.h) with the old Swift values.
    func testNoiseSurveyEnvelopeMacrosKeepTheOldValues() {
        XCTAssertEqual(N60_AQZ_NOISE_LOWEST_HZ, 20.0)
        XCTAssertEqual(N60_AQZ_NOISE_HIGHEST_HZ, 150.0)
        XCTAssertEqual(N60_AQZ_NOISE_MIN_EXCESS_DB, 6.0)
        XCTAssertEqual(N60_AQZ_NOISE_MAX_STEADY_SPREAD_DB, 2.0)
        XCTAssertEqual(N60_AQZ_NOISE_MAX_TONAL_REDUCTION_DB, 25.0)
        XCTAssertEqual(QuietZoneNoiseSurvey.maximumTonalReductionDB, N60_AQZ_NOISE_MAX_TONAL_REDUCTION_DB)
    }
}
