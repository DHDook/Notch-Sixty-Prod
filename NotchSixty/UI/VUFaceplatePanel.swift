import SwiftUI

// E38 I12 (owner, 12 Dec 2026): the Dashboard VU panel as a faceplate: the two meter windows keep their size, the housing
// widens to about 1,150 pt with a master volume wing on the left and loudness displays, lamps and the peak legend on the
// right; the METERS lever sits in the centre under the brand mark. Leading-aligned on the page. Below that width the right wing moves under the meters, then the left.

struct VUFaceplatePanel: View {
    var engine: AudioIOEngine
    /// The content preset shown in the engraved line under the brand mark; nil leaves it out.
    var presetName: String?
    /// Reports the housing's laid-out size (tests read it to check the layout against the page width).
    var onHousingSize: ((CGSize) -> Void)?
    @AppStorage(PreferenceKeys.vuMetersEnabled) private var vuMetersEnabled = true
    @State private var leftVU = ProductionVUScale.minimumVU
    @State private var rightVU = ProductionVUScale.minimumVU
    @State private var leftOver = VUFadingLamp(fadeSeconds: 2.5)
    @State private var rightOver = VUFadingLamp(fadeSeconds: 2.5)
    @State private var limiter = VUFadingLamp(fadeSeconds: 0.4)
    @State private var clip = VUClipLamp()
    @State private var integratedLUFS: Double?
    @ObservedObject private var history = ProductionMeterHub.eventHistory
    @Environment(\.colorScheme) private var colorScheme

    private var palette: StereoSignatureVUPalette { StereoSignatureVUPalette(darkAppearance: colorScheme == .dark) }

    private var status: VUFaceplateStatus {
        VUFaceplateStatus(
            integratedLUFS: integratedLUFS,
            peakOutputLinear: history.health.peakOutputLinear,
            headroomDB: history.health.remainingHeadroomDB,
            dspOn: engine.lifecycleState == .running,
            limiterBrightness: limiter.brightness,
            clipLit: clip.isLit)
    }

    var body: some View {
        let palette = self.palette
        let passive = VUFaceplateText.passiveLine(
            device: engine.selectedOutputDevice?.name, sampleRate: engine.selectedOutputDevice?.nominalSampleRate,
            preset: presetName)
        let meters = VStack(spacing: 0) {
            meterView(palette: palette, passive: passive)
            // The METERS lever sits under the brand mark and the engraved line, centred between the two meters.
            VUMetersLever(isOn: $vuMetersEnabled, palette: palette)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 4)
        }
        .frame(maxWidth: VUFaceplateLayout.meterWidth)
        let left = VUFaceplateLeftWing(engine: engine, palette: palette)
        let right = VUFaceplateRightWing(status: status, palette: palette, clearClip: { clip.clear() })
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { left; meters; right }
                .frame(width: VUFaceplateLayout.wideWidth)
                .modifier(housed(palette))
            VStack(spacing: 0) {
                HStack(spacing: 0) { left; meters }
                right.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: VUFaceplateLayout.rightBelowWidth)
            .modifier(housed(palette))
            VStack(spacing: 0) {
                meters
                HStack(alignment: .top, spacing: 0) { left; right }
            }
            .frame(maxWidth: VUFaceplateLayout.meterWidth)
            .modifier(housed(palette))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: "\(engine.lifecycleState.rawValue)|\(vuMetersEnabled)") { await runMeterLoop() }
    }

    private func housed(_ palette: StereoSignatureVUPalette) -> some ViewModifier {
        VUHousedModifier(palette: palette, report: onHousingSize)
    }

    private func meterView(palette: StereoSignatureVUPalette, passive: String) -> some View {
        StereoSignatureVUMeter(
            leftVU: leftVU, rightVU: rightVU, drawsHousing: false,
            overLamps: [leftOver.brightness, rightOver.brightness])
            .frame(maxWidth: VUFaceplateLayout.meterWidth)
            .aspectRatio(3.64, contentMode: .fit)
            .overlay(alignment: .bottomLeading) {
                Text("OUTPUT  ·  0 VU = −18 dBFS")
                    .font(DesignType.caption.font.weight(.semibold).monospacedDigit())
                    .tracking(1.2)
                    .foregroundStyle(palette.branding.opacity(0.75))
                    .padding(.leading, 28)
                    .padding(.bottom, 22)
                    .accessibilityLabel("Output meters, 0 VU equals −18 dBFS")
            }
            .overlay(alignment: .bottom) {
                if !passive.isEmpty {
                    Text(passive.uppercased())
                        .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                        .tracking(1.1)
                        .foregroundStyle(palette.branding.opacity(0.6))
                        .shadow(color: palette.brandingHighlight, radius: 0, y: colorScheme == .dark ? -0.6 : 0.7)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: 300)
                        .padding(.bottom, 6)
                        .accessibilityLabel("Output \(passive)")
                }
            }
    }

    @MainActor
    private func runMeterLoop() async {
        guard engine.lifecycleState == .running, vuMetersEnabled else {
            reset()
            return
        }
        let demandToken = ProductionOutputVUMeterDemand.acquire()
        let ledger = ProductionMetersView.analysisDemandLedger(for: engine)
        let demand = ledger.acquire(UInt32(N60_ANALYSIS_DEMAND_STEREO) | ProductionAnalysisDemand.loudness)
        defer {
            ProductionOutputVUMeterDemand.release(demandToken)
            ledger.release(demand)
            reset()
        }
        // The shared hub is the only reader of the read-and-reset meters (E28 S1).
        let hub = ProductionMeterHub.shared(for: engine)
        let token = hub.subscribe(hertz: 20)
        defer { hub.unsubscribe(token) }
        let interval = 0.05
        var polls = 0
        while !Task.isCancelled && engine.lifecycleState == .running && vuMetersEnabled {
            let readings = hub.take(token)
            if let left = readings["output.L"], let right = readings["output.R"] {
                leftVU = ProductionVUScale.smoothed(current: leftVU, target: ProductionVUScale.vu(fromLinearRMS: left.rmsLinear))
                rightVU = ProductionVUScale.smoothed(current: rightVU, target: ProductionVUScale.vu(fromLinearRMS: right.rmsLinear))
                let truePeak = readings["output.truePeak"]?.truePeakLinear ?? left.truePeakLinear ?? right.truePeakLinear
                let truePeakDB = truePeak.flatMap { $0 > 0 ? 20 * log10(Double($0)) : nil }
                leftOver.update(overRangeCount: left.overRangeSamples, truePeakDBTP: nil, elapsed: interval)
                rightOver.update(overRangeCount: right.overRangeSamples, truePeakDBTP: nil, elapsed: interval)
                clip.update(overRangeCounts: [left.overRangeSamples, right.overRangeSamples], truePeakDBTP: truePeakDB)
            }
            if let reduction = readings[GainReductionSource.limiter.channelID]?.peakLinear, reduction > 0.05 {
                limiter.light()
            } else {
                limiter.fade(interval)
            }
            if polls % 10 == 0 {
                let value = engine.productionAnalysisSnapshot().loudnessOutput?.integrated
                if value != integratedLUFS { integratedLUFS = value }
            }
            polls += 1
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func reset() {
        leftVU = ProductionVUScale.minimumVU
        rightVU = ProductionVUScale.minimumVU
        leftOver.clear()
        rightOver.clear()
        limiter.clear()
        integratedLUFS = nil
    }
}

private struct VUHousedModifier: ViewModifier {
    let palette: StereoSignatureVUPalette
    let report: ((CGSize) -> Void)?
    func body(content: Content) -> some View {
        content
            .background(StereoSignatureVUHousing(palette: palette))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { report?($0) }
    }
}
