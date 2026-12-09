import LoudnessKit
import SwiftUI

/// Settings and explanation for volume leveling — the only UI that doesn't exist in Apple Podcasts.
struct LoudnessSheet: View {
    @EnvironmentObject private var loudness: LoudnessController
    @EnvironmentObject private var engine: PlaybackEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                explanationSection
                Section {
                    Toggle("Level Ads", isOn: $loudness.settings.isEnabled)
                        .onChange(of: loudness.settings.isEnabled) { _, _ in Haptics.selection() }
                    statusRow
                } footer: {
                    if loudness.settings.isEnabled {
                        Text("Only ever turns ads down to match the show — it never makes anything louder than the original.")
                    }
                }

                if loudness.settings.isEnabled {
                    levelSection
                    adsSection
                }
            }
            .navigationTitle("Level Ads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    // MARK: Sections

    private var explanationSection: some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(Color.podcastsPurple)
                VStack(alignment: .leading, spacing: 6) {
                    Text("No more reaching for the volume")
                        .font(.headline)
                    Text("Ads are often mixed louder than the show. LevelCast measures loudness (in LUFS, the broadcast standard) and smoothly lowers ad breaks to match the show around them, then eases back when the show returns.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Ads are found from chapter titles and feed markers, or when you mark them: touch and hold the waveform button on the player.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private var statusRow: some View {
        switch loudness.status {
        case .off, .idle:
            EmptyView()
        case .analyzing(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                Label("Measuring this episode…", systemImage: "waveform.path")
                ProgressView(value: fraction)
                Text("Ads can't be leveled until this finishes. The episode keeps playing normally.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .active(let count):
            Label(count == 0 ? "Ready" : "Leveling \(count) ad\(count == 1 ? "" : "s")",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .noAdsMarked:
            VStack(alignment: .leading, spacing: 4) {
                Label("No ads marked in this episode", systemImage: "info.circle")
                Text("Playback is unchanged. If you hear an ad, touch and hold the waveform button and choose “Ad starts now”.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("Couldn't measure this episode", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message).font(.footnote).foregroundStyle(.secondary)
                Button("Try Again") { loudness.retryAnalysis() }
            }
        }
    }

    private var levelSection: some View {
        Section {
            Picker("Match ads to", selection: $loudness.settings.targetMode) {
                Text("The show").tag(TargetMode.matchShow)
                Text("A set level").tag(TargetMode.fixedLevel)
            }
            .pickerStyle(.segmented)
            .onChange(of: loudness.settings.targetMode) { _, _ in Haptics.selection() }

            if loudness.settings.targetMode == .fixedLevel {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Target level")
                        Spacer()
                        Text("\(Int(loudness.settings.fixedTargetLUFS)) LUFS").foregroundStyle(.secondary)
                    }
                    Slider(value: $loudness.settings.fixedTargetLUFS, in: LoudnessSettings.fixedTargetRange, step: 1)
                }
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Strength")
                    Spacer()
                    Text(strengthLabel).foregroundStyle(.secondary)
                }
                Slider(value: $loudness.settings.strength, in: 0.25 ... 1, step: 0.25)
            }
        } header: {
            Text("Target")
        } footer: {
            Text(loudness.settings.targetMode == .matchShow
                 ? "Ads are matched to how loud the show is. The show itself is never changed."
                 : "Show and ads are both steered toward this level, but never boosted. −16 LUFS is typical for podcasts; quieter shows stay as they are.")
        }
    }

    private var strengthLabel: String {
        switch loudness.settings.strength {
        case ..<0.4: return "Gentle"
        case ..<0.7: return "Medium"
        case ..<0.95: return "Strong"
        default: return "Full match"
        }
    }

    private var adsSection: some View {
        Section {
            if loudness.ads.isEmpty {
                Text("None yet").foregroundStyle(.secondary)
            }
            ForEach(loudness.ads) { ad in
                Button {
                    Haptics.selection()
                    engine.seek(to: max(0, ad.start - 2))
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(TimeFormat.clock(ad.start)) – \(TimeFormat.clock(ad.end))")
                                .monospacedDigit()
                            Text(sourceLabel(ad.source)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let gain = loudness.plan?.segments.first(where: { $0.kind == .ad && abs($0.start - ad.start) < 0.01 })?.gainDB {
                            Text(gain < -0.05 ? String(format: "%.0f dB", gain) : "matched")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .foregroundStyle(.primary)
                .swipeActions {
                    if ad.source == .manual {
                        Button(role: .destructive) {
                            Haptics.warning()
                            removeManual(ad)
                        } label: { Label("Remove", systemImage: "trash") }
                    }
                }
            }
            if loudness.manualMarks.hasOpenMark {
                Button("Ad ends now") {
                    Haptics.success()
                    loudness.markAdEnd(at: engine.position)
                }
            }
        } header: {
            Text("Ads in this episode")
        } footer: {
            Text("Tap an ad to jump to it. Swipe a manual mark to remove it.")
        }
    }

    private func sourceLabel(_ source: AdSource) -> String {
        switch source {
        case .chapter: return "From chapter title"
        case .feedMarker: return "From feed marker"
        case .manual: return "Marked by you"
        }
    }

    private func removeManual(_ ad: AdSegment) {
        // The merged ad may span several marks; remove every manual mark that overlaps it.
        for mark in loudness.manualMarks.segments where mark.start < ad.end && mark.end > ad.start {
            loudness.removeManualAd(id: mark.id)
        }
    }
}
