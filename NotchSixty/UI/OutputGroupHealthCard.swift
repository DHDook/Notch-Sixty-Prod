import SwiftUI

/// E39 S8: the output group with one health light per device, on the Dashboard and the Signal path page. Each light is an
/// icon with a word, so colour is never the only signal. It follows the engine once a second while it is on screen.
struct OutputGroupHealthCard: View {
    let read: @MainActor () -> [OutputGroupDeviceHealth]
    @State private var polled: [OutputGroupDeviceHealth]?

    var body: some View {
        OutputGroupHealthList(devices: polled ?? read())
            .task {
                while !Task.isCancelled {
                    let next = read()
                    if next != polled { polled = next }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

struct OutputGroupHealthList: View {
    let devices: [OutputGroupDeviceHealth]

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Output group").font(DesignType.sectionTitle.font)
            ForEach(devices) { device in
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.m.pt) {
                        light(device)
                        name(device).lineLimit(1)
                        detail(device).lineLimit(1)
                    }
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        HStack(spacing: DesignSpacing.m.pt) {
                            light(device)
                            name(device)
                        }
                        detail(device).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(device.accessibilityText)
                .accessibilityIdentifier("outputGroup.health.\(device.uid)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignSpacing.m.pt)
        .designSurface(.large)
    }

    private func light(_ device: OutputGroupDeviceHealth) -> some View {
        DesignStatusBadge(level: device.state.level, text: device.state.title)
    }

    private func name(_ device: OutputGroupDeviceHealth) -> some View {
        Text(device.isLeader ? "\(device.name) (leader)" : device.name).font(DesignType.body.font)
    }

    private func detail(_ device: OutputGroupDeviceHealth) -> some View {
        Text(device.detail).font(DesignType.caption.font).foregroundStyle(.secondary)
    }
}
