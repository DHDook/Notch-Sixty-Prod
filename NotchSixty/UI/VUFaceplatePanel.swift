import SwiftUI

// E38 I12 (owner, 12 Dec 2026): the Dashboard VU panel as a faceplate: the two meter windows keep their size, the housing
// widens to about 1,150 pt with a master volume wing on the left and loudness displays, lamps and the peak legend on the
// right; the METERS lever sits in the centre under the brand mark. Leading-aligned on the page. Below that width the right wing moves under the meters, then the left.

struct VUFaceplatePanel: View {
    var engine: AudioIOEngine
    /// Reports the housing's laid-out size (tests read it to check the layout against the page width).
    var onHousingSize: ((CGSize) -> Void)?
    /// Test hooks: the fader track and the right stack, in the housing's space.
    var onWingFrames: ((CGRect, CGRect) -> Void)?
    var onReadoutFrame: ((CGRect) -> Void)?
    /// Test hook: each lever's horizontal centre in the meter column, and that column's width.
    var onBatCentres: ((VUBatKind, CGFloat, CGFloat) -> Void)?
    @AppStorage(PreferenceKeys.vuMetersEnabled,
        store: ProductProcessEnvironment.preferences)
    private var vuMetersEnabled = true
    @State private var leftVU = ProductionVUScale.minimumVU
    @State private var rightVU = ProductionVUScale.minimumVU
    @State private var leftOver = VUFadingLamp(fadeSeconds: 2.5)
    @State private var rightOver = VUFadingLamp(fadeSeconds: 2.5)
    @State private var limiter = VUFadingLamp(fadeSeconds: 0.4)
    @State private var clip = VUClipLamp()
    /// E23 (G127): the three readouts; this panel's body reads none of them, their rows do.
    @State var live = DashboardLiveFigures()
    @State private var scope = VUScopeTrail()
    @State private var fader = CGRect.zero
    @State private var stack = CGRect.zero
    @State private var scopeGain = ScopeAutoGain()
    @AppStorage(PreferenceKeys.vuFaceplateStyle,
        store: ProductProcessEnvironment.preferences)
    private var faceplateStyle = ""
    @Environment(\.colorScheme) private var colorScheme

    private var faceplateDark: Bool { VUFaceplateStyle.isDark(appDark: colorScheme == .dark, stored: faceplateStyle) }
    private var palette: StereoSignatureVUPalette { StereoSignatureVUPalette(darkAppearance: faceplateDark) }

    private var status: VUFaceplateStatus {
        VUFaceplateStatus(
            dspOn: engine.lifecycleState == .running,
            limiterBrightness: limiter.brightness,
            clipLit: clip.isLit)
    }

    private var styleBinding: Binding<Bool> {
        // Lever up is light, down is dark; it always shows the faceplate's effective style.
        Binding(
            get: { VUFaceplateStyle.leverUp(appDark: colorScheme == .dark, stored: faceplateStyle) },
            set: { faceplateStyle = VUFaceplateStyle.stored(settingDark: !$0, appDark: colorScheme == .dark) })
    }

    var body: some View {
        let _ = ViewBodyProbe.tick("faceplate.panel")
        let palette = self.palette
        let meters = VStack(spacing: 0) {
            meterView(palette: palette)
            // The switch row: a clear gap under the VU meters, then ON, the lever, its name, and an even margin below.
            Color.clear.frame(height: VUFaceplateLayout.switchRowHeight)
                .overlay {
                    // STYLE under the left VU meter and METERS under the right one: each lever's axis is its meter's centre.
                    GeometryReader { proxy in
                        let w = proxy.size.width
                        VUBatSwitch(
                            isOn: styleBinding, caption: "DARK", palette: palette, accessibilityName: "Faceplate style",
                            help: "Faceplate light or dark style. By default it follows the app; this overrides it for the faceplate only.",
                            topLabel: "LIGHT", valueText: { $0 ? "Light" : "Dark" }, onLeverMidX: { onBatCentres?(.style, $0, w) })
                            .position(x: w * VUFaceplateLayout.leftMeterCentre, y: leverY(proxy.size.height))
                        VUBatSwitch(
                            isOn: $vuMetersEnabled, caption: "METERS", palette: palette, accessibilityName: "VU Meters",
                            help: "Turn the output VU meters and the stereo scope on or off",
                            onLeverMidX: { onBatCentres?(.meters, $0, w) })
                            .position(x: w * VUFaceplateLayout.rightMeterCentre, y: leverY(proxy.size.height))
                    }
                }
        }
        .coordinateSpace(name: VUFaceplateLayout.leverSpace)
        .frame(maxWidth: VUFaceplateLayout.meterWidth)
        let left = VUFaceplateLeftWing(engine: engine, palette: palette, onFaderFrame: { fader = $0; reportWings() },
                                       onReadoutFrame: { onReadoutFrame?($0) })
        let right = VUFaceplateRightWing(status: status, live: live, palette: palette, scopePoints: scope, clearClip: { clip.clear() },
                                         onStackFrame: { stack = $0; reportWings() })
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { left; meters; right }
                .coordinateSpace(name: VUFaceplateLayout.housingSpace)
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
        .onAppear { live.follow(ProductionMeterHub.eventHistory) }
        .task(id: "\(engine.lifecycleState.rawValue)|\(vuMetersEnabled)") { await runMeterLoop() }
    }

    private func reportWings() { onWingFrames?(fader, stack) }

    private func leverY(_ height: CGFloat) -> CGFloat {
        height - VUFaceplateLayout.switchBottomMargin - VUFaceplateLayout.switchBlockHeight / 2
    }

    private func housed(_ palette: StereoSignatureVUPalette) -> some ViewModifier {
        VUHousedModifier(palette: palette, report: onHousingSize)
    }

    private func meterView(palette: StereoSignatureVUPalette) -> some View {
        StereoSignatureVUMeter(
            leftVU: leftVU, rightVU: rightVU, drawsHousing: false,
            overLamps: [leftOver.brightness, rightOver.brightness], faceplateBrand: true,
            faceplateDark: faceplateDark)
            .frame(maxWidth: VUFaceplateLayout.meterWidth)
            .aspectRatio(3.64, contentMode: .fit)
    }

    @MainActor
    private func runMeterLoop() async {
        let wanted = VUScopeFeed.demand(running: engine.lifecycleState == .running, metersOn: vuMetersEnabled)
        guard wanted != 0 else {
            reset()
            return
        }
        let demandToken = ProductionOutputVUMeterDemand.acquire()
        // E23 (G131): held only while the window can be seen.
        var analysis = VisibleAnalysisDemand(ledger: ProductionMetersView.analysisDemandLedger(for: engine), mask: wanted)
        defer {
            ProductionOutputVUMeterDemand.release(demandToken)
            analysis.release()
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
            let visible = hub.isWindowVisible
            analysis.follow(visible: visible)
            guard visible else {
                // Nothing is drawn: only the clip lamp still latches, from the hub's slow read.
                if let left = readings["output.L"], let right = readings["output.R"] {
                    let truePeak = readings["output.truePeak"]?.truePeakLinear ?? left.truePeakLinear ?? right.truePeakLinear
                    clip.update(overRangeCounts: [left.overRangeSamples, right.overRangeSamples],
                                truePeakDBTP: truePeak.flatMap { $0 > 0 ? 20 * log10(Double($0)) : nil })
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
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
            if polls % 2 == 0 {
                // The core's goniometer points, as the Stereo page reads them; this only draws them.
                let snapshot = engine.productionAnalysisSnapshot()
                // The core's peak follower gives the display gain; Swift only multiplies the points it draws.
                var trail = scope
                trail.push(scopeGain.apply(snapshot.goniometer))
                if trail != scope { scope = trail }
                if polls % 10 == 0 {
                    live.setFaceplateLUFS(analysis.integrated(from: snapshot))
                }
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
        live.setFaceplateLUFS(nil)
        scope.clear()
        scopeGain.reset()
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

enum VUBatKind { case style, meters }
