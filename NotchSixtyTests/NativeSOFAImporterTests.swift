import Foundation
import XCTest
@testable import NotchSixty

final class NativeSOFAImporterTests: XCTestCase {
    func testListenerFrameMapsSOFALeftToRendererNegativeAzimuth() throws {
        let frame = try SOFAListenerFrame(
            position: .zero,
            view: SOFAVector3(x: 1, y: 0, z: 0),
            up: SOFAVector3(x: 0, y: 0, z: 1)
        )

        let left = try frame.sphericalPosition(
            of: SOFAVector3(x: 0, y: 1, z: 0)
        )
        let right = try frame.sphericalPosition(
            of: SOFAVector3(x: 0, y: -1, z: 0)
        )

        XCTAssertEqual(left.azimuthDegrees, -90, accuracy: 1.0e-9)
        XCTAssertEqual(right.azimuthDegrees, 90, accuracy: 1.0e-9)
        XCTAssertEqual(left.elevationDegrees, 0, accuracy: 1.0e-9)
        XCTAssertEqual(left.distanceMeters, 1, accuracy: 1.0e-9)
    }

    func testIntegerDelayBakePreservesRelativeReceiverTiming() throws {
        let dataset = try makeDataset(
            delays: [-1, 0],
            emitterCount: 1,
            emitterDependent: false
        )
        let asset = try SOFABinauralAssetAdapter().makeAsset(
            from: dataset,
            sourceURL: URL(fileURLWithPath: "/tmp/integer.sofa")
        )

        XCTAssertEqual(asset.tapCount, dataset.tapCount + 1)
        XCTAssertEqual(asset.measurements[0].leftIR[0], 1, accuracy: 1.0e-6)
        XCTAssertEqual(asset.measurements[0].rightIR[1], 1, accuracy: 1.0e-6)
        XCTAssertEqual(
            asset.importProvenance?.delayBakeCommonOffsetSamples,
            1
        )
    }

    func testFractionalDelayBakeIsFiniteAndPreservesDCWeight() throws {
        let dataset = try makeDataset(
            delays: [0.5, 0],
            emitterCount: 1,
            emitterDependent: false
        )
        let asset = try SOFABinauralAssetAdapter().makeAsset(
            from: dataset,
            sourceURL: URL(fileURLWithPath: "/tmp/fractional.sofa")
        )

        let left = asset.measurements[0].leftIR
        XCTAssertTrue(left.allSatisfy(\.isFinite))
        XCTAssertEqual(
            left.reduce(0, +),
            1,
            accuracy: 0.002
        )
        XCTAssertEqual(
            asset.importProvenance?.fractionalDelayKernelRadius,
            SOFABinauralAssetAdapter.fractionalDelayKernelRadius
        )
    }

    func testBinauralAdapterRejectsMultipleEmittersWithoutLosingGenericDataset() throws {
        let dataset = try makeDataset(
            delays: [0, 0, 0, 0],
            emitterCount: 2,
            emitterDependent: true
        )
        XCTAssertNoThrow(try dataset.validate())

        XCTAssertThrowsError(
            try SOFABinauralAssetAdapter().makeAsset(
                from: dataset,
                sourceURL: URL(fileURLWithPath: "/tmp/multi-emitter.sofa")
            )
        ) { error in
            XCTAssertEqual(
                error as? SOFAImportError,
                .unsupportedEmitterCount(2)
            )
        }
    }

    // E23 S9 (G14): reads the checked-in synthetic AES69 fixtures (tools/sofa/make_fixture.py; no third-party data)
    // through the product's native reader and the Swift adapter. Replaces the cases that skipped unless
    // PR85_SOFA_FIXTURE or PR117D_SOFA_FIXTURE_DIR was set (no workflow set either). Delay baking at integer,
    // fractional and negative delays is covered by the in-memory cases above.
    func testCheckedInSOFAFixturesLoadEndToEnd() throws {
        for name in ["simple_hrir_contig", "simple_hrir_chunked"] {
            let url = Self.coreSOFAFixture(name)
            let dataset = try NativeSOFAImporter().load(from: url)
            XCTAssertEqual(dataset.measurementCount, 5, name)
            XCTAssertEqual(dataset.receiverCount, 2, name)
            XCTAssertEqual(dataset.emitterCount, 1, name)
            XCTAssertEqual(dataset.tapCount, 96, name)
            XCTAssertEqual(dataset.sampleRate, 48_000, accuracy: 1.0e-9, name)
            XCTAssertEqual(dataset.provenance.sofaConvention, "SimpleFreeFieldHRIR", name)
            // The fixture pattern: ((7m + 3r + n) mod 17 - 8) / 16 for the first 24 taps.
            for m in 0..<5 {
                for r in 0..<2 {
                    let ir = Array(dataset.impulseResponse(measurement: m, receiver: r, emitter: 0))
                    for n in 0..<24 {
                        let expected = Float(((m * 7 + r * 3 + n) % 17) - 8) / 16
                        XCTAssertEqual(ir[n], expected, "\(name) m\(m) r\(r) n\(n)")
                    }
                }
            }
            XCTAssertTrue(dataset.impulseResponses.allSatisfy(\.isFinite), name)

            let asset = try SOFABinauralAssetAdapter().makeAsset(from: dataset, sourceURL: url)
            XCTAssertEqual(asset.sampleRate, 48_000, accuracy: 1.0e-9, name)
            XCTAssertEqual(asset.measurements.count, 5, name)
            XCTAssertTrue(asset.measurements.allSatisfy {
                $0.leftIR.allSatisfy(\.isFinite) && $0.rightIR.allSatisfy(\.isFinite)
            }, name)
            XCTAssertEqual(asset.importProvenance?.dataType, "FIR", name)
        }
    }

    func testTruncatedSOFAFileFailsClosed() throws {
        let data = try Data(contentsOf: Self.coreSOFAFixture("simple_hrir_contig"))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("e23-s9-truncated-\(UUID().uuidString).sofa")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.prefix(data.count / 2).write(to: url)
        XCTAssertThrowsError(try NativeSOFAImporter().load(from: url))
    }

    private static func coreSOFAFixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("core/tests/fixtures/sofa")
            .appendingPathComponent(name).appendingPathExtension("sofa")
    }

    private func makeDataset(
        delays: [Double],
        emitterCount: Int,
        emitterDependent: Bool
    ) throws -> SOFAFIRDataset {
        let measurements = 1
        let receivers = 2
        let taps = 4
        let signalEmitters = emitterDependent ? emitterCount : 1
        let signalCount = measurements * receivers * signalEmitters

        XCTAssertEqual(delays.count, signalCount)
        var ir = [Float](repeating: 0, count: signalCount * taps)
        for signal in 0..<signalCount {
            ir[signal * taps] = 1
        }

        let provenance = SOFAImportProvenance(
            sourceFileName: "synthetic.sofa",
            sofaConvention: "GeneralFIR",
            sofaConventionVersion: "2.0",
            sofaVersion: "2.1",
            dataType: emitterDependent ? "FIR-E" : "FIR",
            roomType: "free field",
            sourceLicense: "Synthetic test fixture",
            title: "Synthetic",
            measurementCount: measurements,
            receiverCount: receivers,
            emitterCount: emitterCount,
            sourceTapCount: taps,
            delayBakeCommonOffsetSamples: 0,
            fractionalDelayKernelRadius: 0
        )
        let frame = try SOFAListenerFrame(
            position: .zero,
            view: SOFAVector3(x: 1, y: 0, z: 0),
            up: SOFAVector3(x: 0, y: 0, z: 1)
        )

        return SOFAFIRDataset(
            sampleRate: 48_000,
            measurementCount: measurements,
            receiverCount: receivers,
            emitterCount: emitterCount,
            tapCount: taps,
            emitterDependent: emitterDependent,
            provenance: provenance,
            listenerFrames: [frame],
            sourcePositions: [SOFAVector3(x: 1, y: 0, z: 0)],
            emitterPositions: Array(
                repeating: .zero,
                count: emitterCount
            ),
            delaysSamples: delays,
            impulseResponses: ir
        )
    }
}
