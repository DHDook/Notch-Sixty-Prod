import XCTest
@testable import NotchSixty

/// E29 S9: the shared room model ships. The flag is graduated (on by default, off with a launch argument), the app wires
/// the model at construction, and a seat chosen on the seat map reaches Conversation Focus and the designers' gates
/// through production wiring (`RoomModelLiveWiring.attach`) with no page opened (G19). The working-set cap is in force (G9).
@MainActor
final class RoomModelShipTests: XCTestCase {
    private var root: URL!
    private var projectID: UUID?
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("roomship-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        if let projectID { ProductProcessEnvironment.preferences.removeObject(forKey: "e29.focusSeat.\(projectID.uuidString)") }
        try? FileManager.default.removeItem(at: root)
    }

    private func engine() throws -> AudioIOEngine {
        AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
    }

    private func flags(arguments: [String] = []) -> FeatureFlags {
        FeatureFlags(
            known: FeatureFlag.all, defaults: UserDefaults(suiteName: testSuiteName("e29.ship.\(UUID().uuidString)"))!,
            policy: .launchArgumentOnly, arguments: arguments, environment: [:])
    }

    private func spectrum(_ db: Double) -> [AmbientSpectrumBand] {
        (0..<64).map { i in
            let lo = 20 * pow(1000.0, Double(i) / 64)
            let hi = 20 * pow(1000.0, Double(i + 1) / 64)
            return AmbientSpectrumBand(
                lowerFrequencyHz: lo, centerFrequencyHz: (lo * hi).squareRoot(), upperFrequencyHz: hi, levelDBFS: db)
        }
    }

    private func position(_ name: String, gain: Float, rate: Double) -> RoomCorrectionMeasurementPosition {
        var ir = [Float](repeating: 0, count: 4096)
        ir[64] = gain
        var q = RoomCorrectionMeasurementQuality()
        q.sweepComplete = true
        let ch = RoomCorrectionChannelMeasurement(
            capturedAt: date, rawCapture: [], impulseResponse: ir, transferFunction: nil, quality: q)
        return RoomCorrectionMeasurementPosition(name: name, sampleRate: rate, left: ch, right: ch)
    }

    // MARK: Graduation

    func testTheFlagIsGraduatedOnByDefaultAndSwitchesOffWithALaunchArgument() {
        XCTAssertTrue(FeatureFlag.all.contains(.roomModel))
        XCTAssertTrue(FeatureFlag.roomModel.graduated)
        XCTAssertTrue(flags().isEnabled(.roomModel))
        XCTAssertFalse(flags(arguments: ["-NotchSixtyFeatures", "-e29.room-model"]).isEnabled(.roomModel))
    }

    // MARK: Production wiring

    func testTheAppConstructionWiresTheModelWhenTheFlagIsOn() throws {
        let product = ProductController(audioEngine: try engine())
        let wired = FeatureFlags().isEnabled(.roomModel)
        XCTAssertEqual(product.roomTreatmentAdvisor.roomModelLive != nil, wired)
        XCTAssertEqual(product.roomCorrectionProjects.roomModelGate != nil, wired)
        XCTAssertEqual(product.ambientCompensation.seatMusicFeed === product.roomTreatmentAdvisor.seatMusicFeed, wired)
        XCTAssertEqual(product.feedForwardSurvey.roomModelGate != nil, wired)
    }

    /// The seat map, a consumer's gate and Conversation Focus, all through `RoomModelLiveWiring.attach`, on a temporary
    /// store. A fresh advisor (a relaunch) publishes the saved choice without the Rooms page ever being built (G19).
    func testAChosenSeatReachesConversationFocusFromLaunchWithoutThePage() throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let store = RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("\(Int(rate))"))
            var project = RoomCorrectionProject(playbackSystemID: UUID(), name: "Lounge")
            project.measurements = [position("Main", gain: 0.5, rate: rate), position("Side", gain: 0.25, rate: rate)]
            try store.save(project)
            projectID = project.id
            let product = ProductController(audioEngine: try engine())

            func launch() -> (RoomTreatmentAdvisorController, RoomCorrectionProjectController) {
                let projects = RoomCorrectionProjectController(profiles: product.profiles, store: store)
                let advisor = RoomTreatmentAdvisorController(store: store)
                RoomModelLiveWiring.attach(
                    projects: projects, advisor: advisor, ambient: product.ambientCompensation, profiles: product.profiles,
                    engine: product.audioEngine, quietZone: product.activeQuietZone, survey: product.feedForwardSurvey,
                    mimo: product.mimoTreatment)
                return (advisor, projects)
            }

            // First session: the listener picks a seat on the map.
            let (first, _) = launch()
            XCTAssertEqual(first.selectedProjectID, project.id, "attach loads the projects")
            let side = try XCTUnwrap(first.seatMap.points.first { $0.name == "Side" })
            first.seatMap.setFocusSeat(side.id)
            XCTAssertEqual(first.seatMusicFeed.source?.seatName, "Side")

            // Second session: nothing opens the page; the choice is published at launch.
            let (second, projects) = launch()
            XCTAssertEqual(second.seatMusicFeed.source?.seatName, "Side", "\(rate)")
            let prediction = try XCTUnwrap(product.ambientCompensation.seatMusicFeed?.prediction(modeledPlayback: spectrum(-30)))
            let micBands = try XCTUnwrap(ThirdOctaveBandAggregator.aggregate(spectrum(-30))).bandLevelsDB
            for (level, mic) in zip(prediction.bandLevelsDB, micBands) {
                XCTAssertEqual(level, mic - 6.02, accuracy: 0.2, "\(rate)")
            }

            // A designer's gate passes measured seats through unchanged and refuses nothing it should accept.
            let gate = try XCTUnwrap(projects.roomModelGate)
            let positions = project.measurements
            XCTAssertEqual(try gate(.roomCorrectionDesign, positions), positions, "\(rate)")
            first.seatMap.setFocusSeat(nil)
        }
    }

    // MARK: Working set (G9)

    func testTheAppRefusesResponsesLongerThanTheWorkingSetCap() {
        XCTAssertEqual(RoomModelInterpolator.maxFFTSize, 1 << 20)
        XCTAssertLessThanOrEqual(RoomModelInterpolator.maxFFTSize, Int(N60_ROOMMODEL_MAX_FFT_SIZE))
        XCTAssertEqual(RoomModelInterpolator.fftSize(forFrames: 1 << 20), UInt32(1 << 20))
        XCTAssertNil(RoomModelInterpolator.fftSize(forFrames: (1 << 20) + 1))
        XCTAssertNil(RoomModelInterpolator.fftSize(forFrames: 0))
        // The longest response the app stores at 384 kHz (1.4 s) is well inside the cap.
        XCTAssertEqual(RoomModelInterpolator.fftSize(forFrames: Int(384_000 * 1.4)), UInt32(1 << 20))
    }
}
