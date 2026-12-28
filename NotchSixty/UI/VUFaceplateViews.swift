import AppKit
import SwiftUI

// E38 I12 (owner, 12 Dec 2026): the VU faceplate wings. Cream housing, amber-on-dark readout windows, engraved caps
// labels, a machined fader cap, small lamps and a bat-handle toggle. Presentation only: the engine is reached through the
// same `AudioIOEngine` setters the old Master Volume card used.

// MARK: Shared parts

private struct VUEngraved: ViewModifier {
    let palette: StereoSignatureVUPalette
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content
            .font(.system(size: 8.5, weight: .semibold, design: .rounded))
            .tracking(1.1)
            .foregroundStyle(palette.branding.opacity(0.78))
            .shadow(color: palette.brandingHighlight, radius: 0, y: colorScheme == .dark ? -0.6 : 0.7)
            .lineLimit(1)
    }
}

extension View {
    fileprivate func vuEngraved(_ palette: StereoSignatureVUPalette) -> some View { modifier(VUEngraved(palette: palette)) }
}

/// A small amber-on-dark LCD window.
struct VUAmberDisplay: View {
    let text: String
    var width: CGFloat = 100
    var height: CGFloat = 22
    var size: CGFloat = 15
    var dimmed = false
    /// A smaller unit after the number, in the same amber, on the same baseline (inside the box).
    var unit: String?

    static let amber = Color(red: 1.0, green: 0.70, blue: 0.20)

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 2) {
            Text(text).font(.system(size: size, weight: .medium, design: .monospaced))
            if let unit { Text(unit).font(.system(size: max(size * 0.6, 7), weight: .medium, design: .monospaced)) }
        }
            .foregroundStyle(Self.amber.opacity(dimmed ? 0.35 : 1))
            .shadow(color: Self.amber.opacity(dimmed ? 0 : 0.55), radius: 3)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, VUFaceplateLayout.displayHorizontalPadding)
            .frame(width: width, height: height, alignment: .trailing)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinearGradient(colors: [Color(white: 0.04), Color(white: 0.11)], startPoint: .top, endPoint: .bottom))
            )
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(.black.opacity(0.7), lineWidth: 1))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).inset(by: -1).stroke(.white.opacity(0.28), lineWidth: 0.6))
    }
}

/// A small lamp: dark glass when out, glowing when lit. `brightness` runs 0 (out) to 1 (full).
struct VULamp: View {
    let brightness: Double
    let color: Color
    var diameter: CGFloat = 9

    var body: some View {
        let lit = max(0, min(1, brightness))
        Circle()
            .fill(RadialGradient(
                colors: [color.opacity(0.25 + 0.75 * lit), color.opacity(0.18 + 0.82 * lit), Color(white: 0.08)],
                center: UnitPoint(x: 0.4, y: 0.35), startRadius: 0, endRadius: diameter * 0.75))
            .frame(width: diameter, height: diameter)
            .overlay(Circle().stroke(.black.opacity(0.6), lineWidth: 1))
            .shadow(color: color.opacity(0.85 * lit), radius: 4 * lit)
            .accessibilityHidden(true)
    }
}

// MARK: Left wing: master volume fader and mute

struct VUFaceplateLeftWing: View {
    var engine: AudioIOEngine
    let palette: StereoSignatureVUPalette
    var onFaderFrame: ((CGRect) -> Void)?
    var onReadoutFrame: ((CGRect) -> Void)?
    @AppStorage(PreferenceKeys.Application.volumeStepResolution, store: ProductProcessEnvironment.preferences)
    private var storedVolumeStepResolution = ApplicationVolumeStepResolution.standard.rawValue
    @State private var hovering = false
    @State private var editing = false
    @State private var draft = ""
    @State private var scrollMonitor: Any?
    @State private var pointerFocus = false
    @FocusState private var faderFocused: Bool
    @FocusState private var fieldFocused: Bool

    private var mapping: MasterVolumeFaderMapping {
        MasterVolumeFaderMapping(
            controlMode: engine.masterVolumeCapabilities.controlMode, storedStepResolution: storedVolumeStepResolution)
    }
    private var level: Double { engine.masterVolumeConfiguration.level }
    private var muted: Bool { engine.masterVolumeConfiguration.muted }
    private var live: Bool {
        ProcessingOffPresentation.volumeControlsLive(
            flagEnabled: FeatureFlags().isEnabled(.silenceWhenOff), lifecycle: engine.lifecycleState)
    }

    private func setLevel(_ new: Double) {
        guard live else { return }
        try? engine.setMasterVolumeLevel(min(max(new, 0), 1))
    }

    var body: some View {
        let mapping = self.mapping
        // The fader track is as tall as the right wing's stack and lines up with it top and bottom; the label, readout and
        // MUTE sit beside it.
        HStack(alignment: .top, spacing: VUFaceplateLayout.faderGap) {
            fader(mapping)
                .frame(width: VUFaceplateLayout.faderWidth, height: VUFaceplateLayout.stackHeight)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(VUFaceplateLayout.housingSpace)) }) { onFaderFrame?($0) }
            // The readout box and its caption are centred between the fader column and the left VU window, and the box's top
            // lines up with the top of the VU housings (the meter windows).
            VStack(alignment: .center, spacing: 8) {
                readout(mapping)
                Text("MASTER VOLUME").vuEngraved(palette).fixedSize()
                Spacer(minLength: 0)
                muteButton
            }
            .padding(.top, VUFaceplateLayout.readoutTopInset)
            .frame(width: VUFaceplateLayout.readoutColumnWidth, height: VUFaceplateLayout.stackHeight, alignment: .top)
        }
        .padding(.leading, VUFaceplateLayout.wingPadding)
        .frame(width: VUFaceplateLayout.wingWidth, alignment: .leading)
    }

    // The fader: recessed slot, engraved scale, machined cap.
    private func fader(_ mapping: MasterVolumeFaderMapping) -> some View {
        let position = mapping.position(forLevel: level)
        let marks = Array(mapping.scaleMarks().enumerated().filter { mapping.decibelLinear ? $0.offset % 2 == 0 : true }.map(\.element))
        return GeometryReader { proxy in
            let capHeight: CGFloat = 16
            let travel = max(proxy.size.height - capHeight, 1)
            let y = (1 - position) * travel + capHeight / 2
            ZStack(alignment: .topLeading) {
                ForEach(marks, id: \.label) { mark in
                    HStack(spacing: 2) {
                        Text(mark.label).font(.system(size: 7.5, weight: .medium, design: .rounded)).monospacedDigit()
                            .foregroundStyle(palette.branding.opacity(0.7))
                        Rectangle().fill(palette.branding.opacity(0.6)).frame(width: 4, height: 1)
                    }
                    .position(x: 14, y: (1 - mark.position) * travel + capHeight / 2)
                }
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(LinearGradient(colors: [.black.opacity(0.85), Color(white: 0.2)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: 5, height: proxy.size.height)
                    .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(palette.brandingHighlight.opacity(0.5), lineWidth: 0.6))
                    .position(x: 40, y: proxy.size.height / 2)
                faderCap
                    .shadow(color: VUFocusCue.shows(focused: faderFocused, pointerInitiated: pointerFocus)
                        ? VUAmberDisplay.amber.opacity(0.95) : .clear, radius: 5)
                    .position(x: 40, y: y)
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                pointerFocus = true
                faderFocused = true
                let p = 1 - min(max((value.location.y - capHeight / 2) / travel, 0), 1)
                setLevel(mapping.level(forPosition: p))
            })
        }
        .focusable()
        .focusEffectDisabled()
        .focused($faderFocused)
        .onChange(of: faderFocused) { _, focused in if !focused { pointerFocus = false } }
        .onKeyPress(.upArrow) { setLevel(mapping.level(afterSteps: 1, from: level)); return .handled }
        .onKeyPress(.rightArrow) { setLevel(mapping.level(afterSteps: 1, from: level)); return .handled }
        .onKeyPress(.downArrow) { setLevel(mapping.level(afterSteps: -1, from: level)); return .handled }
        .onKeyPress(.leftArrow) { setLevel(mapping.level(afterSteps: -1, from: level)); return .handled }
        .onHover { inside in
            hovering = inside
            updateScrollMonitor(active: inside)
        }
        .onDisappear { updateScrollMonitor(active: false) }
        .accessibilityElement()
        .accessibilityLabel("Master volume")
        .accessibilityValue(mapping.readout(forLevel: level))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: setLevel(mapping.level(afterSteps: 1, from: level))
            case .decrement: setLevel(mapping.level(afterSteps: -1, from: level))
            @unknown default: break
            }
        }
        .opacity(live ? 1 : 0.5)
    }

    private var faderCap: some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(LinearGradient(colors: [Color(white: 0.92), Color(white: 0.62), Color(white: 0.80)], startPoint: .top, endPoint: .bottom))
            .frame(width: 30, height: 16)
            .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).stroke(.black.opacity(0.55), lineWidth: 0.8))
            .overlay(Rectangle().fill(.black.opacity(0.7)).frame(width: 24, height: 1.4))
            .overlay(
                VStack(spacing: 2) {
                    ForEach(0..<2, id: \.self) { _ in Rectangle().fill(.white.opacity(0.7)).frame(width: 24, height: 0.6) }
                }.offset(y: -4.5))
    }

    /// Scroll wheel fine adjust while the pointer is over the fader. A local monitor, installed only while hovering.
    private func updateScrollMonitor(active: Bool) {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor); self.scrollMonitor = nil }
        guard active else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard hovering else { return event }
            let delta = event.scrollingDeltaY
            guard delta != 0 else { return nil }
            setLevel(mapping.level(afterScroll: delta, precise: event.hasPreciseScrollingDeltas, from: level))
            return nil
        }
    }

    @ViewBuilder private func readout(_ mapping: MasterVolumeFaderMapping) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if editing {
                TextField("Volume", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .medium, design: .monospaced))
                    .foregroundStyle(VUAmberDisplay.amber)
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, 6)
                    .frame(width: VUFaceplateLayout.readoutWidth, height: 22)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(white: 0.06)))
                    .focused($fieldFocused)
                    .onSubmit {
                        if let typed = mapping.level(fromTyped: draft) { setLevel(typed) }
                        editing = false
                    }
                    .onExitCommand { editing = false }
                    .accessibilityLabel("Master volume, type a value")
            } else {
                VUAmberDisplay(text: mapping.displayValue(forLevel: level), width: VUFaceplateLayout.readoutWidth, dimmed: muted,
                               unit: mapping.displayUnit)
                    .onTapGesture(count: 2) {
                        guard live else { return }
                        draft = mapping.displayValue(forLevel: level)
                        editing = true
                        fieldFocused = true
                    }
                    .help("Double-click to type a level")
                    .accessibilityHidden(true)
            }
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(VUFaceplateLayout.housingSpace)) }) { onReadoutFrame?($0) }
    }

    private var muteButton: some View {
        Button {
            guard live else { return }
            try? engine.setMasterMuted(!muted)
        } label: {
            HStack(spacing: 5) {
                VULamp(brightness: muted ? 1 : 0, color: .red, diameter: 8)
                Text("MUTE").vuEngraved(palette)
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinearGradient(colors: [palette.housingRim.opacity(0.5), .black.opacity(0.12)], startPoint: .top, endPoint: .bottom)))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(.black.opacity(0.4), lineWidth: 0.8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .opacity(live ? 1 : 0.5)
        .accessibilityLabel("Mute")
        .accessibilityValue(muted ? "on" : "off")
        .help("Mute the output")
    }
}

// MARK: Right wing: loudness displays, lamps and the meters lever

struct VUFaceplateStatus: Equatable {
    var dspOn = false
    var limiterBrightness = 0.0
    var clipLit = false
}

struct VUFaceplateRightWing: View {
    let status: VUFaceplateStatus
    let live: DashboardLiveFigures
    let palette: StereoSignatureVUPalette
    var scopePoints: VUScopeTrail = VUScopeTrail()
    let clearClip: () -> Void
    var onStackFrame: ((CGRect) -> Void)?

    var body: some View {
        VStack(alignment: .center, spacing: VUFaceplateLayout.stackGap) {
            VUScope(trail: scopePoints, palette: palette, diameter: VUFaceplateLayout.scopeDiameter)
                .frame(height: VUFaceplateLayout.scopeBlockHeight)
            VStack(spacing: VUFaceplateLayout.rowGap) {
                VUFaceplateFigureRow(caption: "LUFS-I", live: live, figure: \.faceplateLUFS, label: "Integrated loudness, LUFS")
                VUFaceplateFigureRow(caption: "PEAK", live: live, figure: \.faceplatePeak, label: "True peak, dBTP")
                VUFaceplateFigureRow(caption: "HEADROOM", live: live, figure: \.faceplateHeadroom, label: "Headroom, dB")
            }
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                lampRow("DSP", brightness: status.dspOn ? 1 : 0, color: .green)
                Spacer(minLength: 0)
                lampRow("LIMIT", brightness: status.limiterBrightness, color: Color(red: 1, green: 0.7, blue: 0.1))
                Spacer(minLength: 0)
                Button(action: clearClip) { lampRow("CLIP", brightness: status.clipLit ? 1 : 0, color: .red).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .help("Click to clear the clip lamp")
                    .accessibilityLabel("Clip")
                    .accessibilityValue(status.clipLit ? "lit" : "clear")
                    .accessibilityHint("Clears the clip lamp")
                Spacer(minLength: 0)
            }
            .frame(width: VUFaceplateLayout.rowWidth, height: VUFaceplateLayout.lampRowHeight)
        }
        .frame(height: VUFaceplateLayout.stackHeight)
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(VUFaceplateLayout.housingSpace)) }) { onStackFrame?($0) }
        .frame(width: VUFaceplateLayout.rightWingWidth, alignment: .center)
    }

    private func lampRow(_ title: String, brightness: Double, color: Color) -> some View {
        HStack(spacing: 3) {
            VULamp(brightness: brightness, color: color, diameter: 8)
            Text(title).vuEngraved(palette).font(.system(size: 7, weight: .semibold, design: .rounded)).tracking(0.6)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One dark cell with an amber outline: the label on the left, the value right-aligned in amber mono. Redraws only when
/// its own value changes.
private struct VUFaceplateFigureRow: View {
    let caption: String
    let live: DashboardLiveFigures
    let figure: KeyPath<DashboardLiveFigures, String>
    let label: String

    var body: some View {
        let value = live[keyPath: figure]
        let _ = ViewBodyProbe.tick("faceplate.\(caption)")
        return HStack(spacing: 4) {
            Text(caption)
                .font(.system(size: 8, weight: .semibold, design: .rounded)).tracking(0.5)
                .foregroundStyle(Color(red: 0.659, green: 0.604, blue: 0.518))      // #A89A84
                .lineLimit(1).fixedSize()
            Spacer(minLength: 2)
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(VUAmberDisplay.amber)
                .shadow(color: VUAmberDisplay.amber.opacity(0.5), radius: 2.5)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, VUFaceplateLayout.rowPadding)
        .frame(width: VUFaceplateLayout.rowWidth, height: VUFaceplateLayout.rowHeight)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(red: 0.118, green: 0.098, blue: 0.075)))   // #1E1913
        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(Color(red: 0.722, green: 0.541, blue: 0.243), lineWidth: 1))  // #B88A3E
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

// MARK: The stereo scope

/// A small round CRT showing the output's stereo field: dark green screen, faint graticule (horizontal, vertical and both
/// diagonals), green phosphor trace with a short persistence, M, L and R markers lit faintly. The points are the core's
/// goniometer (the Stereo page's feed); this view only draws them.
struct VUScope: View {
    let trail: VUScopeTrail
    let palette: StereoSignatureVUPalette
    var diameter: CGFloat = 112
    private static let phosphor = Color(red: 0.30, green: 1.0, blue: 0.42)

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().fill(Color(red: 0.776, green: 0.753, blue: 0.706))                        // #C6C0B4
                Circle().inset(by: 0.5).stroke(Color(red: 0.561, green: 0.525, blue: 0.463), lineWidth: 1)   // #8F8676
                Circle().inset(by: 4).fill(Color(red: 0.051, green: 0.122, blue: 0.078))             // #0D1F14
                Canvas { context, size in draw(context: context, size: size) }
                    .padding(6)
                    .clipShape(Circle().inset(by: 4))
                Circle().inset(by: 4).stroke(.black.opacity(0.6), lineWidth: 0.8)
            }
            .frame(width: diameter, height: diameter)
            Text("STEREO").vuEngraved(palette).font(.system(size: 7.5, weight: .semibold, design: .rounded))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stereo scope")
        .accessibilityValue(trail.frames.isEmpty ? "No signal" : "Showing the stereo field")
    }

    private func draw(context: GraphicsContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) / 2
        let grid = Self.phosphor.opacity(0.16)
        var lines = Path()
        lines.move(to: CGPoint(x: center.x - radius, y: center.y)); lines.addLine(to: CGPoint(x: center.x + radius, y: center.y))
        lines.move(to: CGPoint(x: center.x, y: center.y - radius)); lines.addLine(to: CGPoint(x: center.x, y: center.y + radius))
        let d = radius * 0.7071
        lines.move(to: CGPoint(x: center.x - d, y: center.y + d)); lines.addLine(to: CGPoint(x: center.x + d, y: center.y - d))
        lines.move(to: CGPoint(x: center.x - d, y: center.y - d)); lines.addLine(to: CGPoint(x: center.x + d, y: center.y + d))
        context.stroke(lines, with: .color(grid), lineWidth: 0.6)
        context.stroke(Path(ellipseIn: CGRect(x: center.x - radius * 0.5, y: center.y - radius * 0.5, width: radius, height: radius)),
                       with: .color(grid.opacity(0.7)), lineWidth: 0.5)
        // Markers: M on top (mono), L and R on the diagonals, lit faintly.
        for (text, at) in [("M", CGPoint(x: center.x, y: center.y - radius + 6)),
                           ("L", CGPoint(x: center.x - d + 3, y: center.y - d + 5)),
                           ("R", CGPoint(x: center.x + d - 3, y: center.y - d + 5))] {
            context.draw(Text(text).font(.system(size: 7, weight: .bold, design: .rounded)).foregroundStyle(Self.phosphor.opacity(0.5)), at: at)
        }
        for (index, frame) in trail.frames.enumerated() {
            var dots = Path()
            for p in VUScope.screenPoints(frame, radius: radius, center: center) {
                dots.addRect(CGRect(x: p.x - 1.1, y: p.y - 1.1, width: 2.2, height: 2.2))
            }
            context.fill(dots, with: .color(Self.phosphor.opacity(trail.opacity(at: index))))
        }
    }

    /// Screen positions of goniometer points: the Stereo page's display shaping, scaled so full scale sits at the screen edge.
    static func screenPoints(_ points: [ProductionGoniometerPoint], radius: CGFloat, center: CGPoint) -> [CGPoint] {
        let scale = radius * 0.92 / CGFloat(2.0.squareRoot())
        return points.map { point in
            let shaped = ProductionStereoAnalysisView.goniometerDisplayPoint(x: point.x, y: point.y)
            return CGPoint(x: center.x + shaped.x * scale, y: center.y - shaped.y * scale)
        }
    }
}

// MARK: The METERS bat-handle toggle

/// The old-amp lever for the output VU meters: up is on, down is off.
enum VUMetersLeverModel {
    static let dragThreshold: CGFloat = 6

    /// The state after a gesture that ended with vertical translation `dy` (down is positive): a click toggles, a drag in
    /// the throw direction sets that end of the throw.
    static func state(after dy: CGFloat, from current: Bool) -> Bool {
        if abs(dy) < dragThreshold { return !current }
        return dy < 0
    }

    /// The handle's vertical scale about the pivot: +1 points up (on), -1 points down (off); the flip passes through 0.
    static func verticalScale(isOn: Bool) -> Double { isOn ? 1 : -1 }

    /// Where the tip is relative to the pivot (screen coordinates, y down) for a bat of `length`, `progress` of the way
    /// through the flip from `from` to the other state (0...1). The x coordinate is always 0.
    static func tip(isOn: Bool, length: Double, progress: Double = 1, flipping: Bool = false) -> CGPoint {
        let end = verticalScale(isOn: isOn)
        let start = flipping ? -end : end
        let scale = start + (end - start) * min(max(progress, 0), 1)
        return CGPoint(x: 0, y: -scale * length)
    }
}

/// A bat-handle switch in the same style for METERS and STYLE: a small engraving above, the name below and an
/// optional lamp to its right. The whole cell is the hit area.
struct VUBatSwitch: View {
    @Binding var isOn: Bool
    let caption: String
    let palette: StereoSignatureVUPalette
    var accessibilityName: String
    var help: String
    var lamp: Color?
    var boldCaption = false
    var topLabel = "ON"
    /// Optional spoken value for the toggle (the style switch says Light or Dark).
    var valueText: ((Bool) -> String)?
    var enabled = true
    /// Reports the lever base's horizontal centre in the faceplate's `leverSpace` (for the layout test).
    var onLeverMidX: ((CGFloat) -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The lever and its round base are the anchor (ON above, the name below, the lamp off the right), so the lever's
        // axis sits exactly under its VU meter.
        VStack(spacing: 0) {
            label(topLabel, active: isOn).padding(.bottom, 4)
            ZStack {
                bezel
                nut
                handle
            }
            .frame(width: 44, height: 44)
            .scaleEffect(1.1)
            .frame(width: 48, height: 48)
            .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named(VUFaceplateLayout.leverSpace)).midX }) { onLeverMidX?($0) }
            // The name sits below the lever; off is implied by the lever's position.
            Text(caption).vuEngraved(palette)
                .font(.system(size: 7.5, weight: boldCaption ? .heavy : .semibold, design: .rounded))
                .tracking(0.8)
                .fixedSize()
                .padding(.top, 5)
        }
        .overlay(alignment: .trailing) {
            if let lamp {
                VULamp(brightness: isOn ? 1 : 0, color: lamp, diameter: 8)
                    .alignmentGuide(.trailing) { $0[.leading] - 8 }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 1)
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.5)
        .focusEffectDisabled()
        .gesture(DragGesture(minimumDistance: 0).onEnded { value in
            guard enabled else { return }
            let next = VUMetersLeverModel.state(after: value.translation.height, from: isOn)
            guard next != isOn else { return }
            isOn = next
        })
        .accessibilityRepresentation {
            Toggle(accessibilityName, isOn: $isOn).accessibilityValue(valueText?(isOn) ?? (isOn ? "on" : "off")).disabled(!enabled)
        }
        .help(help)
    }

    private func label(_ text: String, active: Bool) -> some View {
        Text(text)
            .font(.system(size: 7.5, weight: .bold, design: .rounded))
            .tracking(1)
            .foregroundStyle(palette.branding.opacity(active ? 1.0 : 0.42))
            .shadow(color: palette.brandingHighlight, radius: 0, y: colorScheme == .dark ? -0.6 : 0.7)
    }

    private var bezel: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(white: 0.10), Color(white: 0.28)], startPoint: .top, endPoint: .bottom))
            .overlay(Circle().stroke(
                LinearGradient(colors: [.white.opacity(0.75), Color(white: 0.45), .black.opacity(0.5)], startPoint: .top, endPoint: .bottom),
                lineWidth: 3))
            .overlay(Circle().inset(by: 3).stroke(.black.opacity(0.6), lineWidth: 1.2))
    }

    private var nut: some View {
        Hexagon()
            .fill(LinearGradient(colors: [Color(white: 0.9), Color(white: 0.5)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(Hexagon().stroke(.black.opacity(0.55), lineWidth: 0.8))
            .frame(width: 20, height: 20)
    }

    /// Chrome bat handle, narrow at the pivot and wide at a rounded tip, with a highlight stripe down one side.
    private var handle: some View {
        ZStack {
            BatHandle()
                .fill(LinearGradient(
                    colors: [Color(white: 0.55), Color(white: 0.97), Color(white: 0.62), Color(white: 0.30)],
                    startPoint: .leading, endPoint: .trailing))
                .overlay(BatHandle().stroke(.black.opacity(0.55), lineWidth: 0.8))
            BatHandle(stripe: true)
                .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            Circle().fill(Color(white: 0.12)).frame(width: 7, height: 7)
                .overlay(Circle().stroke(.white.opacity(0.35), lineWidth: 0.6))
        }
        .frame(width: 44, height: 44)
        .shadow(color: .black.opacity(0.4), radius: 2, y: isOn ? 2.5 : -2.5)
        // The bat pivots about the horizontal axis through the nut: seen from the front the tip only moves up and down
        // (a vertical flip about the pivot, so it never travels left or right, unlike an in-plane rotation).
        .scaleEffect(x: 1, y: VUMetersLeverModel.verticalScale(isOn: isOn), anchor: .center)
        // A short eased snap along the whole throw; the animation follows the state, so a change from elsewhere
        // moves the bat too. Reduce Motion jumps.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isOn)
    }
}

private struct Hexagon: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        for i in 0..<6 {
            let a = Double(i) * .pi / 3 + .pi / 6
            let pt = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// Drawn pointing up from the centre: root half-width 4.5, tip half-width 9 (about three times a classic handle), rounded tip.
private struct BatHandle: Shape {
    var stripe = false
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX, cy = rect.midY
        let tipY = rect.minY + 2, tipR: CGFloat = 9, root: CGFloat = 4.5
        var p = Path()
        if stripe {
            p.move(to: CGPoint(x: cx - tipR * 0.45, y: tipY + tipR + 1))
            p.addLine(to: CGPoint(x: cx - root * 0.4, y: cy - 4))
            return p
        }
        p.move(to: CGPoint(x: cx - root, y: cy))
        p.addLine(to: CGPoint(x: cx - tipR, y: tipY + tipR))
        p.addArc(center: CGPoint(x: cx, y: tipY + tipR), radius: tipR, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: cx + root, y: cy))
        p.closeSubpath()
        return p
    }
}
