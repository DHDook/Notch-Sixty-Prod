import AppKit
import Foundation
import SwiftUI

enum ProductionSection: String, CaseIterable, Identifiable, Hashable {
    case dashboard
    case equalizer
    case dynamics
    case playbackAdaptation
    case upmixer
    case meters
    case signalPath
    case speaker3D
    case system
    case speakers
    case headphones
    case speakerCalibration
    case measurementLab
    case roomCorrection
    case activeAcoustics
    case roomAdvisor
    case blindListening
    case acousticResearch
    case hardwareAcceptance
    case plugins

    static let playback: [ProductionSection] = [
        .equalizer,
        .dynamics,
        .meters,
    ]

    static let extensions: [ProductionSection] = [
        .plugins,
    ]

    /// Bench and research workspaces. They are not in the sidebar; they open
    /// from the Developer menu once "Show developer tools" is on in Settings.
    static let developerTools: [ProductionSection] = [
        .hardwareAcceptance,
        .acousticResearch,
    ]

    /// The sidebar's groups, in order. The dashboard is a standalone row
    /// above them. A selected developer tool stays visible in a Developer
    /// group until the user moves to another section.
    static func sidebarGroups(
        selection: ProductionSection? = nil,
        designLanguage: Bool = false,
        signalPath: Bool = false,
        speaker3D: Bool = false,
        upmixer: Bool = false,
        playbackAdaptation: Bool = false
    ) -> [ProductionSidebarGroup] {
        // E31 S2 (Q2): the Signal path row follows Meters in the Playback group, behind `e31.signal-path`.
        var playback = Self.playback
        // E14 S3 (E34 decision 11): the Upmixer row sits between Dynamics and Meters, behind `e14.upmixer`.
        if upmixer, let meters = playback.firstIndex(of: .meters) { playback.insert(.upmixer, at: meters) }
        // E30 S1 (Q4): Playback Adaptation has its own row straight after Dynamics, behind `e30.everyday`.
        if playbackAdaptation, let dynamics = playback.firstIndex(of: .dynamics) {
            playback.insert(.playbackAdaptation, at: dynamics + 1)
        }
        // E35 S3 (G8): the 3D sound page follows Meters, behind `e35.speaker-3d`; Signal path stays last.
        if speaker3D { playback.append(.speaker3D) }
        if signalPath { playback.append(.signalPath) }
        var groups = designLanguage ? designLanguageGroups(playback: playback) : [
            ProductionSidebarGroup(title: "Playback", sections: playback),
            ProductionSidebarGroup(title: "System", sections: systemAreaSections),
            ProductionSidebarGroup(title: "Tools", sections: systemAreaTools),
            ProductionSidebarGroup(title: "Extensions", sections: extensions),
        ]
        if let selection, developerTools.contains(selection) {
            groups.append(ProductionSidebarGroup(title: "Developer", sections: [selection]))
        }
        return groups
    }

    /// E34 S8 (behind `e34.design-language`): Playback changes or shows the
    /// sound now, Setup is done once per system, Tools is optional. The
    /// Extensions group is gone; Plug-ins moved to Tools.
    static let designLanguageGroups: [ProductionSidebarGroup] = designLanguageGroups(playback: playback)

    static func designLanguageGroups(playback: [ProductionSection]) -> [ProductionSidebarGroup] {
        [
            ProductionSidebarGroup(title: "Playback", sections: playback),
            ProductionSidebarGroup(title: "Setup", sections: [.system, .headphones, .activeAcoustics]),
            ProductionSidebarGroup(title: "Tools", sections: [.plugins, .blindListening]),
        ]
    }

    /// The row title in the sidebar. The System row is "Speakers & Room"
    /// under the new groups; the page keeps its own title.
    func sidebarTitle(designLanguage: Bool) -> String {
        designLanguage && self == .system ? "Speakers & Room" : title
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .equalizer: return "Equalizer"
        case .dynamics: return "Dynamics"
        case .playbackAdaptation: return "Playback Adaptation"
        case .upmixer: return "Upmixer"
        case .meters: return "Meters"
        case .signalPath: return "Signal path"
        case .speaker3D: return "3D sound"
        case .system: return "System"
        case .speakers: return "Speakers"
        case .headphones: return "Headphones"
        case .speakerCalibration: return "Speaker Calibration"
        case .measurementLab: return "Measurement Lab"
        case .roomCorrection: return "Room Correction"
        case .activeAcoustics: return "Active Acoustics"
        case .roomAdvisor: return "Room Advisor"
        case .blindListening: return "Blind Listening"
        case .acousticResearch: return "Acoustic Research"
        case .hardwareAcceptance: return "Hardware Acceptance"
        case .plugins: return "Plug-ins"
        }
    }

    var systemImage: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.50percent"
        case .equalizer: return "slider.horizontal.3"
        case .dynamics: return "waveform.path.ecg"
        case .playbackAdaptation: return "ear.and.waveform"
        case .upmixer: return "speaker.wave.3"
        case .meters: return "chart.xyaxis.line"
        case .signalPath: return "point.topleft.down.to.point.bottomright.curvepath"
        case .speaker3D: return "person.wave.2"
        case .system: return "slider.horizontal.below.square.and.square.filled"
        case .speakers: return "hifispeaker.2.fill"
        case .headphones: return "headphones"
        case .speakerCalibration: return "speaker.wave.3.fill"
        case .measurementLab: return "waveform.badge.magnifyingglass"
        case .roomCorrection: return "dial.medium"
        case .activeAcoustics: return "waveform.and.mic"
        case .roomAdvisor: return "wand.and.stars.inverse"
        case .blindListening: return "ear.badge.waveform"
        case .acousticResearch: return "waveform.path.ecg.rectangle"
        case .hardwareAcceptance: return "checkmark.shield.fill"
        case .plugins: return "puzzlepiece.extension"
        }
    }
}

enum ProductionVUScale {
    static let referenceDBFS = -18.0
    static let minimumVU = -40.0
    static let maximumVU = 3.0

    // Compress the quiet end and devote progressively more angular
    // resolution to the working range around 0 VU, like an analog face.
    static let scaleAnchors: [(vu: Double, position: Double)] = [
        (-40, 0.000),
        (-30, 0.090),
        (-20, 0.215),
        (-10, 0.400),
        (-7, 0.475),
        (-5, 0.545),
        (-3, 0.625),
        (-2, 0.675),
        (-1, 0.730),
        (0, 0.790),
        (1, 0.855),
        (2, 0.925),
        (3, 1.000),
    ]

    static func decibelsFS(fromLinear linear: Float) -> Double {
        guard linear.isFinite, linear > 0 else { return -.infinity }
        return 20 * log10(Double(linear))
    }

    static func vu(fromLinearRMS linear: Float) -> Double {
        let dbFS = decibelsFS(fromLinear: linear)
        guard dbFS.isFinite else { return minimumVU }
        return min(max(dbFS - referenceDBFS, minimumVU), maximumVU)
    }

    static func normalizedPosition(forVU vu: Double) -> Double {
        let value = min(max(vu, minimumVU), maximumVU)
        for index in 0..<(scaleAnchors.count - 1) {
            let lower = scaleAnchors[index]
            let upper = scaleAnchors[index + 1]
            guard value <= upper.vu else { continue }
            let span = upper.vu - lower.vu
            let fraction = span > 0 ? (value - lower.vu) / span : 0
            return lower.position + fraction * (upper.position - lower.position)
        }
        return 1
    }

    static func smoothed(current: Double, target: Double) -> Double {
        // 20 Hz UI updates with mechanical-style attack/release.
        current + (target - current) * (target > current ? 0.39 : 0.15)
    }

    // A shallow 54° sweep on a long needle, like a 1970s receiver meter and
    // the app icon. Scale positions above are unchanged; only the arc is.
    static let startAngleDegrees = 243.0
    static let sweepDegrees = 54.0
    static var endAngleDegrees: Double { startAngleDegrees + sweepDegrees }

    static func angle(forVU vu: Double) -> Double {
        startAngleDegrees + normalizedPosition(forVU: vu) * sweepDegrees
    }

    static func point(center: CGPoint, radius: CGFloat, angle: Double) -> CGPoint {
        let radians = angle * .pi / 180
        return CGPoint(x: center.x + cos(radians) * radius, y: center.y + sin(radians) * radius)
    }
}

/// What the toolbar's processing readout says. Bypass only matters while the
/// tap is running: a stopped engine reads Stopped whatever the bypass switch.
struct ProductionProcessingStatus: Equatable {
    enum Tone: Equatable {
        case active, bypassed, stopped, transitioning, failed
    }

    let title: String
    let systemImage: String
    let tone: Tone

    init(lifecycleState: AudioLifecycleState, bypassed: Bool) {
        switch lifecycleState {
        case .running where bypassed:
            (title, systemImage, tone) = ("Bypassed", "arrow.trianglehead.branch", .bypassed)
        case .running:
            (title, systemImage, tone) = ("Active", "waveform", .active)
        case .idle:
            (title, systemImage, tone) = ("Stopped", "waveform.slash", .stopped)
        case .requestingPermission, .creatingTap, .creatingAggregate, .openingOutput, .starting:
            (title, systemImage, tone) = ("Starting…", "hourglass", .transitioning)
        case .reconfiguring:
            (title, systemImage, tone) = ("Reconfiguring…", "hourglass", .transitioning)
        case .recoveringOutput:
            (title, systemImage, tone) = ("Waiting for Output", "hourglass", .transitioning)
        case .switchingInput:
            (title, systemImage, tone) = ("Switching Input…", "hourglass", .transitioning)
        case .waitingForInputDevice:
            (title, systemImage, tone) = ("Waiting for Input", "hourglass", .transitioning)
        case .outputHeldByAnotherApp:
            (title, systemImage, tone) = ("Output in Use", "lock.fill", .transitioning)
        case .stopping:
            (title, systemImage, tone) = ("Stopping…", "hourglass", .transitioning)
        case .failed:
            (title, systemImage, tone) = ("Failed", "exclamationmark.triangle.fill", .failed)
        }
    }

    var help: String {
        switch tone {
        case .active: return "Processing: audio plays through the DSP chain"
        case .bypassed: return "Bypassed: audio keeps playing, unprocessed"
        case .stopped: return "Processing is stopped: audio plays straight to the output"
        case .transitioning: return "Processing is changing state"
        case .failed: return "Processing failed. Switch Processing on to try again."
        }
    }
}

@MainActor
enum ProductionOutputVUMeterDemand {
    private static var activeRequests: Set<UUID> = []

    static func acquire() -> UUID {
        let token = UUID()
        let wasInactive = activeRequests.isEmpty
        activeRequests.insert(token)
        if wasInactive {
            N60RealtimeAudioBridgeSetOutputVUMeterDemand(true)
        }
        return token
    }

    static func release(_ token: UUID) {
        guard activeRequests.remove(token) != nil else { return }
        if activeRequests.isEmpty {
            N60RealtimeAudioBridgeSetOutputVUMeterDemand(false)
        }
    }
}

struct ProductionSidebarGroup: Hashable, Identifiable {
    let title: String
    let sections: [ProductionSection]

    var id: String { title }
}

/// The main window's selected section. The app owns it so menu commands can
/// change the selection as well as the sidebar.
@MainActor
final class ProductionNavigation: ObservableObject {
    @Published var selection: ProductionSection? = .dashboard
    /// E12: the System area's tab and the Calibrate tab's section.
    @Published var systemTab: ProductionSystemTab = .overview
    @Published var calibrateSection: ProductionCalibrateSection = .alignment
    /// E12 S18: which capture the Measure tab shows (`e12.system-pages` on).
    @Published var measureSection: ProductionMeasureSection = .speakerLab
    /// E12 S12: a Dashboard link to a Meters page; the Meters view takes it once and clears it.
    @Published var requestedMetersPage: ProductionMetersPage?
    /// E38 S43: a headroom link asks for the Output headroom card; the Dynamics page takes it once and clears it.
    @Published var requestedOutputHeadroom = false
    /// E12 S29: the "Set Up My System…" menu command asks for the guided setup; the root view takes it once and clears it.
    @Published var requestedGuidedSetup: SystemSetupPreset?

    /// Selects a section. The old workspace sections resolve to a System tab.
    func navigate(to section: ProductionSection) {
        let destination = section.systemAreaDestination
        if let tab = destination.systemTab { systemTab = tab }
        if let calibrate = destination.calibrateSection { calibrateSection = calibrate }
        selection = destination.section
    }

    func openOutputHeadroom() {
        requestedOutputHeadroom = true
        navigate(to: .dynamics)
    }
}

/// The Dynamics page as the window shows it: the page with the message of a refused undo above it (E31 G35).
struct ProductionDynamicsPage: View {
    let engine: AudioIOEngine
    let reference: ProductionReferenceNavigator
    let profiles: ProductProfileController
    let openEqualizer: () -> Void
    var navigation: ProductionNavigation? = nil

    var body: some View {
        ProductionDynamicsView(engine: engine, reference: reference, profiles: profiles, openEqualizer: openEqualizer,
                               revealOutputHeadroom: navigation?.requestedOutputHeadroom ?? false,
                               onRevealTaken: { navigation?.requestedOutputHeadroom = false })
            .undoRefusalBanner(clearsOnChangeOf: engine.dynamicsConfiguration)
    }
}

struct ProductionRootView: View {
    @ObservedObject var product: ProductController
    @ObservedObject var navigation: ProductionNavigation
    /// E12 S13: whether the menu bar item is on; with `e12.dashboard-remote` on and this false, a toolbar button hosts the remote.
    var trayInserted = true
    #if DEBUG
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var commandError: String?
    /// E38: where window-toolbar messages show (the toolbar cannot host an inline banner).
    @State private var pageMessages = PageMessageHost()
    /// E12 S18 part 4: the Speaker tuning controllers shared by Measure (capture) and Calibrate (apply).
    @StateObject private var tuningHolder = SpeakerTuningSessionHolder()
    @State private var setupRequest: SystemSetupRequest?
    /// E38 S25: bumped when the banner store changes so the banner re-reads it.
    @State private var bannerRevision = 0
    @State private var failsafeVerdict: ActiveSpeakerFailsafe.Verdict = .safe
    @ObservedObject private var defaultOutput = DefaultOutputMonitor.shared
    /// E30: the output whose full-level warning was dismissed, here or on the Dashboard.
    @AppStorage(PreferenceKeys.Application.softwareVolumeWarningDismissedUID,
        store: ProductProcessEnvironment.preferences)
    private var dismissedVolumeWarningUID = ""
    /// E12 S27: "Compare blind..." in the remote panel opens the Blind Listening page.
    @ObservedObject private var blindRequest = BlindListeningRequest.shared

    private var engine: AudioIOEngine { product.audioEngine }

    private var tuningSession: SpeakerTuningSession {
        tuningHolder.session(engine: engine, profiles: product.profiles, microphone: product.calibration)
    }

    private var selection: ProductionSection? { navigation.selection }

    private var sidebarSelection: Binding<ProductionSection?> {
        Binding(
            get: { navigation.selection },
            set: { newValue in
                if let newValue {
                    navigation.navigate(to: newValue)
                } else {
                    navigation.selection = nil
                }
            }
        )
    }

    /// E9 S9: launch warning when the macOS default output is a device that feeds drivers through the routing crossover.
    @ViewBuilder private var failsafeBanner: some View {
        // With `e12.dashboard-remote` on, the Dashboard's attention area carries this warning instead.
        let onStatusDashboard = FeatureFlags().isEnabled(.dashboardRemote) && selection == .dashboard
        if !onStatusDashboard, let text = failsafeText {
            Label(text, systemImage: "exclamationmark.shield.fill")
                .font(.callout)
                .foregroundStyle(.primary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.25))
        }
        // E30: the software volume's full-level warning. It can be dismissed and blocks nothing.
        if !onStatusDashboard, let uid = engine.softwareVolumeWarningUID, uid != dismissedVolumeWarningUID,
           let text = engine.softwareVolumeWarning {
            HStack(spacing: DesignSpacing.m.pt) {
                Label(text, systemImage: "exclamationmark.triangle.fill")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { dismissedVolumeWarningUID = uid } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
            .font(.callout)
            .padding(10)
            .background(Color.orange.opacity(0.25))
        }
    }

    /// E9 S9's crossover warning.
    private var failsafeText: String? { ActiveSpeakerFailsafe.message(failsafeVerdict, launch: true) }

    private func refreshFailsafe() {
        guard FeatureFlags().isEnabled(.outputProtection), let routing = product.profiles.crossoverToGuard else {
            failsafeVerdict = .safe
            return
        }
        failsafeVerdict = ActiveSpeakerFailsafe.verdict(
            routing, defaultOutputUID: defaultOutput.hasRead ? defaultOutput.defaultOutputUID : nil,
            devices: engine.outputDevices)
    }

    /// One minimum for every page. E38 S56: the Equalizer no longer widens the window for Independent and Mid/Side (the
    /// edit-channel picker left the mode row), so changing the mode never moves the pickers.
    private var minimumWindowWidth: CGFloat { 980 }

    /// The window subtitle carries the active output, the one piece of
    /// context every section shares.
    private var outputSubtitle: String {
        guard let output = engine.selectedOutputDevice else {
            return "No output selected"
        }
        return "\(output.name) · \(String(format: "%.1f", output.nominalSampleRate / 1_000)) kHz"
    }

    /// E14 S3: the Speakers-page upmixer row links here while `e14.upmixer` is on.
    private var openUpmixerAction: (@MainActor () -> Void)? {
        guard FeatureFlags().isEnabled(.upmixer) else { return nil }
        let navigation = navigation
        return { navigation.navigate(to: .upmixer) }
    }

    private var openSignalPathAction: (@MainActor () -> Void)? {
        guard FeatureFlags().isEnabled(.signalPath) else { return nil }
        let navigation = navigation
        return { navigation.navigate(to: .signalPath) }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: sidebarSelection) {
                Label(
                    ProductionSection.dashboard.title,
                    systemImage: ProductionSection.dashboard.systemImage
                )
                .tag(ProductionSection.dashboard)

                ForEach(ProductionSection.sidebarGroups(
                    selection: selection,
                    designLanguage: FeatureFlags().isEnabled(.designLanguage),
                    signalPath: FeatureFlags().isEnabled(.signalPath),
                    speaker3D: FeatureFlags().isEnabled(.speaker3D),
                    upmixer: FeatureFlags().isEnabled(.upmixer),
                    playbackAdaptation: FeatureFlags().isEnabled(.everyday)
                )) { group in
                    Section(group.title) {
                        ForEach(group.sections) { section in
                            Label(section.sidebarTitle(designLanguage: FeatureFlags().isEnabled(.designLanguage)), systemImage: section.systemImage)
                                .tag(section)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 232, max: 290)
        } detail: {
            detail(for: selection ?? .dashboard)
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        StoredCrossoverBanner(engine: engine, profiles: product.profiles)
                        SeparateDriversBanner(engine: engine, profiles: product.profiles, model: product.audioInputPath)
                        failsafeBanner
                        DriverDelayNoteBanner(model: product.audioInputPath)
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) { PageMessageBanner(host: pageMessages) }
                .navigationTitle((selection ?? .dashboard).sidebarTitle(designLanguage: FeatureFlags().isEnabled(.designLanguage)))
                .navigationSubtitle(outputSubtitle)
                .toolbar { toolbar }
        }
        .frame(minWidth: minimumWindowWidth, minHeight: 680)
        .environment(\.openSignalPath, openSignalPathAction)
        .environment(\.openUpmixer, openUpmixerAction)
        .outputHeadroomLinks(navigation)
        .environment(\.deviceOffsetStore, { [profiles = product.profiles] table in profiles.storeDeviceOffsets(table) })
        .environment(\.speaker3DCalibration, product.multichannelCalibration)
        .environment(\.audioInputPath, product.audioInputPath)
        .task {
            // E9 S8 (G28): a Core Audio listener keeps the default output current; the read runs off the main thread.
            defaultOutput.start()
            refreshFailsafe()
        }
        .onChange(of: defaultOutput.defaultOutputUID) { _, _ in refreshFailsafe() }
        .onChange(of: defaultOutput.hasRead) { _, _ in refreshFailsafe() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshFailsafe()
        }
        .onChange(of: engine.outputDevices) { _, _ in refreshFailsafe() }
        .onChange(of: engine.speakerRoutingConfiguration) { _, _ in refreshFailsafe() }
        .onChange(of: blindRequest.pending, initial: true) { _, pending in
            if pending { navigation.navigate(to: .blindListening) }
        }
        .onChange(of: navigation.selection) { _, new in
            // Programmatic selections of an old section land on its System tab.
            if let new, new.systemAreaDestination.section == .system, new != .system {
                navigation.navigate(to: new)
            }
        }
        .task { product.prepareForUse() }
        .onChange(of: navigation.requestedGuidedSetup, initial: true) { _, request in
            guard let request else { return }
            navigation.requestedGuidedSetup = nil
            guard FeatureFlags().isEnabled(.setupFlow), setupRequest == nil else { return }
            openSetup(request)
        }
        .task {
            // E4: shadow-mode adaptive Quiet Zone paths are always on; they never play.
            product.adaptiveQuietZone.setActive(true)
            product.feedForwardShadow.setActive(true)
        }
        .sheet(
            isPresented: Binding(
                get: { product.recovery.safeLaunchActive },
                set: { _ in }
            )
        ) {
            ProductSafeLaunchSheet(product: product)
                .interactiveDismissDisabled()
        }
        .designMessage("Processing Error", message: $commandError)
        .onChange(of: setupRequest?.id) { _, _ in bannerRevision += 1 }
        .sheet(item: $setupRequest) { request in
            ProductionSystemSetupFlowView(
                engine: engine,
                profiles: product.profiles,
                microphone: product.calibration,
                calibration: product.multichannelCalibration,
                advisor: product.roomTreatmentAdvisor,
                preset: request.preset,
                entry: request.entry,
                onExit: { exit in
                    switch exit {
                    case .listen: navigation.navigate(to: .dashboard)
                    case .fullSettings: navigation.navigate(to: .system)
                    case .roomAdvisor: navigation.navigate(to: .roomAdvisor)
                    }
                }
            )
        }
    }

    private func openSetup(_ preset: SystemSetupPreset, entry: SystemSetupEntry = .fresh) {
        setupRequest = SystemSetupRequest(preset: preset, entry: entry)
    }

    private var simpleSetupAction: (() -> Void)? {
        FeatureFlags().isEnabled(.setupFlow) ? { openSetup(.simple) } : nil
    }

    private var bannerStore: SystemSetupBannerStore { SystemSetupBannerStore() }

    /// E12 S3: the "Set up my system" card.
    private var setupEntryCard: AnyView {
        _ = bannerRevision
        let status = SystemCalibrationStatus.resolve(
            summary: product.profiles.selectedSystemProfile?.state.roomCorrectionCalibration,
            verifiedDesignID: product.profiles.selectedSystemProfile?.state.calibrationRecord?.verifiedDesignID)
        let availability = SystemSetupEntryPolicy.availability(
            outputName: engine.selectedOutputDevice?.name,
            outputUID: engine.selectedOutputDevice?.uid,
            state: product.profiles.selectedSystemProfile?.state,
            calibration: status,
            offersShortcuts: FeatureFlags().isEnabled(.setupFlow),
            bannerHidden: bannerStore.isHidden(systemID: product.profiles.selectedSystemProfileID))
        return AnyView(SystemSetupEntryCard(
            availability: availability,
            start: { openSetup(.full) },
            startSimple: simpleSetupAction,
            openHeadphones: { navigation.navigate(to: .headphones) },
            dismiss: {
                bannerStore.dismiss(systemID: product.profiles.selectedSystemProfileID)
                bannerRevision += 1
            },
            startEntry: { openSetup(.full, entry: $0) }))
    }

    @ViewBuilder
    private func detail(for section: ProductionSection) -> some View {
        if section.systemAreaDestination.section == .system {
            systemArea
        } else {
            sectionDetail(for: section)
        }
    }

    private var systemArea: some View {
        ProductionSystemAreaView(
            navigation: navigation,
            overview: AnyView(
                ProductionSystemOverviewView(
                    engine: engine, profiles: product.profiles, navigation: navigation,
                    entryCard: setupEntryCard, projects: product.roomCorrectionProjects)),
            speakers: AnyView(sectionDetail(for: .speakers)),
            room: AnyView(sectionDetail(for: .roomAdvisor)),
            measure: AnyView(measureSurface),
            alignment: AnyView(
                VStack(spacing: 0) {
                    if FeatureFlags().isEnabled(.systemPages) {
                        SpeakerDistancesLevelsTable(engine: engine, profiles: product.profiles)
                        ProductionMultichannelCalibrationWorkspace(
                            engine: engine, calibration: product.multichannelCalibration,
                            microphone: product.calibration, profiles: product.profiles,
                            mode: .designOnly, navigation: navigation,
                            tuning: tuningSession)
                    } else {
                        sectionDetail(for: .speakerCalibration)
                    }
                }),
            correction: AnyView(
                FeatureFlags().isEnabled(.systemPages)
                    ? AnyView(
                        ProductionRoomCorrectionWorkspace(
                            engine: engine, calibration: product.calibration,
                            projects: product.roomCorrectionProjects, profiles: product.profiles,
                            mode: .designOnly, navigation: navigation))
                    : AnyView(sectionDetail(for: .roomCorrection))),
            outputRouting: AnyView(ProductionOutputRoutingHost(engine: engine, profiles: product.profiles, navigation: navigation))
        )
    }

    /// E12 S18: with the System pages on, the Measure tab is the one place to capture (speaker lab, listening
    /// positions, speaker campaign). With them off it is the speaker lab alone.
    @ViewBuilder
    private var measureSurface: some View {
        if FeatureFlags().isEnabled(.systemPages) {
            ProductionMeasureSurfaceView(
                navigation: navigation,
                speakerLab: AnyView(sectionDetail(for: .measurementLab)),
                positions: AnyView(
                    ProductionRoomCorrectionWorkspace(
                        engine: engine, calibration: product.calibration,
                        projects: product.roomCorrectionProjects, profiles: product.profiles,
                        mode: .captureOnly)),
                campaign: AnyView(
                    ProductionMultichannelCalibrationWorkspace(
                        engine: engine, calibration: product.multichannelCalibration,
                        microphone: product.calibration, profiles: product.profiles,
                        mode: .captureOnly)),
                speakerTuning: AnyView(
                    ProductionMultichannelCalibrationWorkspace(
                        engine: engine, calibration: product.multichannelCalibration,
                        microphone: product.calibration, profiles: product.profiles,
                        mode: .tuningCapture, tuning: tuningSession)))
        } else {
            sectionDetail(for: .measurementLab)
        }
    }

    @ViewBuilder
    private func sectionDetail(for section: ProductionSection) -> some View {
        switch section {
        case .system:
            systemArea
        case .dashboard:
            Group {
                if FeatureFlags().isEnabled(.dashboardRemote) {
                    ProductionStatusDashboardView(
                        engine: engine, profiles: product.profiles, navigation: navigation,
                        failsafeMessage: failsafeText,
                        resume: product.resume,
                        inputPath: product.audioInputPath,
                        acoustics: AcousticsStatusSource(
                            ambient: product.ambientCompensation, quietZone: product.activeQuietZone,
                            microphone: product.calibration, mimoTreatment: product.mimoTreatment),
                        overload: product.overloadStepDown,
                        processingOff: product.processingOffSilence,
                        entryCard: setupEntryCard)
                } else {
                    ProductionDashboardView(
                        engine: engine, entryCard: setupEntryCard, processingOff: product.processingOffSilence,
                        profiles: product.profiles)
                }
            }
        case .equalizer:
            ProductionEqualizerView(
                engine: engine, autoPreamp: product.profiles.autoPreamp, reference: product.reference,
                comparison: product.profiles.eqComparison, audition: product.profiles.eqAudition,
                programAnalyser: product.profiles.eqProgramAnalyser,
                referenceProjects: product.roomCorrectionProjects
            )
        case .dynamics:
            ProductionDynamicsPage(
                engine: engine, reference: product.reference, profiles: product.profiles,
                openEqualizer: { navigation.navigate(to: .equalizer) }, navigation: navigation)
        case .playbackAdaptation:
            ProductionPlaybackAdaptationView(
                engine: engine, ambient: product.ambientCompensation, quietZone: product.activeQuietZone,
                microphone: product.calibration, projects: product.roomCorrectionProjects)
        case .upmixer:
            ProductionUpmixerView(engine: engine, profiles: product.profiles)
        case .meters:
            ProductionMetersView(
                engine: engine,
                assistant: product.headroomAssistant,
                startPlayback: { try await product.startProcessing() },
                requestedPage: navigation.requestedMetersPage,
                onPageRequestTaken: { navigation.requestedMetersPage = nil },
                overload: product.overloadStepDown
            )
        case .signalPath:
            ProductionSignalPathView(engine: engine, snapshots: product.snapshots)
        case .speaker3D:
            ProductionSpeaker3DView(engine: engine, profiles: product.profiles)
        case .speakers:
            ProductionSpeakersView(
                engine: engine, profiles: product.profiles,
                setupActions: SystemSetupLaunchActions(startSimple: simpleSetupAction, startFull: { openSetup(.full) }))
        case .headphones:
            ProductionHeadphoneWorkspace(
                engine: engine, profiles: product.profiles, calibration: product.multichannelCalibration)
        case .speakerCalibration:
            ProductionMultichannelCalibrationWorkspace(
                engine: engine,
                calibration: product.multichannelCalibration,
                microphone: product.calibration,
                profiles: product.profiles
            )
        case .measurementLab:
            ProductionSpeakerMeasurementLabWorkspace(
                engine: engine,
                microphone: product.calibration,
                profiles: product.profiles,
                roomCorrectionProjects: product.roomCorrectionProjects,
                multichannelCalibration: product.multichannelCalibration
            )
        case .roomCorrection:
            ProductionRoomCorrectionWorkspace(
                engine: engine,
                calibration: product.calibration,
                projects: product.roomCorrectionProjects,
                profiles: product.profiles
            )
        case .activeAcoustics:
            ProductionActiveAcousticsWorkspace(
                engine: engine,
                ambient: product.ambientCompensation,
                quietZone: product.activeQuietZone,
                adaptiveQuietZone: product.adaptiveQuietZone,
                feedForwardSurvey: product.feedForwardSurvey,
                feedForwardShadow: product.feedForwardShadow,
                feedForwardArming: product.feedForwardArming,
                mimoTreatment: product.mimoTreatment,
                microphone: product.calibration,
                projects: product.roomCorrectionProjects,
                openPlaybackAdaptation: FeatureFlags().isEnabled(.everyday)
                    ? { navigation.navigate(to: .playbackAdaptation) } : nil
            )
        case .roomAdvisor:
            ProductionRoomTreatmentAdvisorWorkspace(
                advisor: product.roomTreatmentAdvisor,
                profiles: product.profiles
            )
        case .blindListening:
            ProductionBlindListeningWorkspace(
                engine: engine, profiles: product.profiles, rack: ProductRackComparing(product: product))
        case .acousticResearch:
            ProductionOptionalAudioResearchWorkspace(engine: engine)
        case .hardwareAcceptance:
            ProductionHardwareAcceptanceWorkspace(
                engine: engine,
                profiles: product.profiles,
                acceptance: product.hardwareAcceptance,
                quietZone: product.activeQuietZone
            )
        case .plugins:
            ProductionPluginWorkspace(product: product)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if !(selection == .roomAdvisor || (selection == .system && navigation.systemTab == .room)) {
                ProductionProfileToolbar(product: product, messageHost: pageMessages)

                #if DEBUG
                Button {
                    openWindow(id: "engineering-validation")
                } label: {
                    Label("Engineering Validation", systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(.glass)
                .help("Open the retained engineering validation tools")
                #endif
            }
        }

        if !(selection == .roomAdvisor || (selection == .system && navigation.systemTab == .room)) {
            // A readout, not a control: no glass, so it reads as status text.
            ToolbarItem(placement: .primaryAction) {
                ProductionProcessingStatusReadout(
                    status: ProductionProcessingStatus(
                        lifecycleState: engine.lifecycleState,
                        bypassed: engine.playbackControlConfiguration.globalBypassed
                    )
                )
            }
            .sharedBackgroundVisibility(.hidden)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if !(selection == .roomAdvisor || (selection == .system && navigation.systemTab == .room)) {
                // Bypass keeps the tap running and passes audio unprocessed;
                // the Processing switch beside it tears the tap down.
                Button {
                    // E38 S24 (G90): leaving Bypass designs the EQ FIR off the main actor.
                    Task { @MainActor in
                        do {
                            try await engine.toggleGlobalDSPBypassOffMain()
                            commandError = nil
                        } catch {
                            commandError = error.localizedDescription
                        }
                    }
                } label: {
                    Label(
                        engine.playbackControlConfiguration.globalBypassed
                            ? "Bypassed" : "Bypass",
                        // The signal routed around the processing: the usual
                        // picture of a bypass. Tinted orange while engaged.
                        systemImage: "arrow.trianglehead.branch"
                    )
                }
                .buttonStyle(.glass)
                .tint(engine.playbackControlConfiguration.globalBypassed ? .orange : nil)
                .help(
                    engine.playbackControlConfiguration.globalBypassed
                        ? "DSP is bypassed: audio plays unprocessed. Click to process again."
                        : "Bypass all DSP: audio keeps playing, unprocessed"
                )
                .disabled(engine.lifecycleState != .running)

                // A switch, not a button: processing is a standing on/off
                // state, and play/stop or power icons read as transport or
                // app power. Bypass beside it only applies while running.
                // A waveform glyph stands in for the visible label; the
                // toggle keeps "Processing" for VoiceOver and the tooltip.
                // Fixed sizes stop the toolbar stretching the switch.
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .foregroundStyle(engine.lifecycleState == .running ? .primary : .secondary)
                        .accessibilityHidden(true)
                    Toggle("Processing", isOn: Binding(
                        get: { engine.lifecycleState == .running },
                        set: { on in
                            Task { @MainActor in
                                await Task.yield()
                                if !on {
                                    guard engine.lifecycleState == .running else { return }
                                    engine.switchProcessingOff()  // E38 I6: the user's Stop
                                    commandError = nil
                                    return
                                }
                                if engine.lifecycleState == .failed {
                                    engine.stop()
                                }
                                guard engine.lifecycleState == .idle else {
                                    return
                                }
                                do {
                                    try await product.startProcessing()
                                    commandError = nil
                                } catch {
                                    commandError =
                                        error.localizedDescription
                                }
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .fixedSize()
                    .tint(.green)
                }
                .fixedSize()
                .padding(.horizontal, 10)
                .help(
                    engine.lifecycleState == .running
                        ? "Processing is on. Switch off to stop processing."
                        : "Processing is off. Switch on to start processing."
                )
                .disabled(
                    product.recovery.safeLaunchActive
                        || (
                            engine.lifecycleState != .idle
                                && engine.lifecycleState != .running
                                && engine.lifecycleState != .failed
                        )
                )
            }
        }

        if MenuBarRemoteModel.showsToolbarButton(
            flagOn: FeatureFlags().isEnabled(.dashboardRemote), trayInserted: trayInserted)
        {
            ToolbarItem(placement: .primaryAction) {
                ProductionRemoteToolbarButton(product: product)
            }
        }

        ToolbarSpacer(.flexible)

        // No button style: the toolbar draws the two as one shared glass
        // capsule, help attached to Settings, rather than two buttons.
        ToolbarItemGroup(placement: .primaryAction) {
            ProductionReferenceHelpButton(
                navigator: product.reference,
                articleID: ProductionUserGuideCatalog.articleID(for: selection ?? .dashboard),
                label: "Open \((selection ?? .dashboard).sidebarTitle(designLanguage: FeatureFlags().isEnabled(.designLanguage))) in the User Guide"
            )

            SettingsLink {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Open Settings")
        }
    }
}



private struct ProductionProcessingStatusReadout: View {
    let status: ProductionProcessingStatus

    private var color: Color {
        switch status.tone {
        case .active: return .green
        case .bypassed: return .orange
        case .stopped: return .secondary
        case .transitioning: return .yellow
        case .failed: return .red
        }
    }

    var body: some View {
        Label(status.title, systemImage: status.systemImage)
            .labelStyle(.titleAndIcon)
            .font(DesignType.label.font.weight(.semibold))
            .foregroundStyle(color)
            .fixedSize()
            .padding(.horizontal, 4)
            .help(status.help)
            .accessibilityLabel("Processing \(status.title)")
    }
}

private struct ProductSafeLaunchSheet: View {
    @ObservedObject var product: ProductController
    @State private var actionError: String?

    private var version: String {
        Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "—"
    }

    private var build: String {
        Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lifepreserver.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Safe Launch")
                        .font(.title2.bold())
                    Text(
                        "Notch Sixty detected recovery evidence. Audio processing remains stopped until you choose how to continue."
                    )
                    .foregroundStyle(.secondary)
                    if product.audioEngine.recovery.mutesWaitForSafeLaunch {
                        Text("Notch Sixty closed while it had your speakers muted for a setup change. They stay muted until you choose.")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                ForEach(
                    product.recovery.safeLaunchReasons,
                    id: \.self
                ) { reason in
                    VStack(alignment: .leading, spacing: 3) {
                        Label(
                            reason.title,
                            systemImage:
                                "exclamationmark.triangle.fill"
                        )
                        .font(.headline)
                        Text(reason.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Button {
                    answerSafeLaunch(.openNormally)
                } label: {
                    Label(
                        "Open Normally",
                        systemImage: "arrow.right.circle.fill"
                    )
                }
                .buttonStyle(.glassProminent)

                Button {
                    answerSafeLaunch(.bypassPlugIns)
                } label: {
                    Label(
                        "Open with Plug-ins Bypassed This Launch",
                        systemImage: "puzzlepiece.extension.fill"
                    )
                }
                .buttonStyle(.glass)

                Button {
                    answerSafeLaunch(.restoreLastKnownGood)
                } label: {
                    Label(
                        "Restore Last Known Good",
                        systemImage: "clock.arrow.circlepath"
                    )
                }
                .buttonStyle(.glass)
                .disabled(
                    !product.recovery.lastKnownGoodAvailable
                )

                Button {
                    let report = product.diagnosticsReport(
                        version: version,
                        build: build
                    )
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        report,
                        forType: .string
                    )
                } label: {
                    Label(
                        "Copy Diagnostics",
                        systemImage: "doc.on.doc"
                    )
                }
                .buttonStyle(.glass)

                if FeatureFlags().isEnabled(.noiseSurvey) {
                    Button {
                        let report = product.measurementReport(version: version, build: build)
                        if let data = try? report.jsonData(), let text = String(data: data, encoding: .utf8) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                    } label: {
                        Label("Export Measurement Report", systemImage: "waveform.badge.magnifyingglass")
                    }
                    .buttonStyle(.glass)
                }
            }

            Text(
                "Plug-in bypass is temporary and does not edit the saved rack. Restore Last Known Good changes saved product profiles only after an explicit choice and never grants hardware-acceptance or release authority."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if let actionError {
                Label(
                    actionError,
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.callout)
                .foregroundStyle(.red)
                .selectableText(actionError)
            }
        }
        .padding(24)
        .frame(width: 620)
    }

    private func answerSafeLaunch(_ answer: SafeLaunchAnswer) {
        product.answerSafeLaunch(answer) { result in
            perform { try result.get() }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }
}

struct StereoSignatureVUMeterPanel: View {
    var engine: AudioIOEngine
    @AppStorage(PreferenceKeys.vuMetersEnabled,
        store: ProductProcessEnvironment.preferences)
    private var vuMetersEnabled = true
    @State private var leftVU = ProductionVUScale.minimumVU
    @State private var rightVU = ProductionVUScale.minimumVU
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if FeatureFlags().isEnabled(.vuFaceplate) {
            VUFaceplatePanel(engine: engine)
        } else {
            legacyBody
        }
    }

    /// The panel before E38 I12 (flag `e38.vu-faceplate` off), kept until the flag-cleanup phase.
    @ViewBuilder private var legacyBody: some View {
        // The meter switch and calibration note sit on the housing's lower
        // corners, either side of the branding, like a faceplate's legends.
        let palette = StereoSignatureVUPalette(darkAppearance: colorScheme == .dark)
        StereoSignatureVUMeter(leftVU: leftVU, rightVU: rightVU)
            // The housing keeps a 3.64:1 shape; the width cap is 210 pt of height, so the labels stay on the housing.
            .frame(maxWidth: 764)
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
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: DesignSpacing.s.pt) {
                    Text("METERS")
                        .font(DesignType.caption.font.weight(.semibold))
                        .tracking(1.2)
                        .foregroundStyle(palette.branding.opacity(0.75))
                    Toggle("VU Meters", isOn: $vuMetersEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .padding(.trailing, 28)
                .padding(.bottom, 20)
                .help("Turn the output VU meters on or off")
            }
            .frame(maxWidth: .infinity)
            .task(id: "\(engine.lifecycleState.rawValue)|\(vuMetersEnabled)") { await runMeterLoop() }
    }

    @MainActor
    private func runMeterLoop() async {
        guard engine.lifecycleState == .running, vuMetersEnabled else {
            resetMeters()
            return
        }

        let demandToken = ProductionOutputVUMeterDemand.acquire()
        defer {
            ProductionOutputVUMeterDemand.release(demandToken)
            resetMeters()
        }

        // E28 S1: the shared hub is the only reader of the read-and-reset meters, so this
        // loop and the Meters page see the same maxima. Idle while the window is hidden.
        let hub = ProductionMeterHub.shared(for: engine)
        let token = hub.subscribe(hertz: 20)
        defer { hub.unsubscribe(token) }
        while !Task.isCancelled && engine.lifecycleState == .running && vuMetersEnabled {
            let readings = hub.take(token)
            if hub.isWindowVisible, let left = readings["output.L"], let right = readings["output.R"] {
                leftVU = ProductionVUScale.smoothed(
                    current: leftVU,
                    target: ProductionVUScale.vu(fromLinearRMS: left.rmsLinear)
                )
                rightVU = ProductionVUScale.smoothed(
                    current: rightVU,
                    target: ProductionVUScale.vu(fromLinearRMS: right.rmsLinear)
                )
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func resetMeters() {
        leftVU = ProductionVUScale.minimumVU
        rightVU = ProductionVUScale.minimumVU
    }
}

// Colours sampled from the shipped app icons (Assets.xcassets/DockIconLight and DockIconDark, @2x PNG): body and
// face by pixel average, ticks, needle, hot scale and engraving by the median of the strongest pixels on that
// element. Dark mode is an espresso body with a cream face and black scale, light mode an ivory body with a black
// face and cream scale; both have the body curving down into each window (no gold rim; owner, 12 Dec 2026), a glass lens with a
// top glare and an orange needle whose pivot sits below the window. The comment beside each value is the sampled
// icon hex. Pure SwiftUI presentation: no meter DSP, calibration, kinetics, scale geometry or audio changes.
/// A faceplate colour sampled from the icons, drawn the way the Dock draws the untagged icon PNGs: device RGB, with no
/// colour matching. In sRGB the same numbers come out lighter than the Dock icon on displays whose profile lifts darks
/// (owner, 12 Dec 2026); in device RGB the plate and the icon always match.
func iconColor(red: Double, green: Double, blue: Double) -> Color {
    Color(nsColor: NSColor(deviceRed: red, green: green, blue: blue, alpha: 1))
}

struct StereoSignatureVUPalette {
    let housing: [Color]
    let housingRim: Color
    let face: [Color]
    let faceVignette: Color
    let scale: Color
    let hotScale: Color
    let legend: Color
    let branding: Color
    /// The NOTCH SIXTY logo: the opposite mode's body colour, as on the icons (espresso on the champagne plate, champagne on the espresso one).
    let logo: Color
    let brandingHighlight: Color
    let glassGlare: Double
    let needle: Color

    init(darkAppearance: Bool) {
        if darkAppearance {
            housing = [
                iconColor(red: 0.229, green: 0.159, blue: 0.121), // #3B281F body at 15% height
                iconColor(red: 0.221, green: 0.151, blue: 0.112), // #38271D body at 57% height
                iconColor(red: 0.175, green: 0.115, blue: 0.083), // #2D1D15 body at 88% height
            ]
            housingRim = iconColor(red: 0.879, green: 0.842, blue: 0.824) // #E0D7D2 polished top edge
            face = [
                iconColor(red: 0.991, green: 0.958, blue: 0.876), // #FDF4DF face centre
                iconColor(red: 0.946, green: 0.873, blue: 0.777), // #F1DFC6 face bottom edge
            ]
            faceVignette = iconColor(red: 0.874, green: 0.820, blue: 0.753) // #DFD1C0 face corner
            scale = iconColor(red: 0.000, green: 0.000, blue: 0.000) // #000000 ticks and numerals
            hotScale = iconColor(red: 0.784, green: 0.008, blue: 0.006) // #C80201 red ticks
            legend = scale
            branding = iconColor(red: 0.992, green: 0.953, blue: 0.890) // #FDF3E3 engraving
            logo = iconColor(red: 0.904, green: 0.877, blue: 0.836) // #E7E0D5 champagne, the light icon's body
            brandingHighlight = .black.opacity(0.55)
            glassGlare = 0.55
        } else {
            housing = [
                iconColor(red: 0.907, green: 0.879, blue: 0.837), // #E7E0D5 body at 15% height
                iconColor(red: 0.904, green: 0.877, blue: 0.836), // #E7E0D5 body at 57% height
                iconColor(red: 0.868, green: 0.840, blue: 0.796), // #DDD6CB body at 88% height
            ]
            housingRim = iconColor(red: 0.997, green: 0.988, blue: 0.957) // #FEFCF4 polished top edge
            face = [
                iconColor(red: 0.096, green: 0.097, blue: 0.095), // #191918 face centre
                iconColor(red: 0.090, green: 0.081, blue: 0.068), // #171511 face bottom edge
            ]
            faceVignette = iconColor(red: 0.092, green: 0.077, blue: 0.058) // #17140F face left edge
            scale = iconColor(red: 0.997, green: 0.974, blue: 0.909) // #FEF8E8 ticks and numerals
            hotScale = iconColor(red: 0.986, green: 0.010, blue: 0.022) // #FB0306 red ticks
            legend = scale
            branding = iconColor(red: 0.216, green: 0.094, blue: 0.016) // #371804 engraving
            logo = iconColor(red: 0.221, green: 0.151, blue: 0.112) // #38271D espresso, the dark icon's body
            brandingHighlight = .white.opacity(0.85)
            glassGlare = 0.26
        }
        needle = iconColor(red: 0.992, green: 0.420, blue: 0.006) // #FD6B02 needle, both icons
    }
}

/// Window geometry for one meter. `unit` sizes the window, ticks and labels;
/// the needle radius is 1.55 units, so the flat arc spans the same width and
/// arc length as a compact meter. The window ends far above the pivot, which
/// stays hidden like the icon's needle.
private struct StereoSignatureVUWindow {
    static let radiusInUnits: CGFloat = 1.55
    static let widthInUnits: CGFloat = 1.64
    static let heightInUnits: CGFloat = 0.55
    /// Window top above the scale arc's crown.
    static let headroomInUnits: CGFloat = 0.095

    let center: CGPoint
    let unit: CGFloat
    var radius: CGFloat { unit * Self.radiusInUnits }
    var scaleRadius: CGFloat { radius * 0.985 }
    var rect: CGRect {
        let width = unit * Self.widthInUnits
        let top = center.y - scaleRadius - unit * Self.headroomInUnits
        return CGRect(x: center.x - width / 2, y: top, width: width, height: unit * Self.heightInUnits)
    }
    var cornerRadius: CGFloat { rect.height * 0.16 }
}

/// The cream (or espresso) housing with its polished rim, shared by the meter and the faceplate.
struct StereoSignatureVUHousing: View {
    let palette: StereoSignatureVUPalette
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
        shape
            .fill(LinearGradient(colors: palette.housing, startPoint: .top, endPoint: .bottom))
            .overlay {
                // Polished top rim, as on the icon body.
                shape.stroke(
                    LinearGradient(
                        colors: [
                            palette.housingRim.opacity(0.85),
                            palette.housingRim.opacity(0.10),
                            .clear,
                            .black.opacity(0.25),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.6
                )
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.22), radius: 14, y: 6)
    }
}

struct StereoSignatureVUMeter: View {
    let leftVU: Double
    let rightVU: Double
    /// E38 I12: the faceplate draws one housing round the meters and wings, so it asks the meter not to draw its own.
    var drawsHousing = true
    /// E38 I12: over-range lamp brightness (0...1) for the left and right windows; empty draws no lamps.
    var overLamps: [Double] = []
    /// E38 I12: the faceplate brand mark (Futura, wide tracking); false keeps the original mark.
    var faceplateBrand = false
    /// E38 I12: the faceplate's own Light/Dark switch; nil follows the app appearance.
    var faceplateDark: Bool? = nil
    @Environment(\.colorScheme) private var colorScheme

    /// The mode the meter draws in: the faceplate switch when set, otherwise the app appearance.
    static func drawsDark(faceplateDark: Bool?, appDark: Bool) -> Bool { faceplateDark ?? appDark }
    private var dark: Bool { Self.drawsDark(faceplateDark: faceplateDark, appDark: colorScheme == .dark) }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            // Two icon-style windows side by side; the housing is 1.10 units
            // tall: window from 0.15 to 0.70, branding centred at 0.92.
            let unit = min(height / 1.10, width * 0.25)
            let windowTop = unit * 0.15
            let pivotY = windowTop + unit * StereoSignatureVUWindow.headroomInUnits
                + unit * StereoSignatureVUWindow.radiusInUnits * 0.985
            let leftCenter = CGPoint(x: width * VUFaceplateLayout.leftMeterCentre, y: pivotY)
            let rightCenter = CGPoint(x: width * VUFaceplateLayout.rightMeterCentre, y: pivotY)
            let palette = StereoSignatureVUPalette(darkAppearance: dark)
            let windows = [
                StereoSignatureVUWindow(center: leftCenter, unit: unit),
                StereoSignatureVUWindow(center: rightCenter, unit: unit),
            ]

            ZStack {
                if drawsHousing { StereoSignatureVUHousing(palette: palette) }

                ForEach(0..<2, id: \.self) { index in
                    meterWindow(
                        windows[index],
                        vu: index == 0 ? leftVU : rightVU,
                        legend: index == 0 ? "LEFT" : "RIGHT",
                        palette: palette,
                        size: proxy.size
                    )
                }

                if overLamps.count == 2 {
                    ForEach(0..<2, id: \.self) { index in
                        let rect = windows[index].rect
                        VStack(spacing: 1) {
                            VULamp(brightness: overLamps[index], color: .red, diameter: 8)
                            Text("OVER").font(.system(size: 5.5, weight: .bold, design: .rounded))
                                .foregroundStyle(palette.legend.opacity(0.8))
                        }
                        .position(x: rect.maxX - 18, y: rect.minY + 17)
                        .help(VUFaceplateText.overLampTooltip)
                    }
                }

                if faceplateBrand {
                    let size = max(13, height * 0.085)
                    Text("NOTCH SIXTY")
                        .font(VUFaceplateText.brandFont(size: size))
                        .tracking(VUFaceplateText.brandTracking(size: size))
                        .foregroundStyle(palette.logo)
                        .shadow(color: palette.brandingHighlight, radius: 0, y: dark ? -0.8 : 0.9)
                        .position(x: width * 0.50, y: height * 0.836)
                    // The reference legend sits just under the left meter window, starting at its left edge, so it reads as
                    // that meter's caption (owner, 12 Dec 2026).
                    let leftWindow = windows[0].rect
                    Text(VUFaceplateText.legend)
                        .font(DesignType.caption.font.weight(.semibold).monospacedDigit())
                        .tracking(1.2)
                        .foregroundStyle(palette.branding.opacity(0.75))
                        .fixedSize()
                        .frame(width: leftWindow.width, alignment: .leading)
                        .position(x: leftWindow.midX, y: leftWindow.maxY + 14)
                        .accessibilityLabel("Output meters, 0 VU equals −18 dBFS")
                } else {
                    Text("NOTCH SIXTY")
                        .font(.system(size: max(13, height * 0.085), weight: .regular, design: .default))
                        .tracking(max(4, height * 0.032))
                        .foregroundStyle(palette.logo)
                        .shadow(color: palette.brandingHighlight, radius: 0, y: dark ? -0.8 : 0.9)
                        .position(x: width * 0.50, y: height * 0.836)
                }
            }
        }
        .aspectRatio(4 / 1.10, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stereo output VU meter")
        .accessibilityValue("Left \(leftVU, specifier: "%.1f") VU, right \(rightVU, specifier: "%.1f") VU")
    }

    @ViewBuilder
    private func meterWindow(
        _ window: StereoSignatureVUWindow,
        vu: Double,
        legend: String,
        palette: StereoSignatureVUPalette,
        size: CGSize
    ) -> some View {
        let rect = window.rect
        let corner = window.cornerRadius
        let windowShape = RoundedRectangle(cornerRadius: corner, style: .continuous)

        ZStack {
            // Face, scale and needle share one clip: the needle runs off the
            // window's lower edge and its pivot is never visible.
            ZStack {
                windowShape
                    .fill(LinearGradient(colors: palette.face, startPoint: .top, endPoint: .bottom))
                    .overlay {
                        windowShape.fill(
                            RadialGradient(
                                colors: [.clear, palette.faceVignette.opacity(0.28)],
                                center: .center,
                                startRadius: rect.height * 0.35,
                                endRadius: rect.width * 0.62
                            )
                        )
                    }
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)

                StereoSignatureVUScaleFace(
                    center: window.center,
                    scaleRadius: window.scaleRadius,
                    unit: window.unit,
                    darkAppearance: dark
                )
                .equatable()

                Text(legend)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(2.1)
                    .foregroundStyle(palette.legend.opacity(0.75))
                    .position(x: window.center.x, y: window.center.y - window.scaleRadius + window.unit * 0.37)

                Canvas { context, _ in
                    drawNeedle(context: &context, center: window.center, radius: window.scaleRadius, vu: vu, color: palette.needle)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(windowShape.path(in: rect))

            // Glass lens: top glare band, soft edge shading and a fine
            // specular line, drawn explicitly so it matches the icon.
            windowShape
                .fill(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(palette.glassGlare), location: 0),
                            .init(color: .white.opacity(palette.glassGlare * 0.35), location: 0.22),
                            .init(color: .white.opacity(0.0), location: 0.46),
                            .init(color: .clear, location: 0.80),
                            .init(color: .black.opacity(0.10), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay {
                    windowShape
                        .stroke(.black.opacity(0.45), lineWidth: 5)
                        .blur(radius: 4)
                        .clipShape(windowShape)
                }
                .overlay {
                    // Curved reflection across the upper lens, as on the icon.
                    Ellipse()
                        .fill(
                            LinearGradient(
                                colors: [
                                    .white.opacity(palette.glassGlare * 0.9),
                                    .white.opacity(palette.glassGlare * 0.25),
                                    .clear,
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: rect.width * 1.5, height: rect.height * 1.1)
                        .offset(y: -rect.height * 0.62)
                        .blendMode(.screen)
                }
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(.white.opacity(0.30))
                        .frame(width: rect.width * 0.70, height: 1.0)
                        .blur(radius: 0.8)
                        .padding(.top, rect.height * 0.05)
                }
                .frame(width: rect.width, height: rect.height)
                .clipShape(windowShape)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)

            // The body curves down into the window, as on the icon's housing (no gold rim; owner, 12 Dec 2026): the
            // upper lip is in shade and the lower lip catches the light, with a dark seat where the curve meets the glass.
            ZStack {
                windowShape
                    .inset(by: -3.5)
                    .stroke(
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(dark ? 0.70 : 0.38), location: 0),
                                .init(color: .black.opacity(dark ? 0.30 : 0.12), location: 0.45),
                                .init(color: .white.opacity(dark ? 0.06 : 0.30), location: 0.75),
                                .init(color: .white.opacity(dark ? 0.22 : 0.95), location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 7
                    )
                    .blur(radius: 1.6)
                windowShape
                    .inset(by: -5.5)
                    .stroke(.black.opacity(dark ? 0.35 : 0.12), lineWidth: 1)
                    .blur(radius: 0.8)
                windowShape
                    .stroke(.black.opacity(dark ? 0.85 : 0.60), lineWidth: 1.4)
                // Shade the top of the glass where the lip overhangs it.
                windowShape
                    .stroke(
                        LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.35)),
                        lineWidth: 8
                    )
                    .blur(radius: 3)
                    .clipShape(windowShape)
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
        }
    }

    private func drawNeedle(
        context: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        vu: Double,
        color: Color
    ) {
        let angle = ProductionVUScale.angle(forVU: vu)
        var path = Path()
        // Drawn from the hidden pivot; the window clip shows only the upper
        // segment, emerging from the lower edge like the icon's needle.
        path.move(to: center)
        path.addLine(to: ProductionVUScale.point(center: center, radius: radius, angle: angle))
        context.stroke(path, with: .color(.black.opacity(0.18)), style: StrokeStyle(lineWidth: 3.6, lineCap: .round))
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
    }
}

private struct StereoSignatureVUScaleFace: View, Equatable {
    let center: CGPoint
    let scaleRadius: CGFloat
    /// Tick and label insets are in window units, not radius fractions, so
    /// they keep their size on the long-needle arc.
    let unit: CGFloat
    let darkAppearance: Bool

    var body: some View {
        Canvas { context, _ in
            drawScale(context: &context, center: center)
        }
    }

    private func drawScale(context: inout GraphicsContext, center: CGPoint) {
        let palette = StereoSignatureVUPalette(darkAppearance: darkAppearance)
        let ticks: [Double] = [-40, -35, -30, -25, -20, -15, -10, -7, -5, -4, -3, -2, -1, 0, 1, 2, 3]
        // Standard VU face labelling (ANSI C16.5 / classic Weston-Sifam):
        // every dB across the -3...+3 working range, and -15 between -20 and
        // -10 so label spacing stays roughly even (about 9-12% of the sweep)
        // across the compressed quiet end.
        let labels: Set<Double> = [-40, -30, -20, -15, -10, -7, -5, -3, -2, -1, 0, 1, 2, 3]

        var arc = Path()
        arc.addArc(
            center: center,
            radius: scaleRadius,
            startAngle: .degrees(ProductionVUScale.startAngleDegrees),
            endAngle: .degrees(ProductionVUScale.endAngleDegrees),
            clockwise: false
        )
        context.stroke(arc, with: .color(palette.scale.opacity(0.75)), lineWidth: 1.25)

        var hotArc = Path()
        hotArc.addArc(
            center: center,
            radius: scaleRadius,
            startAngle: .degrees(ProductionVUScale.angle(forVU: 0)),
            endAngle: .degrees(ProductionVUScale.endAngleDegrees),
            clockwise: false
        )
        context.stroke(
            hotArc,
            with: .color(palette.hotScale.opacity(0.90)),
            lineWidth: 2.0
        )

        for value in ticks {
            let angle = ProductionVUScale.angle(forVU: value)
            let major = labels.contains(value)
            let inner = ProductionVUScale.point(
                center: center,
                radius: scaleRadius - unit * (major ? 0.09 : 0.06),
                angle: angle
            )
            let outer = ProductionVUScale.point(center: center, radius: scaleRadius, angle: angle)
            var path = Path()
            path.move(to: inner)
            path.addLine(to: outer)
            context.stroke(
                path,
                with: .color(value > 0 ? palette.hotScale.opacity(0.94) : palette.scale.opacity(0.85)),
                lineWidth: major ? 1.7 : 0.8
            )

            if major {
                let point = ProductionVUScale.point(center: center, radius: scaleRadius - unit * 0.17, angle: angle)
                let label = value > 0 ? "+\(Int(value))" : "\(Int(value))"
                context.draw(
                    Text(label)
                        .font(.system(size: 10, weight: value == 0 ? .bold : .semibold, design: .rounded))
                        .foregroundStyle(value > 0 ? palette.hotScale : palette.scale),
                    at: point
                )
            }
        }

        context.draw(
            Text("VU")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(1.4)
                .foregroundStyle(palette.legend.opacity(0.82)),
            at: CGPoint(x: center.x, y: center.y - scaleRadius + unit * 0.265)
        )
    }
}

/// Inline banner for an engine rejection of a direct control edit (for
/// example a change that requires stopping multichannel processing). Controls
/// bound to the engine snap back on failure; this explains why.
struct ProductionActionErrorBanner: View {
    @Binding var message: String?

    var body: some View {
        if let message {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .selectableText(message)
                Spacer(minLength: 8)
                Button {
                    self.message = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
            }
            .font(.callout)
            .padding(10)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// Console-style dB marks under the software-volume fader. On the loudness
/// taper the slider position is the level, so each mark sits at its level;
/// on the dB-linear fader the marks are evenly spaced.
struct MasterVolumeFaderScale: View {
    var decibelLinear = false
    /// Approximate distance from the slider's ends to its knob centre at the
    /// stops, so marks line up with the knob.
    private let trackInset: CGFloat = 10

    /// The scale follows the volume step mode, like the readout: dB marks
    /// evenly spaced on the dB-linear fader, percent marks otherwise.
    private var marks: [(label: String, position: Double)] {
        MasterVolumeFaderMapping(decibelLinear: decibelLinear, softwareControl: true).scaleMarks()
    }

    var body: some View {
        GeometryReader { proxy in
            let track = max(proxy.size.width - 2 * trackInset, 0)
            ForEach(marks, id: \.label) { mark in
                VStack(spacing: 1) {
                    Rectangle().frame(width: 1, height: 4)
                    Text(mark.label).font(DesignType.caption.font).monospacedDigit()
                }
                .foregroundStyle(.secondary)
                .fixedSize()
                .position(x: trackInset + track * mark.position, y: proxy.size.height / 2)
            }
        }
        .frame(height: 18)
        .accessibilityHidden(true)
    }
}

/// One gain trim: −/+ step 0.5 dB, and the value box takes a typed dB
/// value on Return. Values clamp to the trim's range.
struct ProductionGainStepper: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let set: (Double) -> Void

    static let step = 0.5

    @State private var draft = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 6)
            Button {
                commit(value - Self.step)
            } label: {
                Image(systemName: "minus").frame(width: 14, height: 14)
            }
            .buttonStyle(.glass)
            .disabled(value <= range.lowerBound)
            .accessibilityLabel("Decrease \(title.lowercased()) gain")

            TextField(title, text: $draft)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 62)
                .focused($editing)
                .onSubmit { commitDraft() }
                .onChange(of: editing) { _, isEditing in
                    if !isEditing { commitDraft() }
                }
                .accessibilityLabel("\(title) gain in decibels")

            Button {
                commit(value + Self.step)
            } label: {
                Image(systemName: "plus").frame(width: 14, height: 14)
            }
            .buttonStyle(.glass)
            .disabled(value >= range.upperBound)
            .accessibilityLabel("Increase \(title.lowercased()) gain")
        }
        .onAppear { draft = ProductionDashboardView.decibelReadout(value) }
        .onChange(of: value) { _, newValue in
            if !editing { draft = ProductionDashboardView.decibelReadout(newValue) }
        }
    }

    private func commit(_ proposed: Double) {
        let stepped = (proposed / Self.step).rounded() * Self.step
        set(min(max(stepped, range.lowerBound), range.upperBound))
    }

    private func commitDraft() {
        if let typed = Self.parseDecibels(draft) {
            set(min(max(typed, range.lowerBound), range.upperBound))
        }
        draft = ProductionDashboardView.decibelReadout(value)
    }

    /// Accepts "3", "+3.5", "-6 dB" and the readout's own "−6.0 dB".
    static func parseDecibels(_ text: String) -> Double? {
        let cleaned = text
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespaces)
        guard let parsed = Double(cleaned), parsed.isFinite else { return nil }
        return parsed
    }
}

/// Balance as a centre-detent bar: the fill runs from the centre toward
/// the side that is favoured, so centre reads as neutral rather than half
/// full. Dragging snaps to centre within 2 %; double-click recentres.
struct ProductionBalanceBar: View {
    @Binding var balance: Double

    private static let snap = 0.02
    private let knob: CGFloat = 16

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let travel = max(width - knob, 1)
            let centre = width / 2
            let clamped = min(max(balance, -1), 1)
            let knobX = knob / 2 + CGFloat((clamped + 1) / 2) * travel

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.quaternary)
                    .frame(height: 6)
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: abs(knobX - centre), height: 6)
                    .offset(x: min(knobX, centre))
                Rectangle()
                    .fill(.secondary)
                    .frame(width: 2, height: 14)
                    .offset(x: centre - 1)
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .offset(x: knobX - knob / 2)
            }
            .frame(width: width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { drag in
                    let position = (drag.location.x - knob / 2) / travel
                    var value = Double(min(max(position, 0), 1)) * 2 - 1
                    if abs(value) < Self.snap { value = 0 }
                    balance = (value * 100).rounded() / 100
                }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { balance = 0 })
        }
        .frame(height: 22)
        .accessibilityElement()
        .accessibilityLabel("Balance")
        .accessibilityValue(ProductionDashboardView.balanceReadout(balance))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: balance = min(balance + 0.05, 1)
            case .decrement: balance = max(balance - 0.05, -1)
            @unknown default: break
            }
        }
    }
}
