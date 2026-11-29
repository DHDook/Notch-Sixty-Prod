import XCTest
@testable import NotchSixty

/// E8 S16 (G10, G11): clock warning across devices, low-latency fallback statement, 4-way template and slope/family.
@MainActor
final class WayClockAndTemplateTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func ep(_ i: UInt32, _ uid: String = "devA") -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: i)
    }

    private func isClock(_ w: SpeakerRoutingWarning) -> Bool {
        if case .speakerAcrossDevices = w { return true }
        return false
    }

    private func twoWayModel(rate: Double = 48_000, enforce: Bool = true, secondDevice: String = "devB")
        -> SpeakerRoutingEditorModel {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(
            programLanes: 2, subwoofers: 0, sampleRate: rate, enforceDriverRoles: enforce))
        XCTAssertTrue(m.applyTemplate(
            .twoWay, mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(0, secondDevice)]),
                             .init(lane: 1, name: "Right", endpoints: [ep(1), ep(1, secondDevice)])],
            crossoverHz: [2_000]))
        return m
    }

    func testClockWarningTable() {
        for rate in Self.rates {
            let split = twoWayModel(rate: rate).validation
            XCTAssertTrue(split.isValid)
            let clock = split.warnings.filter(isClock)
            XCTAssertEqual(clock.count, 2)
            XCTAssertEqual(clock.first, .speakerAcrossDevices(speaker: "Left", devices: ["devA", "devB"]))
            XCTAssertFalse(twoWayModel(rate: rate, secondDevice: "devA").validation.warnings.contains(where: isClock))
            XCTAssertFalse(twoWayModel(rate: rate, enforce: false).validation.warnings.contains(where: isClock))
        }
    }

    func testClockWarningNeedsOneAcknowledgementPerRouting() {
        let m = twoWayModel()
        XCTAssertTrue(m.messages.contains { $0.contains("drift compensation") })
        XCTAssertEqual(m.pendingClockWarnings.count, 2)
        m.acknowledgeClockWarnings()
        XCTAssertTrue(m.pendingClockWarnings.isEmpty)
        XCTAssertFalse(m.messages.contains { $0.contains("drift compensation") })
        // Moving a way to a third device is a new routing: asked again.
        m.replace(twoWayModel(secondDevice: "devC").configuration)
        XCTAssertEqual(m.pendingClockWarnings.count, 2)
    }

    /// G27: the acknowledgement is stored with the routing, so it survives a save and a reload.
    func testClockAcknowledgementIsStoredWithTheRoutingAndSurvivesReload() throws {
        let m = twoWayModel()
        var committed: SpeakerRoutingConfiguration?
        m.onCommit = { committed = $0 }
        m.acknowledgeClockWarnings()
        let stored = try XCTUnwrap(committed)
        XCTAssertFalse(stored.acknowledgedClockKeys.isEmpty)
        let data = try JSONEncoder().encode(stored)
        let reloaded = try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: data)
        let fresh = SpeakerRoutingEditorModel(configuration: reloaded, context: m.context)
        XCTAssertTrue(fresh.pendingClockWarnings.isEmpty)
        XCTAssertFalse(fresh.messages.contains { $0.contains("drift compensation") })
        var again = 0
        fresh.onCommit = { _ in again += 1 }
        fresh.acknowledgeClockWarnings()
        XCTAssertEqual(again, 0)
    }

    func testRoutingSavedWithoutAcknowledgementsDecodesUnchanged() throws {
        let m = twoWayModel()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(m.configuration)) as? [String: Any])
        object.removeValue(forKey: "acknowledgedClockKeys")
        let old = try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(old, m.configuration)
        XCTAssertTrue(old.acknowledgedClockKeys.isEmpty)
    }

    func testPipelineMarksSplitSpeakerAndLowLatencyFallback() {
        let m = twoWayModel()
        var config = m.configuration
        config.speakers[0].ways[0].realisation = .fir
        m.replace(config)
        m.context.lowLatency = true
        let rows = SpeakerRoutingPipeline.rows(m.configuration, context: m.context)
        XCTAssertTrue(rows.allSatisfy { $0.notes.contains { $0.contains("more than one device") } })
        XCTAssertEqual(rows.filter { $0.notes.contains { $0.contains("rendered as IIR") } }.count, 1)
        XCTAssertTrue(m.messages.contains { $0.contains("low-latency") })
        m.context.lowLatency = false
        XCTAssertFalse(m.messages.contains { $0.contains("low-latency") })
        m.context.enforceDriverRoles = false
        XCTAssertTrue(SpeakerRoutingPipeline.rows(m.configuration, context: m.context).allSatisfy { $0.notes.isEmpty })
    }

    func testFourWayTemplateAtEveryRate() {
        for rate in Self.rates {
            let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(
                programLanes: 2, subwoofers: 1, sampleRate: rate, enforceDriverRoles: true))
            XCTAssertTrue(m.applyTemplate(.fourWay, deviceUID: "dev"))
            XCTAssertEqual(m.configuration.wayCount, 9)
            XCTAssertEqual(m.currentTemplate, .fourWay)
            XCTAssertTrue(m.validation.isValid, "\(rate)")
            XCTAssertEqual(m.configuration.speakers[0].ways.map(\.role), [.woofer, .midrange, .midrange, .tweeter])
        }
    }

    func testTemplateTakesSlopeAndFamily() {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000))
        XCTAssertTrue(m.applyTemplate(.threeWay, deviceUID: "dev", family: .butterworth, order: 6))
        let ways = m.configuration.speakers[0].ways
        XCTAssertEqual(ways[1].highPass?.family, .butterworth)
        XCTAssertEqual(ways[1].highPass?.order, 6)
        XCTAssertEqual(ways[1].lowPass?.slopeDBPerOctave, 36)
        // Linkwitz-Riley has no odd order: refused, nothing changes.
        let before = m.configuration
        XCTAssertFalse(m.applyTemplate(.twoWay, deviceUID: "dev", family: .linkwitzRiley, order: 3))
        XCTAssertEqual(m.configuration, before)
        // Default stays LR4.
        XCTAssertTrue(m.applyTemplate(.twoWay, deviceUID: "dev"))
        XCTAssertEqual(m.configuration.speakers[0].ways[1].highPass?.family, .linkwitzRiley)
        XCTAssertEqual(m.configuration.speakers[0].ways[1].highPass?.order, 4)
    }
}
