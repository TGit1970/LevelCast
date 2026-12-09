import SwiftUI

/// A list row styled after Apple Podcasts: date, title, summary, and a pill-shaped play button.
struct EpisodeRow: View {
    let episode: Episode
    var showsArtwork = true

    @EnvironmentObject private var engine: PlaybackEngine
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var ui: UIState

    var body: some View {
        NavigationLink(value: episode) {
            HStack(alignment: .top, spacing: 12) {
                if showsArtwork {
                    ArtworkView(url: episode.artworkURL, size: 64, cornerRadius: 10)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if let date = episode.publishedAt {
                        Text(date.formatted(.dateTime.month(.abbreviated).day().year()).uppercased())
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        if !progress.isPlayed {
                            Circle().fill(Color.podcastsPurple).frame(width: 8, height: 8)
                        }
                        Text(episode.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                    }
                    if !episode.summary.isEmpty {
                        Text(episode.summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    playButton.padding(.top, 4)
                }
            }
            .padding(.vertical, 4)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Haptics.success()
                engine.playNext(episode)
            } label: { Label("Play Next", systemImage: "text.insert") }
            .tint(.podcastsPurple)
        }
        .swipeActions(edge: .trailing) {
            downloadButton.tint(.blue)
            Button {
                Haptics.tap()
                library.setPlayed(!progress.isPlayed, for: episode)
            } label: {
                Label(progress.isPlayed ? "Mark Unplayed" : "Mark Played", systemImage: progress.isPlayed ? "circle" : "checkmark.circle")
            }
            .tint(.orange)
        }
        .contextMenu {
            Button { engine.playNext(episode) } label: { Label("Play Next", systemImage: "text.insert") }
            Button { engine.enqueue(episode) } label: { Label("Play Last", systemImage: "text.append") }
            Button { library.setPlayed(!progress.isPlayed, for: episode) } label: {
                Label(progress.isPlayed ? "Mark as Unplayed" : "Mark as Played", systemImage: "checkmark.circle")
            }
            downloadButton
            ShareLink(item: episode.audioURL) { Label("Share Episode", systemImage: "square.and.arrow.up") }
        }
    }

    private var progress: EpisodeProgress { library.progress(for: episode.id) }

    private var isCurrent: Bool { engine.currentEpisode?.id == episode.id }

    private var playButton: some View {
        Button {
            Haptics.tap()
            if isCurrent { engine.togglePlayPause() } else { engine.play(episode) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isCurrent && engine.isPlaying ? "pause.fill" : "play.fill")
                Text(playLabel).font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.podcastsPurple.opacity(0.14), in: Capsule())
            .foregroundStyle(Color.podcastsPurple)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(isCurrent && engine.isPlaying ? "Pause \(episode.title)" : "Play \(episode.title)")
    }

    private var playLabel: String {
        let total = isCurrent && engine.duration > 0 ? engine.duration : (episode.duration ?? 0)
        let position = isCurrent ? engine.position : progress.position
        guard total > 0 else { return progress.isPlayed ? "Played" : "Play" }
        if progress.isPlayed && !isCurrent { return "Played" }
        let left = total - position
        return position > 5 ? "\(TimeFormat.humanDuration(left)) left" : TimeFormat.humanDuration(total)
    }

    @ViewBuilder private var downloadButton: some View {
        switch downloads.state(for: episode) {
        case .downloaded:
            Button(role: .destructive) {
                downloads.remove(episode)
            } label: { Label("Remove Download", systemImage: "trash") }
        case .downloading:
            Button {} label: { Label("Downloading…", systemImage: "arrow.down.circle") }.disabled(true)
        case .notDownloaded:
            Button {
                Haptics.tap()
                Task {
                    do { try await downloads.download(episode) } catch is CancellationError {} catch {
                        ui.show(error: error, title: "Download Failed")
                    }
                }
            } label: { Label("Download", systemImage: "arrow.down.circle") }
        }
    }
}
