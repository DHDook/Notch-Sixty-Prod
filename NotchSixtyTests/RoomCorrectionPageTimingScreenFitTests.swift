import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// AGENTS.md section 13 for E38 S7: the "Correct" picker with its longest reasons hosts within 1,280 x 800 and
/// 1,920 x 1,000 without growing past the page width.
@MainActor
final class RoomCorrectionPageTimingScreenFitTests: XCTestCase {
    func testPickerFitsAtBothReferenceSizes() {
        let availability = RoomCorrectionDesignKind.allCases.map {
            (kind: $0, reason: $0.isLaneKind ? RoomCorrectionPageTimingError.needsRoomLanes.errorDescription : nil)
        }
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ScrollView {
                    RoomCorrectionCorrectKindPicker(
                        kind: .constant(.timingOnly), availability: availability,
                        notice: "Level and timing was not possible, so this design corrects level only. "
                            + (RoomCorrectionPageTimingError.doesNotFit(sampleRate: 384_000).errorDescription ?? ""))
                    .padding(28)
                },
                size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width, "picker wider than \(size.width)")
        }
    }
}
