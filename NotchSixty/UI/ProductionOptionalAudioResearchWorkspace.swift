import Foundation
import SwiftUI

/// Optional research is read-only. The normal Room Correction and Headphones
/// workspaces retain sole control of committed DSP and device profiles.
struct ProductionOptionalAudioResearchWorkspace: View {
    var engine: AudioIOEngine

    @State private var availableHRTFs: [BinauralProfileAsset] = []
    @State private var selectedHRTFID: UUID?
    @State private var previewAzimuth = 25.0
    @State private var previewElevation = 0.0
    @State private var spatial: HRTFResearchPreview?
    @State private var listenerRating = 3
    @State private var auditionNotes = ""
    @State private var savedAudition: HRTFAuditionRecord?
    @State private var errorMessage: String?

    private var selectedHRTF: BinauralProfileAsset? {
        availableHRTFs.first { $0.id == selectedHRTFID }
    }

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
                Text(
                    "Optional experimental HRTF comparison tools. They never apply a DSP filter, change audio routing or declare measured improvement. Use Room Correction or Headphones for the separate, validated deployment workflows."
                )
                .foregroundStyle(.secondary)

                hrtfCard

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.shield")
                        .font(DesignType.caption.font)
                        .foregroundStyle(StatusLevel.attention.color)
                        .selectableText(errorMessage)
                }
            }
        }
        .task { loadHRTFs() }
    }

    private var hrtfCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            HStack {
                Text("HRTF Coverage & Listener Preference")
                    .font(DesignType.sectionTitle.font)
                Spacer()
                Button("Refresh imported HRTFs") { loadHRTFs() }
                    .buttonStyle(.glass)
            }
            Text(
                "Explore interpolation among directions actually captured in a local SOFA/HRTF profile. Record your own subjective preference for imported profiles; this does not measure your ears or personalize transfer functions physiologically. Audition using the normal Headphones profile, starting at low volume."
            )
            .font(DesignType.caption.font)
            .foregroundStyle(.secondary)

            Picker("Imported HRTF", selection: $selectedHRTFID) {
                Text("Choose an imported HRTF…").tag(UUID?.none)
                ForEach(availableHRTFs, id: \.id) { profile in
                    Text(
                        "\(profile.displayName) · \(Int(profile.sampleRate)) Hz · "
                        + "\(profile.measurements.count) directions"
                    )
                    .tag(UUID?.some(profile.id))
                }
            }
            .onChange(of: selectedHRTFID) { _, _ in
                spatial = nil
                loadAudition()
            }

            if let profile = selectedHRTF {
                let matched = engine.selectedOutputDevice.map {
                    abs($0.nominalSampleRate - profile.sampleRate) < 0.5
                } ?? false
                // E7 S2 (`e7.rate-adapt`): with an output selected the profile is resampled when it is activated at the
                // output rate (Headphones does it from the stored original), so a mismatch is a note, not a refusal.
                let adapts = FeatureFlags().isEnabled(.rateAdapt) && engine.selectedOutputDevice != nil
                Label(
                    matched
                        ? "Profile matches selected output nominal rate."
                        : adapts
                            ? "\(SpeakerIRRateAdapter.resampledNote(fromHz: profile.sampleRate)) when activated at the output rate; the original is kept."
                            : "Output rate mismatch or no output selected; no implicit SOFA resampling or deployment.",
                    systemImage: matched ? "checkmark.shield" : (adapts ? "arrow.triangle.2.circlepath" : "exclamationmark.shield")
                )
                .font(DesignType.caption.font)
                .foregroundStyle(matched || adapts ? Color.secondary : Color.orange)

                HStack {
                    Text("Azimuth")
                    Slider(value: $previewAzimuth, in: -180...180, step: 5)
                    .designSlider("Azimuth", value: previewAzimuth, unit: .degrees)
                    Text("\(previewAzimuth, specifier: "%.0f")°")
                        .frame(width: 52)
                }
                HStack {
                    Text("Elevation")
                    Slider(value: $previewElevation, in: -80...80, step: 5)
                    .designSlider("Elevation", value: previewElevation, unit: .degrees)
                    Text("\(previewElevation, specifier: "%.0f")°")
                        .frame(width: 52)
                }
                Button("Analyze recorded directional coverage") {
                    analyzeHRTF(profile)
                }
                .buttonStyle(.glassProminent)
                if let spatial {
                    LabeledContent("Nearest recorded direction") {
                        Text(
                            String(format: "%.1f°", spatial.nearestAngularDistanceDegrees)
                        )
                    }
                    LabeledContent("Interpolated measurements") {
                        Text("\(spatial.sourceMeasurementCount)")
                    }
                    LabeledContent("Peak sampled HRTF impulse") {
                        Text(String(format: "%.3f", spatial.maximumAbsoluteTap))
                    }
                    ForEach(spatial.notes, id: \.self) { note in
                        Text(note).font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text("User-guided profile audition").font(DesignType.label.font.bold())
                Picker("Listening preference", selection: $listenerRating) {
                    ForEach(1...5, id: \.self) { rating in
                        Text("\(rating) / 5").tag(rating)
                    }
                }
                TextField("Optional subjective comfort/localization notes",
                          text: $auditionNotes)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Save local listening preference") {
                        saveAudition(profile)
                    }
                    .buttonStyle(.glass)
                    Text(savedAudition == nil
                         ? "No saved rating"
                         : "Local rating saved; choose the profile in Headphones to audition or stage it.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Import an HRTF/SOFA file in Headphones before exploring.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DesignSpacing.xl.pt)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
    }

    private func loadHRTFs() {
        errorMessage = nil
        do {
            let store = BinauralProfileAssetStore()
            availableHRTFs = try store.existingAssetIDs().map { try store.load(id: $0) }
            if selectedHRTFID == nil, let first = availableHRTFs.first {
                selectedHRTFID = first.id
            }
            loadAudition()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func analyzeHRTF(_ asset: BinauralProfileAsset) {
        errorMessage = nil
        do {
            spatial = try HRTFDirectionalResearchDesigner().interpolate(
                asset: asset,
                azimuthDegrees: previewAzimuth,
                elevationDegrees: previewElevation
            )
        } catch {
            spatial = nil
            errorMessage = error.localizedDescription
        }
    }

    private func saveAudition(_ asset: BinauralProfileAsset) {
        errorMessage = nil
        do {
            let record = HRTFAuditionRecord(
                assetID: asset.id,
                sourceName: asset.displayName,
                listenerRating: listenerRating,
                notes: auditionNotes,
                createdAt: Date()
            )
            try HRTFAuditionPreferenceStore().save(record)
            savedAudition = record
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadAudition() {
        savedAudition = nil
        guard let selectedHRTFID else { return }
        do {
            savedAudition = try HRTFAuditionPreferenceStore().load(
                assetID: selectedHRTFID
            )
            if let savedAudition {
                listenerRating = savedAudition.listenerRating
                auditionNotes = savedAudition.notes
            } else {
                listenerRating = 3
                auditionNotes = ""
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
