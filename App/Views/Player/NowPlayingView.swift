import AVKit
import LoudnessKit
import SwiftUI

struct NowPlayingView: View {
    @EnvironmentObject private var engine: PlaybackEngine
    @EnvironmentObject private var loudness: LoudnessController
    @EnvironmentObject private var adSkip: AdSkipController
    @EnvironmentObject private var library: LibraryStore

    @State private var showLoudness = false
    @State private var showQueue = false
    /// Time under the finger while scrubbing (nil when not dragging).
    @State private var scrubTime: TimeInterval?

    var body: some View {
        Group {
            if let episode = engine.currentEpisode {
                content(for: episode)
            } else {
                ContentUnavailableView("Nothing Playing", systemImage: "waveform")
            }
        }
        .sheet(isPresented: $showLoudness) {
            LoudnessSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showQueue) {
            UpNextView().presentationDetents([.medium, .large])
        }
    }

    private func content(for episode: Episode) -> some View {
        VStack(spacing: 22) {
            Spacer(minLength: 24)

            ArtworkView(url: episode.artworkURL, size: 300, cornerRadius: 14)
                .shadow(color: .black.opacity(0.25), radius: engine.isPlaying ? 22 : 8, y: engine.isPlaying ? 12 : 4)
                .scaleEffect(engine.isPlaying ? 1 : 0.86)
                .animation(.spring(response: 0.45, dampingFraction: 0.75), value: engine.isPlaying)

            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                Text(episode.podcastTitle)
                    .font(.body)
                    .foregroundStyle(Color.podcastsPurple)
                    .lineLimit(1)
                levelingBadge
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if case .failed(let error) = engine.state {
                errorBanner(error)
            }

            if engine.isPreparingLocalCopy {
                preparingBanner
            }

            if let notice = adSkip.lastSkip {
                skipNotice(notice)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            VStack(spacing: 4) {
                Scrubber(
                    position: engine.position,
                    duration: engine.duration,
                    markers: loudness.settings.isEnabled ? loudness.ads : [],
                    onSeek: { engine.seek(to: $0) },
                    onScrub: { scrubTime = $0 }
                )
                let shownTime = scrubTime ?? engine.position
                HStack {
                    Text(TimeFormat.clock(shownTime))
                    Spacer()
                    Text(TimeFormat.remaining(engine.duration - shownTime))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            transportControls

            bottomBar

            Spacer(minLength: 12)
        }
        .padding(.horizontal, 28)
        .animation(.easeOut(duration: 0.25), value: adSkip.lastSkip)
        .background(
            LinearGradient(colors: [Color.podcastsPurple.opacity(0.22), Color(.systemBackground)], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
        )
    }

    // MARK: Pieces

    /// Tells the listener when leveling is actually changing the audio, so the new feature is visible, not magic.
    @ViewBuilder private var levelingBadge: some View {
        if loudness.settings.isEnabled,
           let segment = loudness.plan?.segment(at: engine.position),
           segment.kind == .ad {
            // Loud parts (music, stings) are leveled the same way but aren't ads.
            let isAd = loudness.ads.contains { $0.start < segment.end && $0.end > segment.start }
            let dB = Int(segment.gainDB.rounded())
            if isAd || segment.gainDB < -0.5 {
                Label(!isAd ? "Loud part leveled \(dB) dB"
                      : segment.gainDB < -0.5 ? "Ad leveled \(dB) dB" : "Ad detected – already matched",
                      systemImage: "waveform.circle.fill")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.orange.opacity(0.18), in: Capsule())
                    .foregroundStyle(.orange)
                    .transition(.opacity.combined(with: .scale))
                    .accessibilityLabel(isAd ? "Advertisement, volume matched to the show" : "Loud part, volume matched to the show")
            }
        }
    }

    private func errorBanner(_ error: PlaybackError) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(error.localizedDescription).font(.footnote)
            Spacer()
            Button("Retry") {
                Haptics.tap()
                engine.resume()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var preparingBanner: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Downloading episode…").font(.footnote.weight(.semibold))
                Text("So ad leveling and skipping match what you hear.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Stream Now") {
                Haptics.tap()
                engine.streamInstead()
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.podcastsPurple.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func skipNotice(_ notice: AdSkipController.SkipNotice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "forward.end.fill").foregroundStyle(.orange)
            Text("Skipped \(TimeFormat.clock(notice.ad.duration)) ad")
                .font(.footnote.weight(.semibold))
            Spacer()
            Button("Undo") {
                Haptics.tap()
                adSkip.undoLastSkip()
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Skipped an ad")
    }

    private var transportControls: some View {
        HStack(spacing: 44) {
            Button {
                Haptics.tap()
                engine.skipBackward()
            } label: {
                Image(systemName: "gobackward.15").font(.system(size: 34))
            }
            .accessibilityLabel("Skip back 15 seconds")

            Button {
                Haptics.firm()
                engine.togglePlayPause()
            } label: {
                ZStack {
                    if engine.state == .loading || engine.state == .buffering {
                        ProgressView().scaleEffect(1.6)
                    } else {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 54))
                    }
                }
                .frame(width: 70, height: 70)
            }
            .accessibilityLabel(engine.isPlaying ? "Pause" : "Play")

            Button {
                Haptics.tap()
                engine.skipForward()
            } label: {
                Image(systemName: "goforward.30").font(.system(size: 34))
            }
            .accessibilityLabel("Skip forward 30 seconds")
        }
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
    }

    private var bottomBar: some View {
        HStack {
            speedMenu
            Spacer()
            levelButton
            Spacer()
            sleepMenu
            Spacer()
            AirPlayButton().frame(width: 32, height: 32)
            Spacer()
            Button {
                Haptics.selection()
                showQueue = true
            } label: {
                Image(systemName: "list.bullet").font(.title3)
            }
            .accessibilityLabel("Up Next")
        }
        .foregroundStyle(.secondary)
        .padding(.top, 4)
    }

    private var speedMenu: some View {
        Menu {
            ForEach(MediaSessionController.supportedRates, id: \.self) { rate in
                Button {
                    Haptics.selection()
                    engine.setRate(rate)
                } label: {
                    if rate == engine.rate { Label(rateLabel(rate), systemImage: "checkmark") } else { Text(rateLabel(rate)) }
                }
            }
        } label: {
            Text(rateLabel(engine.rate))
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 40)
        }
        .accessibilityLabel("Playback speed")
    }

    private func rateLabel(_ rate: Float) -> String {
        let text = rate == rate.rounded() ? String(Int(rate)) : String(format: "%g", rate)
        return text + "×"
    }

    /// The one new control: tap for settings, long-press for the quick "this is an ad" actions.
    private var levelButton: some View {
        Menu {
            Section("This is an ad") {
                if loudness.manualMarks.hasOpenMark {
                    Button("Ad ends now", systemImage: "stop.circle") {
                        Haptics.success()
                        loudness.markAdEnd(at: engine.position)
                    }
                    Button("Cancel ad mark", systemImage: "xmark.circle", role: .destructive) {
                        loudness.cancelOpenMark()
                    }
                } else {
                    Button("Ad starts now", systemImage: "play.circle") {
                        Haptics.success()
                        loudness.markAdStart(at: engine.position)
                    }
                    Button("Ad started 15 seconds ago", systemImage: "gobackward.15") {
                        Haptics.success()
                        loudness.markAdStart(at: max(0, engine.position - 15))
                    }
                    Button("Ad started 30 seconds ago", systemImage: "gobackward.30") {
                        Haptics.success()
                        loudness.markAdStart(at: max(0, engine.position - 30))
                    }
                }
            }
            Toggle("Skip Ads", systemImage: "forward.end", isOn: $adSkip.isEnabled)
            Button("Ad Settings…", systemImage: "slider.horizontal.3") { showLoudness = true }
        } label: {
            Image(systemName: loudness.settings.isEnabled ? "waveform.circle.fill" : "waveform.circle")
                .font(.title3)
                .foregroundStyle(loudness.settings.isEnabled ? Color.podcastsPurple : .secondary)
                .overlay(alignment: .topTrailing) {
                    if loudness.manualMarks.hasOpenMark {
                        Circle().fill(.orange).frame(width: 8, height: 8).offset(x: 4, y: -2)
                    }
                }
        } primaryAction: {
            Haptics.selection()
            showLoudness = true
        }
        .accessibilityLabel("Level Ads")
        .accessibilityHint("Opens volume leveling settings. Long press to mark an ad.")
    }

    private var sleepMenu: some View {
        Menu {
            Button("Off") { engine.setSleepTimer(.off) }
            ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                Button("\(minutes) minutes") { engine.setSleepTimer(.minutes(minutes)) }
            }
            Button("End of Episode") { engine.setSleepTimer(.endOfEpisode) }
        } label: {
            Image(systemName: engine.sleepTimer == .off ? "moon" : "moon.fill")
                .font(.title3)
                .foregroundStyle(engine.sleepTimer == .off ? Color.secondary : Color.podcastsPurple)
        }
        .accessibilityLabel("Sleep timer")
    }
}

// MARK: - Scrubber

/// Apple-style thin scrubber that grows while dragging. Ad ranges are drawn as orange ticks.
struct Scrubber: View {
    let position: TimeInterval
    let duration: TimeInterval
    var markers: [AdSegment] = []
    let onSeek: (TimeInterval) -> Void
    /// Reports the time under the finger while dragging, then nil when the drag ends.
    var onScrub: ((TimeInterval?) -> Void)? = nil

    @State private var dragFraction: Double?

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = dragFraction ?? (duration > 0 ? min(max(position / duration, 0), 1) : 0)
            let height: CGFloat = dragFraction == nil ? 6 : 12

            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25)).frame(height: height)
                Capsule().fill(Color.primary.opacity(0.75)).frame(width: max(height, width * fraction), height: height)
                if duration > 0 {
                    ForEach(markers) { ad in
                        Capsule()
                            .fill(Color.orange)
                            .frame(width: max(3, width * ad.duration / duration), height: height)
                            .offset(x: width * ad.start / duration)
                            .opacity(0.9)
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            // High priority so the sheet's swipe-to-dismiss can't take the drag away.
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard width > 0 else { return }
                        if dragFraction == nil { Haptics.tap() }
                        let f = min(max(value.location.x / width, 0), 1)
                        dragFraction = f
                        if duration > 0 { onScrub?(f * duration) }
                    }
                    .onEnded { value in
                        let f = width > 0 ? min(max(value.location.x / width, 0), 1) : 0
                        dragFraction = nil
                        onScrub?(nil)
                        if duration > 0 { onSeek(f * duration) }
                    }
            )
            .animation(.easeOut(duration: 0.15), value: dragFraction == nil)
        }
        .frame(height: 28)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(TimeFormat.clock(position)) of \(TimeFormat.clock(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onSeek(position + 15)
            case .decrement: onSeek(position - 15)
            @unknown default: break
            }
        }
    }
}

// MARK: - AirPlay

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.activeTintColor = UIColor(Color.podcastsPurple)
        view.tintColor = .secondaryLabel
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
