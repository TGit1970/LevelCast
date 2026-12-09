import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var ui: UIState
    @State private var query = ""
    @State private var state: LoadState<[CatalogShow]>?
    @State private var isAddingURL = false

    var body: some View {
        List {
            if looksLikeFeedURL {
                Button {
                    Task { await addTypedURL() }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "dot.radiowaves.up.forward")
                            .font(.title2).foregroundStyle(Color.podcastsPurple).frame(width: 44)
                        VStack(alignment: .leading) {
                            Text("Add show from RSS feed").font(.subheadline.weight(.semibold))
                            Text(query).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if isAddingURL { ProgressView() }
                    }
                }
                .disabled(isAddingURL)
            }

            switch state {
            case .none:
                EmptyView()
            case .loading:
                HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden)
            case .failed(let message):
                LoadFailureView(message: message) { Task { await search() } }
                    .listRowSeparator(.hidden)
            case .loaded(let shows):
                ForEach(shows.filter { $0.podcast != nil }) { show in
                    NavigationLink(value: show.podcast!) {
                        HStack(spacing: 12) {
                            ArtworkView(url: show.artworkURL, size: 64, cornerRadius: 10)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(show.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text(show.author).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if state == nil, !looksLikeFeedURL {
                ContentUnavailableView("Search Podcasts", systemImage: "magnifyingglass",
                                       description: Text("Find shows by name, or paste an RSS feed address."))
            } else if case .loaded(let shows) = state, shows.isEmpty, !looksLikeFeedURL {
                ContentUnavailableView.search(text: query)
            }
        }
        .navigationTitle("Search")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Shows and RSS URLs")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        // Debounced: restarts on every keystroke, and the sleep is cancelled with the old task.
        .task(id: query) { await debouncedSearch() }
    }

    private var looksLikeFeedURL: Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, !q.contains(" ") else { return false }
        return q.contains("://") || (q.contains(".") && q.contains("/")) || q.hasPrefix("feed:")
    }

    private func debouncedSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { state = nil; return }
        guard !looksLikeFeedURL else { state = nil; return }
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard !Task.isCancelled else { return }
        await search()
    }

    private func search() async {
        state = .loading
        do {
            state = .loaded(try await env.catalog.search(term: query))
        } catch is CancellationError {
            return
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func addTypedURL() async {
        isAddingURL = true
        defer { isAddingURL = false }
        do {
            try await env.addFeed(from: query)
            Haptics.success()
            query = ""
        } catch is CancellationError {
            return
        } catch {
            Haptics.warning()
            ui.show(error: error, title: "Couldn't Add Show")
        }
    }
}
