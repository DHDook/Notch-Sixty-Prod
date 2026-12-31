import SwiftUI

// E39 S2, S3 (design note 8): the Output Routing page, Devices, Speakers and Connections parts, stacked vertically. Shown on the System area behind `e39.multi-dac`. It edits the shared `OutputSetupDocument` through
// `OutputRoutingPageModel`; it keeps no copy of the setup. Control rows reflow with `ViewThatFits`, so no row needs
// horizontal scrolling at 1,280 pt (AGENTS.md section 13).

struct ProductionOutputRoutingPage: View {
    @ObservedObject var model: OutputRoutingPageModel
    let devices: [AudioOutputDevice]
    /// E39 S6a: each member's start offset state, for the delay column (empty when no group plays).
    var offsets: [String: OutputGroupOffsetStatus] = [:]
    /// E39 S8 (G18): read once a second while the page is shown, so the drift and delay columns follow the engine.
    var health: @MainActor () -> [OutputGroupDeviceHealth] = { [] }
    /// Opens the E8 routing editor (the Speakers page) for per-way EQ, limiter and commissioning (E39 S3).
    var openRoutingEditor: () -> Void = {}
    /// E39 S6h: fills each device's sample format menu; nil shows none.
    var engine: AudioIOEngine?
    var formatControl: any OutputFormatControlling = CoreAudioOutputFormatControl()

    @State private var newOverrides: [Int: PhysicalOutputEndpoint] = [:]
    @State private var newType: OutputSpeakerType = .fullRange
    @State private var newPosition: OutputSpeakerPosition = .left

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
                Text("Build one output from up to \(OutputGroup.maxMembers) devices with one clock leader, then describe the speakers on it.")
                    .font(DesignType.label.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.document == nil {
                    Text("Choose an output device first.")
                        .foregroundStyle(.secondary)
                    // With no playback system selected there are no rows; the device in use keeps its format menu.
                    if let engine { OutputFormatPicker(engine: engine, control: formatControl) }
                } else {
                    devicesPart
                    speakersPart
                    connectionsPart
                }
                if !model.rebuildNotes.isEmpty {
                    Text(model.rebuildNotes.joined(separator: "\n"))
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = model.errorText {
                    Text(error)
                        .font(DesignType.label.font)
                        .foregroundStyle(.red)
                        .selectableText(error)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .highPassLoweringDialog(
            Binding(get: { model.pendingLowering }, set: { if $0 == nil { model.pendingLowering = nil } })) { model.confirmLowering() }
        .onAppear { model.reload(devices: devices, offsets: offsets) }
        .onChange(of: devices) { _, new in model.reload(devices: new, offsets: offsets) }
        .onChange(of: offsets) { _, new in model.reload(devices: devices, offsets: new) }
        .task {
            while !Task.isCancelled {
                model.setHealth(health())
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: Devices

    private var devicesPart: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                Text("Devices").font(DesignType.sectionTitle.font)
                if let warning = model.rateWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(DesignType.label.font)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let group = model.group, !group.isSingleDevice, case .success(let rate)? = model.rateResult {
                    Text("Common sample rate: \(Self.rateText(rate)). Devices never resample to match each other.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let group = model.group, !group.isSingleDevice, !model.allShareLeaderClock {
                    Text("Some devices run their own clock and follow the leader. Quiet Zone and live MIMO need every device on one clock.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(model.deviceRows) { row in deviceRow(row) }
                Text("The clock leader sets the group's clock. Music plays on every device of the group.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DesignSpacing.xs.pt)
        }
    }

    private func deviceRow(_ row: OutputRoutingPageModel.DeviceRow) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            HStack(spacing: DesignSpacing.s.pt) {
                Image(systemName: row.connected ? "circle.fill" : "circle")
                    .foregroundStyle(row.connected ? .green : .secondary)
                    .accessibilityLabel(row.connected ? "Connected" : "Not connected")
                Text(row.name).font(DesignType.body.font).lineLimit(2)
                if row.isLeader { Text("Leader").font(DesignType.caption.font).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
            }
            Text("\(row.detectedChannels) channels · \(row.ratesText) · \(row.clockText)")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if row.inGroup {
                Text("Drift: \(row.driftText) · Delay: \(row.delayText)")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
            // The device in use keeps its format menu when the stored setup does not list it (E39 S8).
            if let engine, row.inGroup || row.uid == engine.routeConfiguration.selectedOutputUID {
                OutputFormatPicker(engine: engine, deviceUID: row.uid, control: formatControl)
            }
            controls(for: row)
        }
        .padding(.vertical, DesignSpacing.xs.pt)
    }

    @ViewBuilder
    private func controls(for row: OutputRoutingPageModel.DeviceRow) -> some View {
        if row.inGroup {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { groupControls(row) }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { groupControls(row) }
            }
        } else {
            Button("Add to output") { model.addDevice(row.uid) }
                .accessibilityLabel("Add \(row.name) to the output")
        }
    }

    @ViewBuilder
    private func groupControls(_ row: OutputRoutingPageModel.DeviceRow) -> some View {
        Stepper(
            "Channels in use: \(row.channelsInUse)",
            value: Binding(get: { row.channelsInUse }, set: { model.setChannelsInUse(row.uid, $0) }),
            in: 1...max(1, row.detectedChannels > 0 ? row.detectedChannels : 64))
            .fixedSize()
        if !row.isLeader {
            Button("Make clock leader") { model.setLeader(row.uid) }
                .accessibilityLabel("Make \(row.name) the clock leader")
            Button("Remove") { model.removeDevice(row.uid) }
                .accessibilityLabel("Remove \(row.name) from the output")
        }
    }

    // MARK: Speakers

    private var speakersPart: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                Text("Speakers").font(DesignType.sectionTitle.font)
                if model.arrangementBacked {
                    Text("Subwoofers are edited here. The main speakers follow the speaker layout in Full setup.")
                        .font(DesignType.label.font)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.speakerRows) { row in speakerRow(row) }
                if model.speakerRows.isEmpty {
                    Text("No speakers yet.").font(DesignType.label.font).foregroundStyle(.secondary)
                }
                if model.canEditSpeakers {
                    addSpeakerRow
                    newWayPickers
                }
            }
            .padding(DesignSpacing.xs.pt)
        }
    }

    private func speakerRow(_ row: OutputRoutingPageModel.SpeakerRow) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text("\(row.name) · \(row.type?.title ?? "Custom") · \(row.position?.title ?? "Custom")")
                .font(DesignType.body.font)
                .fixedSize(horizontal: false, vertical: true)
            Text(row.wiringText)
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Edit EQ, limiter and commissioning") { openRoutingEditor() }
                .buttonStyle(.link)
                .accessibilityLabel("Open \(row.name) in the routing editor")
            if model.canEditSpeakers, let type = row.type, let position = row.position,
               !model.arrangementBacked || type == .subwoofer {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignSpacing.m.pt) { rowControls(row, type, position) }
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { rowControls(row, type, position) }
                }
            }
        }
        .padding(.vertical, DesignSpacing.xs.pt)
    }

    @ViewBuilder
    private func rowControls(
        _ row: OutputRoutingPageModel.SpeakerRow, _ type: OutputSpeakerType, _ position: OutputSpeakerPosition
    ) -> some View {
        if !model.arrangementBacked {
            Picker("Type", selection: Binding(
                get: { type }, set: { model.changeSpeaker(row.id, type: $0, position: $0.allowedPositions.contains(position) ? position : $0.allowedPositions[0]) })
            ) {
                ForEach(OutputSpeakerType.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 260)
            Picker("Position", selection: Binding(
                get: { position }, set: { model.changeSpeaker(row.id, type: type, position: $0) })
            ) {
                ForEach(type.allowedPositions) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 200)
        }
        Button("Remove speaker") { model.removeSpeaker(row.id) }
            .accessibilityLabel("Remove \(row.name)")
    }

    private var addSpeakerRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignSpacing.m.pt) { addControls }
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { addControls }
        }
    }

    private var effectiveNewType: OutputSpeakerType { model.addableTypes.contains(newType) ? newType : model.addableTypes[0] }

    @ViewBuilder
    private var addControls: some View {
        Picker("New speaker type", selection: Binding(
            get: { effectiveNewType },
            set: { newType = $0; newOverrides = [:]; if !$0.allowedPositions.contains(newPosition) { newPosition = $0.allowedPositions[0] } })
        ) {
            ForEach(model.addableTypes) { Text($0.title).tag($0) }
        }
        .frame(maxWidth: 300)
        Picker("New speaker position", selection: $newPosition) {
            ForEach(effectiveNewType.allowedPositions) { Text($0.title).tag($0) }
        }
        .frame(maxWidth: 220)
        Button("Add speaker") {
            model.addSpeaker(
                type: effectiveNewType,
                position: effectiveNewType.allowedPositions.contains(newPosition) ? newPosition : effectiveNewType.allowedPositions[0],
                endpoints: newEndpoints)
            if model.errorText == nil { newOverrides = [:] }
        }
    }

    /// E39 G9: the outputs the new speaker's ways would take: the user's picks over the next free channels.
    private var newEndpoints: [PhysicalOutputEndpoint]? {
        let defaults = model.defaultEndpoints(wayCount: effectiveNewType.wayCount)
        guard !model.arrangementBacked, defaults.count == effectiveNewType.wayCount else { return nil }
        return (0..<effectiveNewType.wayCount).map { newOverrides[$0] ?? defaults[$0] }
    }

    @ViewBuilder
    private var newWayPickers: some View {
        if let endpoints = newEndpoints, let group = model.group {
            ForEach(0..<effectiveNewType.wayCount, id: \.self) { index in
                endpointPickers(
                    title: effectiveNewType.wayCount == 1 ? "Output" : "Way \(index + 1)", endpoint: endpoints[index], group: group,
                    setDevice: { uid in
                        newOverrides[index] = PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0) },
                    setChannel: { channel in
                        newOverrides[index] = PhysicalOutputEndpoint(deviceUID: endpoints[index].deviceUID, channelIndex: UInt32(channel)) })
            }
        }
    }

    // MARK: Connections

    private var connectionsPart: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                Text("Connections").font(DesignType.sectionTitle.font)
                if let notice = model.legacyNotice { legacyBanner(notice) }
                if !model.canEditConnections {
                    Text(model.document?.routing == nil
                        ? "Add a speaker to wire it to a device and channel."
                        : "This system's wiring comes from Full setup. Edit it there.")
                        .font(DesignType.label.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(model.wiringRows) { row in wiringRow(row) }
                ForEach(model.connectionIssues) { issue in
                    Label(issue.text, systemImage: "exclamationmark.triangle.fill")
                        .font(DesignType.label.font)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.canEditConnections {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: DesignSpacing.m.pt) { applyControls }
                        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { applyControls }
                    }
                }
                diagramView
            }
            .padding(DesignSpacing.xs.pt)
        }
    }

    @ViewBuilder
    private var applyControls: some View {
        Button("Apply wiring") { model.applyConnections() }
            .disabled(!model.canApplyConnections)
            .accessibilityLabel("Apply wiring")
        Button("Discard changes") { model.discardConnections() }
            .disabled(!model.hasUnappliedConnections)
        if model.hasUnappliedConnections, !model.connectionIssues.isEmpty {
            Text("Apply is blocked until the problems above are fixed.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
        }
    }

    private func legacyBanner(_ notice: LegacyRoutingNotice) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Label("Old routing, not imported", systemImage: "info.circle")
                .font(DesignType.body.font)
            Text("Your old output routing is not converted: \(notice.reason ?? "it has no crossover mode"). "
                + "Its \(notice.routes.count) outputs are not wired here: "
                + notice.routes.map { "\($0.name) → \(OutputConnections.deviceName($0.endpoint.deviceUID, devices)) · \($0.endpoint.channelIndex + 1)" }
                    .joined(separator: ", ") + ".")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let refusal = notice.rebuildRefusal {
                Text("\(refusal) Turn the old routing off on System > Speakers, then set the speakers up again.")
                    .font(DesignType.caption.font)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.canEditSpeakers {
                Button("Rebuild as speakers") { model.rebuildFromLegacyRouting() }
                    .accessibilityLabel("Rebuild the old routing as speakers")
                Text("Rebuilding replaces the speakers listed above with ones made from the old outputs. It also turns the old routing off. Check every crossover before you play.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DesignSpacing.s.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: DesignRadius.medium.pt))
    }

    @ViewBuilder
    private func wiringRow(_ row: OutputWiringRow) -> some View {
        let title = row.wayName == row.speakerName ? row.speakerName : "\(row.speakerName) · \(row.wayName)"
        if model.canEditConnections, let group = model.group {
            endpointPickers(
                title: title, endpoint: row.endpoint, group: group,
                setDevice: { model.setWayDevice(row.id, deviceUID: $0) },
                setChannel: { model.setWayChannel(row.id, channelIndex: $0) })
        } else {
            Text("\(title): \(row.deviceName) · \(row.channelNumber)")
                .font(DesignType.body.font)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Device + channel pickers for one output; the device list is the group's members.
    private func endpointPickers(
        title: String, endpoint: PhysicalOutputEndpoint, group: OutputGroup,
        setDevice: @escaping @MainActor @Sendable (String) -> Void, setChannel: @escaping @MainActor @Sendable (Int) -> Void
    ) -> some View {
        let count = group.member(endpoint.deviceUID)?.channelsInUse ?? 0
        let channels = Array(0..<max(count, Int(endpoint.channelIndex) + 1))
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignSpacing.m.pt) {
                Text(title).font(DesignType.body.font).frame(minWidth: 140, alignment: .leading)
                devicePicker(title, endpoint, group, setDevice)
                channelPicker(title, endpoint, channels, setChannel)
            }
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                Text(title).font(DesignType.body.font)
                HStack(spacing: DesignSpacing.m.pt) {
                    devicePicker(title, endpoint, group, setDevice)
                    channelPicker(title, endpoint, channels, setChannel)
                }
            }
        }
    }

    private func devicePicker(
        _ title: String, _ endpoint: PhysicalOutputEndpoint, _ group: OutputGroup, _ set: @escaping @MainActor @Sendable (String) -> Void
    ) -> some View {
        Picker("\(title) device", selection: Binding(get: { endpoint.deviceUID }, set: set)) {
            if group.member(endpoint.deviceUID) == nil { Text(endpoint.deviceUID).tag(endpoint.deviceUID) }
            ForEach(group.members, id: \.deviceUID) { Text(OutputConnections.deviceName($0.deviceUID, devices)).tag($0.deviceUID) }
        }
        .labelsHidden()
        .frame(maxWidth: 300)
        .accessibilityLabel("\(title) device")
    }

    private func channelPicker(
        _ title: String, _ endpoint: PhysicalOutputEndpoint, _ channels: [Int], _ set: @escaping @MainActor @Sendable (Int) -> Void
    ) -> some View {
        Picker("\(title) channel", selection: Binding(get: { Int(endpoint.channelIndex) }, set: set)) {
            ForEach(channels, id: \.self) { Text("Channel \($0 + 1)").tag($0) }
        }
        .labelsHidden()
        .frame(maxWidth: 160)
        .accessibilityLabel("\(title) channel")
    }

    private var diagramView: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Wiring diagram").font(DesignType.label.font).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 360), alignment: .top)], alignment: .leading, spacing: DesignSpacing.s.pt) {
                ForEach(model.diagram) { device in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name + (device.isLeader ? " (leader)" : "") + (device.connected ? "" : " (not connected)"))
                            .font(DesignType.caption.font.weight(.semibold))
                            .lineLimit(2)
                        ForEach(device.slots) { slot in
                            Text("\(slot.channelNumber)  \(slot.label ?? "unused")")
                                .font(DesignType.caption.font)
                                .foregroundStyle(slot.label == nil ? .secondary : .primary)
                                .lineLimit(1)
                        }
                    }
                    .padding(DesignSpacing.s.pt)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: DesignRadius.medium.pt))
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    static func rateText(_ rate: Double) -> String {
        let kHz = rate / 1_000
        return (kHz.rounded() == kHz ? String(Int(kHz)) : String(format: "%g", kHz)) + " kHz"
    }
}

/// Owns the page model for the System area: reads and writes the shared document on the profile controller.
struct ProductionOutputRoutingHost: View {
    var engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController
    @ObservedObject var navigation: ProductionNavigation
    @StateObject private var model: OutputRoutingPageModel

    init(engine: AudioIOEngine, profiles: ProductProfileController, navigation: ProductionNavigation) {
        self.engine = engine
        self.profiles = profiles
        self.navigation = navigation
        _model = StateObject(wrappedValue: OutputRoutingPageModel(
            load: { profiles.selectedOutputSetupDocument() },
            store: { try profiles.replaceSelectedOutputSetupDocument($0) },
            confirmedStore: { try profiles.replaceSelectedOutputSetupDocument($0, lowerHighPass: .confirmed) },
            legacy: {
                LegacyRoutingNotice.make(
                    routing: engine.multiOutputRoutingConfiguration, bassManagement: engine.bassManagementConfiguration,
                    driverProcessing: engine.speakerDriverProcessingConfiguration,
                    reason: (profiles.selectedSystemProfile?.state).flatMap(LegacyRoutingConversion.refusal(of:)))
            },
            rebuildStore: { try profiles.rebuildSelectedSystemFromLegacyRouting($0) },
            resetNote: { profiles.setupResetNote },
            behindHold: { _ = Self.behindHold($0, engine: engine, change: $1, finished: $2) }))
    }

    /// A group's leader is the output, so with the Mac kept silent the store runs behind the holding tap (E36 G71).
    @discardableResult
    static func behindHold(
        _ next: OutputSetupDocument, engine: AudioIOEngine, change: @escaping () throws -> Void,
        finished: @escaping (Result<Void, Error>) -> Void
    ) -> Task<Void, Never>? {
        let grouped = engine.activeOutputGroup != nil || !next.group.isSingleDevice
        return SilentOutputChange.run(
            to: grouped ? next.group.leaderUID : nil, engine: engine, change: change, finished: finished)
    }

    var body: some View {
        ProductionOutputRoutingPage(
            model: model, devices: engine.outputDevices, offsets: engine.outputGroupOffsetStatuses,
            health: { engine.outputGroupDeviceHealth }, openRoutingEditor: { navigation.systemTab = .speakers },
            engine: engine)
            .onChange(of: profiles.setupChangeStatus) { _, status in
                model.setupChanged(devices: engine.outputDevices, offsets: engine.outputGroupOffsetStatuses, failure: status.failure)
            }
    }
}
