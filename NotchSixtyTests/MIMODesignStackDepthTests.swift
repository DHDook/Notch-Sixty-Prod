import XCTest
@testable import NotchSixty

/// E23 G114 (owner, 6 Dec 2026: fix now): the regularised MIMO designer held its 1.09 MB `N60MIMOCorrectionDesign`
/// candidate on the stack, so a MIMO room-treatment design would overflow any 512 KB worker (GCD or Swift cooperative
/// pool). The candidate is now heap storage. At the largest shape (32 sources, 32 measurements, 64 bins) the design
/// runs on a 512 KB thread, uses under half of it, and gives the same answer as on the test thread.
final class MIMODesignStackDepthTests: XCTestCase {
    private static let workerStack = 512 * 1_024
    private static let workerBudget = workerStack / 2
    private static let sources = UInt32(N60_MIMO_MAX_SOURCES)
    private static let bins = UInt32(N60_MIMO_MAX_FREQUENCY_BINS)
    private static let rate = 48_000.0

    /// A full-size transfer set: H[m, s] is 1 on the diagonal and 0.25 off it, with a phase that varies by bin.
    private static func makeTransfer(identity: Bool) throws -> UnsafeMutablePointer<N60MIMOTransferSet> {
        let frequencies = (0..<Int(bins)).map { Float(20 + 4 * $0) }
        let weights = [Float](repeating: 1, count: Int(sources))
        let transfer = try XCTUnwrap(N60MIMORoomTreatmentTransferSetCreate(
            rate, sources, sources, frequencies, bins, weights))
        for frequency in 0..<bins {
            for measurement in 0..<sources {
                for source in 0..<sources {
                    let diagonal = measurement == source
                    let magnitude = diagonal ? 1.0 : (identity ? 0.0 : 0.25)
                    let phase = identity ? 0.0 : 0.05 * Double(frequency + measurement + 2 * source)
                    XCTAssertTrue(N60MIMORoomTreatmentTransferSetMeasuredPolar(
                        transfer, frequency, measurement, source, magnitude, phase))
                }
            }
        }
        return transfer
    }

    func testRegularizedCorrectionRunsOnA512KBStack() throws {
        let transfer = try Self.makeTransfer(identity: true)
        defer { N60MIMORoomTreatmentTransferSetDestroy(transfer) }
        // D = I in the frequency-major measured layout.
        var desired = [N60MIMOComplex](
            repeating: N60MIMOComplex(real: 0, imaginary: 0),
            count: Int(N60_MIMO_MAX_FREQUENCY_BINS) * Int(N60_MIMO_MAX_MEASUREMENTS) * Int(N60_MIMO_MAX_SOURCES))
        for frequency in 0..<Self.bins {
            for lane in 0..<Self.sources {
                desired[N60MIMOMeasuredOffset(frequency, lane, lane)] = N60MIMOComplex(real: 1, imaginary: 0)
            }
        }
        let settings = N60MIMODesignSettingsMakeDefault()
        let design = HeapCStruct<N60MIMOCorrectionDesign>()
        var accepted = false
        let measurement = SmallStackThread.run(stackBytes: Self.workerStack) {
            accepted = desired.withUnsafeBufferPointer { buffer in
                N60MIMODesignRegularizedCorrection(transfer, buffer.baseAddress!, settings, design.pointer)
            }
        }
        print("MIMODesignStackDepthTests: regularised correction peak stack \(measurement.peakBytes) bytes")
        XCTAssertTrue(accepted)
        XCTAssertLessThan(measurement.peakBytes, Self.workerBudget)

        // H = D = I, so C = (I + λI)^-1 = I / (1 + λ) in every bin.
        let expected = 1 / (1 + settings.regularization)
        // Swift does not import the 65,536-element `correction` array; it follows the three `uint32_t` counts at the
        // complex type's alignment (C layout rules).
        let align = MemoryLayout<N60MIMOComplex>.alignment
        let offset = (3 * MemoryLayout<UInt32>.size + align - 1) / align * align
        let correction = (UnsafeRawPointer(design.pointer) + offset).assumingMemoryBound(to: N60MIMOComplex.self)
        XCTAssertEqual(design.value.frequencyCount, Self.bins)
        for frequency in [0, Self.bins - 1] {
            for source in 0..<Self.sources {
                for target in 0..<Self.sources {
                    let value = correction[N60MIMOCorrectionOffset(frequency, source, target)]
                    XCTAssertEqual(value.real, source == target ? expected : 0, accuracy: 1e-9)
                    XCTAssertEqual(value.imaginary, 0, accuracy: 1e-9)
                }
            }
        }
    }

    func testRoomTreatmentDesignRunsOnA512KBStack() throws {
        let transfer = try Self.makeTransfer(identity: false)
        defer { N60MIMORoomTreatmentTransferSetDestroy(transfer) }
        let settings = N60MIMORoomTreatmentSettingsMakeDefault()
        let reference = try XCTUnwrap(N60MIMORoomTreatmentDesignCreate(transfer, settings))
        defer { N60MIMORoomTreatmentDesignDestroy(reference) }

        var small: UnsafeMutablePointer<N60MIMORoomTreatmentDesign>?
        let measurement = SmallStackThread.run(stackBytes: Self.workerStack) {
            small = N60MIMORoomTreatmentDesignCreate(transfer, settings)
        }
        let design = try XCTUnwrap(small)
        defer { N60MIMORoomTreatmentDesignDestroy(design) }
        print("MIMODesignStackDepthTests: room-treatment design peak stack \(measurement.peakBytes) bytes")
        XCTAssertLessThan(measurement.peakBytes, Self.workerBudget)

        XCTAssertEqual(design.pointee.acceptedFrequencyCount, reference.pointee.acceptedFrequencyCount)
        for frequency in 0..<Self.bins {
            XCTAssertEqual(
                N60MIMORoomTreatmentDesignReport(design, frequency).accepted,
                N60MIMORoomTreatmentDesignReport(reference, frequency).accepted)
            for source in 0..<Self.sources {
                for target in 0..<Self.sources {
                    let lhs = N60MIMORoomTreatmentDesignCoefficient(design, frequency, source, target)
                    let rhs = N60MIMORoomTreatmentDesignCoefficient(reference, frequency, source, target)
                    XCTAssertEqual(lhs.real, rhs.real, "bin \(frequency) C[\(source),\(target)]")
                    XCTAssertEqual(lhs.imaginary, rhs.imaginary, "bin \(frequency) C[\(source),\(target)]")
                }
            }
        }
    }
}
