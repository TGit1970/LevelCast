import LoudnessKit
import SwiftUI

/// Settings and explanation for volume leveling — the only UI that doesn't exist in Apple Podcasts.
struct LoudnessSheet: View {
    @EnvironmentObject private var loudness: LoudnessController
    @EnvironmentObject private var adSkip: AdSkipController
    @EnvironmentObject private var autoDownloader: AutoDownloader
    @EnvironmentObject private var engine: PlaybackEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                explanationSection
                Section {
                    Toggle("Skip Ads", isOn: $adSkip.isEnabled)
                        .onChange(of: adSkip.isEnabled) { _, _ in Haptics.selection() }
                } footer: {
                    Text(adSkip.isEnabled
                         ? "Jumps past ads LevelCast knows about — the publisher's ad chapters, ads you've marked, and unmarked ads that are unmistakably louder than the show — once each. Scrub back into an ad to hear it."
                         : "Ads play, leveled if Level Ads is on.")
                }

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
                    Section {
                        Toggle("Find Loud Ads and Music", isOn: $loudness.detectsLoudStretches)
                            .onChange(of: loudness.detectsLoudStretches) { _, _ in Haptics.selection() }
                    } footer: {
                        Text("For shows that don't mark their ads: anything that stays clearly louder than the show for 10 seconds or more (ads, music, intros) is turned down to match it. Ads that are steady, at least 4.5 dB louder and under 5 minutes are skipped by Skip Ads; everything else is just leveled. Ads the host reads at the show's own volume can't be found this way.")
                    }
                    levelSection
                }
                if loudness.settings.isEnabled || adSkip.isEnabled {
                    adsSection
                }

                Section {
                    Toggle("Get New Episodes Automatically", isOn: $autoDownloader.isEnabled)
                        .onChange(of: autoDownloader.isEnabled) { _, _ in Haptics.selection() }
                    if autoDownloader.isEnabled {
                        Toggle("Use Cellular Data", isOn: $autoDownloader.allowsCellular)
                            .onChange(of: autoDownloader.allowsCellular) { _, _ in Haptics.selection() }
                    }
                    if let activity = autoDownloader.activity {
                        Label(activity, systemImage: "arrow.down.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Downloads only the latest episode of each show you follow — if it came out in the past week and you haven't played it — on Wi-Fi, or on cellular too if you allow it (about 100–150 MB per episode; never in Low Data Mode), and finds its ads ahead of time — so it starts instantly and even the first ad is handled. Keeps up to 15 episodes; the oldest are removed automatically. Also runs in the background when iOS allows — usually while the phone is idle on Wi-Fi — but not if you swipe LevelCast away in the app switcher.")
                }

                Section {
                    NavigationLink("Test Ad Detection Speed") { AdDetectionSpeedTestView() }
                } header: {
                    Text("Experimental")
                }
            }
            .navigationTitle("Ads")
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
                    Text("Ads are found from chapter titles and feed markers, or when you mark them: touch and hold the waveform button on the player. Known ads can be skipped instead.")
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
                    adSkip.allow(ad)     // the listener asked to hear it
                    engine.seek(to: max(0, ad.start - 2))
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(TimeFormat.clock(ad.start)) – \(TimeFormat.clock(ad.end))")
                                .monospacedDigit()
                            Text(label(for: ad)).font(.caption).foregroundStyle(.secondary)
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
        case .loudness: return "Louder than the show"
        }
    }

    private func label(for ad: AdSegment) -> String {
        guard ad.source == .loudness else { return sourceLabel(ad.source) }
        let skippable = loudness.skippableAds.contains { $0.start < ad.end && $0.end > ad.start }
        return sourceLabel(ad.source) + (adSkip.isEnabled && skippable ? " · skipped" : " · leveled, not skipped")
    }

    private func removeManual(_ ad: AdSegment) {
        // The merged ad may span several marks; remove every manual mark that overlaps it.
        for mark in loudness.manualMarks.segments where mark.start < ad.end && mark.end > ad.start {
            loudness.removeManualAd(id: mark.id)
        }
    }
}
