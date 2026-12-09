import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    @State private var showAddFeed = false

    var body: some View {
        List {
            Section {
                row("Shows", icon: "square.stack.fill") { ShowsGridView() }
                row("Latest Episodes", icon: "clock.fill") {
                    EpisodeListView(title: "Latest Episodes", episodes: library.latestEpisodes(limit: 100))
                }
                row("Downloaded", icon: "arrow.down.circle.fill") {
                    EpisodeListView(title: "Downloaded",
                                    episodes: library.latestEpisodes(limit: 2000).filter { downloads.downloadedIDs.contains($0.id) })
                }
            }
            if !library.podcasts.isEmpty {
                Section {
                    ForEach(library.podcasts.prefix(10)) { podcast in
                        NavigationLink(value: podcast) {
                            HStack(spacing: 12) {
                                ArtworkView(url: podcast.artworkURL, size: 52, cornerRadius: 8)
                                VStack(alignment: .leading) {
                                    Text(podcast.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(podcast.author).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                Haptics.warning()
                                library.unfollow(podcast)
                            } label: { Label("Unfollow", systemImage: "minus.circle") }
                        }
                    }
                } header: {
                    Text("Recently Followed").font(.title3.bold()).foregroundStyle(.primary).textCase(nil)
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if library.podcasts.isEmpty {
                ContentUnavailableView("Your Library is Empty", systemImage: "rectangle.stack",
                                       description: Text("Shows you follow appear here."))
                    .offset(y: 60)
            }
        }
        .navigationTitle("Library")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAddFeed = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add show by URL")
            }
        }
        .refreshable { await env.refreshAll() }
        .sheet(isPresented: $showAddFeed) { AddFeedView() }
    }

    private func row<Destination: View>(_ title: String, icon: String, @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            Label { Text(title).font(.title3) } icon: { Image(systemName: icon).foregroundStyle(Color.podcastsPurple) }
                .padding(.vertical, 4)
        }
    }
}

struct ShowsGridView: View {
    @EnvironmentObject private var library: LibraryStore
    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 16)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(library.podcasts) { podcast in
                    NavigationLink(value: podcast) {
                        VStack(alignment: .leading, spacing: 6) {
                            ArtworkView(url: podcast.artworkURL, size: 160, cornerRadius: 12)
                            Text(podcast.title).font(.footnote.weight(.semibold)).lineLimit(1)
                            Text(podcast.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .navigationTitle("Shows")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct EpisodeListView: View {
    let title: String
    let episodes: [Episode]

    var body: some View {
        List(episodes) { EpisodeRow(episode: $0) }
            .listStyle(.plain)
            .overlay {
                if episodes.isEmpty {
                    ContentUnavailableView("No Episodes", systemImage: "tray")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
