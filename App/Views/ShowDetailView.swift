import SwiftUI

struct ShowDetailView: View {
    let podcast: Podcast

    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var ui: UIState

    @State private var fetched: ParsedFeed?
    @State private var error: FeedError?
    @State private var isLoading = false
    @State private var expandSummary = false

    private var isFollowing: Bool { library.isFollowing(podcast) }

    /// Followed shows read from the library (works offline); others from the live fetch.
    private var episodes: [Episode] {
        isFollowing ? library.episodes(for: podcast) : (fetched?.episodes ?? [])
    }

    private var displayPodcast: Podcast { fetched?.podcast ?? podcast }

    var body: some View {
        List {
            header
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

            if let error, episodes.isEmpty {
                LoadFailureView(message: error.localizedDescription, retry: error.isRetryable ? retry : nil)
                    .listRowSeparator(.hidden)
            } else if isLoading && episodes.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden)
            }

            if !episodes.isEmpty {
                Section {
                    ForEach(episodes.prefix(200)) { EpisodeRow(episode: $0, showsArtwork: false) }
                } header: {
                    Text("Episodes").font(.title3.bold()).foregroundStyle(.primary).textCase(nil)
                }
            }
        }
        .listStyle(.plain)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private var header: some View {
        VStack(spacing: 12) {
            ArtworkView(url: displayPodcast.artworkURL, size: 170, cornerRadius: 18)
                .shadow(color: .black.opacity(0.2), radius: 10, y: 5)
            Text(displayPodcast.title).font(.title2.bold()).multilineTextAlignment(.center)
            if !displayPodcast.author.isEmpty {
                Text(displayPodcast.author).font(.subheadline).foregroundStyle(Color.podcastsPurple)
            }

            Button {
                toggleFollow()
            } label: {
                Label(isFollowing ? "Following" : "Follow", systemImage: isFollowing ? "checkmark" : "plus")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 22).padding(.vertical, 9)
                    .background(isFollowing ? Color(.secondarySystemFill) : Color.podcastsPurple, in: Capsule())
                    .foregroundStyle(isFollowing ? Color.primary : Color.white)
            }
            .disabled(fetched == nil && !isFollowing)

            if !displayPodcast.summary.isEmpty {
                Text(displayPodcast.summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(expandSummary ? nil : 4)
                    .onTapGesture { withAnimation { expandSummary.toggle() } }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func retry() {
        Task { await load() }
    }

    private func toggleFollow() {
        if isFollowing {
            Haptics.warning()
            library.unfollow(displayPodcast)
        } else if let fetched {
            Haptics.success()
            library.follow(fetched)
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let feed = try await env.feeds.loadFeed(from: podcast.feedURL)
            fetched = feed
            error = nil
            if isFollowing { library.updateFeed(feed) }
        } catch is CancellationError {
            return
        } catch let feedError as FeedError {
            // Offline with a followed show: keep showing the saved episodes, no error wall.
            error = isFollowing && !library.episodes(for: podcast).isEmpty ? nil : feedError
        } catch {
            self.error = .network(error.localizedDescription)
        }
    }
}

struct EpisodeDetailView: View {
    let episode: Episode

    @EnvironmentObject private var engine: PlaybackEngine
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var ui: UIState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    ArtworkView(url: episode.artworkURL, size: 96, cornerRadius: 14)
                    VStack(alignment: .leading, spacing: 4) {
                        if let date = episode.publishedAt {
                            Text(date.formatted(.dateTime.month(.abbreviated).day().year()).uppercased())
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        Text(episode.title).font(.title3.bold())
                        Text(episode.podcastTitle).font(.subheadline).foregroundStyle(Color.podcastsPurple)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        Haptics.tap()
                        engine.play(episode)
                    } label: {
                        Label(engine.currentEpisode?.id == episode.id && engine.isPlaying ? "Playing" : "Play",
                              systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Menu {
                        Button { engine.playNext(episode) } label: { Label("Play Next", systemImage: "text.insert") }
                        Button { engine.enqueue(episode) } label: { Label("Play Last", systemImage: "text.append") }
                        Button {
                            Task {
                                do { try await downloads.download(episode) } catch is CancellationError {} catch {
                                    ui.show(error: error, title: "Download Failed")
                                }
                            }
                        } label: { Label("Download", systemImage: "arrow.down.circle") }
                            .disabled(downloads.state(for: episode) != .notDownloaded)
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title2)
                    }
                }

                if !episode.summary.isEmpty {
                    Text(episode.summary).font(.body)
                }
            }
            .padding()
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}
