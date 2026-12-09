import SwiftUI

struct ListenNowView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var engine: PlaybackEngine
    @EnvironmentObject private var library: LibraryStore
    @State private var showAddFeed = false

    var body: some View {
        let latest = library.latestEpisodes(limit: 40).filter { !library.progress(for: $0.id).isPlayed && $0.id != engine.currentEpisode?.id }

        Group {
            if library.podcasts.isEmpty && engine.queue.isEmpty {
                ContentUnavailableView {
                    Label("Nothing to Listen To Yet", systemImage: "headphones")
                } description: {
                    Text("Follow shows from Browse or Search, or add any show with its RSS feed address.")
                } actions: {
                    Button("Add Show by URL") { showAddFeed = true }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    if !engine.queue.isEmpty {
                        Section {
                            ForEach(engine.queue) { EpisodeRow(episode: $0) }
                                .onDelete { engine.removeFromQueue(at: $0) }
                        } header: { sectionHeader("Up Next") }
                    }
                    if !latest.isEmpty {
                        Section {
                            ForEach(latest.prefix(25)) { EpisodeRow(episode: $0) }
                        } header: { sectionHeader("Latest Episodes") }
                    }
                }
                .listStyle(.plain)
                .refreshable { await env.refreshAll() }
            }
        }
        .navigationTitle("Listen Now")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAddFeed = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add show by URL")
            }
        }
        .sheet(isPresented: $showAddFeed) { AddFeedView() }
        .task { await env.refreshAll() }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.title3.bold()).foregroundStyle(.primary).textCase(nil)
    }
}
