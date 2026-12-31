import SwiftUI

// E39 S6c (G51): a measurement through an output group refuses a driver whose type nobody named, because a full-range
// sweep would destroy a tweeter. This card appears beside the measurement whenever that is the reason, so the type can be
// given there; the routing editor keeps its own picker. Every page whose sweep or test noise refuses an unnamed driver also
// names the drivers of one device here (G125, G143, G153). Control plane only.

/// One driver that needs its type named before a group can be measured.
struct UnnamedDriver: Identifiable, Equatable {
    var speakerID: UUID
    var wayID: UUID
    var title: String
    /// What the setup guessed; nil when nothing is known.
    var suggestion: DriverRole?
    var id: UUID { wayID }
}

struct DriverTypeNotStoredError: LocalizedError, Equatable {
    var errorDescription: String? {
        "The driver type could not be stored while the earlier output routing is on. Choose it on the Output Routing page."
    }
}

extension ProductProfileController {
    /// The drivers of the active output group with no type, or with one that was only guessed. Empty for one device.
    var unnamedGroupDrivers: [UnnamedDriver] {
        engine.activeOutputGroup != nil ? labUnnamedDrivers : []
    }

    /// The same for what the Speaker Lab sweeps: the group's drivers, or those of the selected system on one device.
    var labUnnamedDrivers: [UnnamedDriver] {
        guard let routing = labSpeakerRouting, routing.enabled else { return [] }
        return routing.speakers.flatMap { speaker in
            speaker.ways.compactMap { way in
                guard !way.isDriverTypeKnown else { return nil }
                let name = speaker.name.isEmpty ? "Speaker" : speaker.name
                return UnnamedDriver(
                    speakerID: speaker.id, wayID: way.id,
                    title: speaker.ways.count > 1 && !way.name.isEmpty ? "\(name), \(way.name)" : name, suggestion: way.role)
            }
        }
    }

    /// Names a driver's type, as the routing editor does (a new type drops the old one's safe frequency), and stores
    /// it with the Playback System. The routing's own checks refuse a type its filters do not suit.
    func nameDriver(_ driver: UnnamedDriver, as role: DriverRole) throws {
        try requireGroupCrossoverLoaded()
        guard var routing = labSpeakerRouting, routing.enabled,
              let s = routing.speakers.firstIndex(where: { $0.id == driver.speakerID }),
              let w = routing.speakers[s].ways.firstIndex(where: { $0.id == driver.wayID })
        else { throw OutputGroupMeasurementIssue.writeBackMismatch }
        if let refusal = routing.speakers[s].ways[w].confirmationRefusal(as: role) {
            throw DriverTypeRefusedError(errorDescription: refusal)
        }
        routing.speakers[s].ways[w].confirmDriverType(as: role)
        try replaceSelectedSystemSpeakerRouting(routing)
        // With the old output routing still on, this routing is not the one stored: never leave the page claiming it is.
        guard labSpeakerRouting?.speakers[s].ways[w].isDriverTypeKnown == true else {
            throw DriverTypeNotStoredError()
        }
    }
}

/// The way still plays an old crossover's corner, which the named type does not allow (E36 S12).
struct DriverTypeRefusedError: LocalizedError, Equatable {
    var errorDescription: String?
}

struct ProductionMeasurementDriverTypeCard: View {
    @ObservedObject var profiles: ProductProfileController
    /// A sweep is playing or being read: the speakers must not change under it.
    var measuring = false
    /// Pages that sweep one device's drivers name them here too (G125, G143, G153).
    var includesOneDevice = false
    /// After a type was stored, for a page that caches what can be measured.
    var onNamed: () -> Void = {}
    @State private var refusal: String?

    var body: some View {
        let drivers = includesOneDevice ? profiles.labUnnamedDrivers : profiles.unnamedGroupDrivers
        if !drivers.isEmpty {
            GroupBox("Driver types") {
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    Text("Say what each of these outputs drives before measuring. A full-range sweep can destroy a tweeter, so choose Tweeter or Midrange if that is what is connected.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                    ForEach(drivers) { driver in
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: DesignSpacing.l.pt) { controls(driver) }
                            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { controls(driver) }
                        }
                    }
                    if let refusal {
                        Label(refusal, systemImage: "exclamationmark.triangle.fill")
                            .font(DesignType.label.font)
                            .foregroundStyle(StatusLevel.problem.color)
                            .selectableText(refusal)
                    }
                }
                .padding(DesignSpacing.s.pt)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(measuring)
            .accessibilityIdentifier("measurement.driverTypes")
        }
    }

    @ViewBuilder
    private func controls(_ driver: UnnamedDriver) -> some View {
        Text(driver.title)
        Picker("Driver type for \(driver.title)", selection: Binding(
            get: { driver.suggestion },
            set: { if let role = $0 { name(driver, role) } })) {
            if driver.suggestion == nil { Text("Choose a type").tag(DriverRole?.none) }
            ForEach(DriverRole.allCases, id: \.self) { Text($0.displayName).tag(DriverRole?.some($0)) }
        }
        .labelsHidden()
        .frame(width: 220)
        if let suggestion = driver.suggestion {
            Button("Confirm \(suggestion.displayName)") { name(driver, suggestion) }
                .buttonStyle(.glass)
        }
    }

    private func name(_ driver: UnnamedDriver, _ role: DriverRole) {
        do {
            try profiles.nameDriver(driver, as: role)
            refusal = nil
            onNamed()
        } catch {
            refusal = "\(driver.title): \(error.localizedDescription)"
        }
    }
}
