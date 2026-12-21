import SwiftUI

/// E38 S39 (design note I16, 2): a response drawn with grey bands over the frequencies a music measurement cannot be trusted
/// at. Shared by the take sheet, the Analysis tab and (as `MeasurementOverlayShading`) the library overlay.
struct MeasurementShadedResponsePlot: View {
    let response: RoomCorrectionFrequencyResponse
    let confidence: MusicTakeConfidence
    var height: CGFloat = 180

    var shaded: [MusicTakeConfidence.MusicTakeRange] {
        MusicTakeShading.lowConfidenceRanges(confidence.confidentRanges, low: 20, high: 20_000)
    }

    var body: some View {
        let reference = response.magnitudeDB.sorted()[response.magnitudeDB.count / 2]
        return Canvas { context, size in
            MeasurementOverlayShading.fill(shaded, in: &context, size: size, color: .gray.opacity(0.25))
            let shifted = RoomCorrectionFrequencyResponse(
                frequenciesHz: response.frequenciesHz, magnitudeDB: response.magnitudeDB.map { $0 - reference }, phaseRadians: nil)
            let points = MeasurementPlotLayout.points(shifted, size: size, minDB: -30, maxDB: 30)
            guard let first = points.first else { return }
            var path = Path()
            path.move(to: first)
            points.dropFirst().forEach { path.addLine(to: $0) }
            context.stroke(path, with: .color(.blue), lineWidth: 1.5)
        }
        .frame(height: height)
        .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
        .accessibilityLabel("Music measurement response; shaded where it is not trustworthy")
    }
}

/// The shaded ranges of the library overlay: for each overlaid music measurement, where it is not trustworthy.
enum MeasurementOverlayShading {
    struct Band: Equatable {
        var id: UUID
        var ranges: [MusicTakeConfidence.MusicTakeRange]
    }

    /// One entry per overlaid record that has confidence data; every other record (a sweep, an import) is never shaded.
    static func bands(records: [MeasurementRecord], overlayIDs: [UUID]) -> [Band] {
        overlayIDs.compactMap { id in
            guard let record = records.first(where: { $0.id == id }), record.resolvedMethod == .music,
                  let confidence = record.confidence else { return nil }
            return Band(
                id: id, ranges: MusicTakeCoverage.gaps(of: confidence.confidentRanges, low: 20, high: 20_000))
        }
    }

    static func fill(
        _ ranges: [MusicTakeConfidence.MusicTakeRange], in context: inout GraphicsContext, size: CGSize, color: Color
    ) {
        let lo = log10(20.0), hi = log10(20_000.0)
        for range in ranges {
            let x0 = size.width * CGFloat((log10(max(20, range.lowHz)) - lo) / (hi - lo))
            let x1 = size.width * CGFloat((log10(min(20_000, range.highHz)) - lo) / (hi - lo))
            context.fill(Path(CGRect(x: x0, y: 0, width: max(0, x1 - x0), height: size.height)), with: .color(color))
        }
    }
}
