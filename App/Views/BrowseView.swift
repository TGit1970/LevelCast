import SwiftUI

enum LoadState<Value> {
    case loading
    case loaded(Value)
    case failed(String)
}

struct BrowseView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var top: LoadState<[CatalogShow]> = .loading

    private struct Category: Identifiable {
        let name: String
        let icon: String
        var id: String { name }
    }

    private static let categories: [Category] = [
        Category(name: "News", icon: "newspaper.fill"), Category(name: "Comedy", icon: "face.smiling.fill"),
        Category(name: "True Crime", icon: "magnifyingglass"), Category(name: "Business", icon: "briefcase.fill"),
        Category(name: "Technology", icon: "cpu.fill"), Category(name: "Society & Culture", icon: "person.2.fill"),
        Category(name: "Health & Fitness", icon: "heart.fill"), Category(name: "Sports", icon: "sportscourt.fill"),
        Category(name: "Science", icon: "atom"), Category(name: "History", icon: "clock.arrow.circlepath"),
        Category(name: "Education", icon: "graduationcap.fill"), Category(name: "Music", icon: "music.note")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Top Shows").font(.title2.bold()).padding(.horizontal)
                    switch top {
                    case .loading:
                        ProgressView().frame(maxWidth: .infinity, minHeight: 180)
                    case .failed(let message):
                        LoadFailureView(message: message) { Task { await load() } }
                            .frame(minHeight: 220)
                    case .loaded(let shows):
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(shows) { show in
                                    if let podcast = show.podcast {
                                        NavigationLink(value: podcast) {
                                            VStack(alignment: .leading, spacing: 6) {
                                                ArtworkView(url: show.artworkURL, size: 150, cornerRadius: 12)
                                                Text(show.title).font(.footnote.weight(.semibold)).lineLimit(1)
                                                Text(show.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                            .frame(width: 150, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Categories").font(.title2.bold()).padding(.horizontal)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(Self.categories) { category in
                            NavigationLink {
                                CategoryResultsView(term: category.name)
                            } label: {
                                HStack {
                                    Image(systemName: category.icon).foregroundStyle(Color.podcastsPurple)
                                    Text(category.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Spacer()
                                }
                                .padding(12)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle("Browse")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        if case .loaded = top {} else { top = .loading }
        do {
            let shows = try await env.catalog.topShows(limit: 25)
            top = .loaded(shows)
        } catch is CancellationError {
            return
        } catch {
            top = .failed(error.localizedDescription)
        }
    }
}

struct CategoryResultsView: View {
    let term: String
    @EnvironmentObject private var env: AppEnvironment
    @State private var state: LoadState<[CatalogShow]> = .loading

    var body: some View {
        Group {
            switch state {
            case .loading:
                ProgressView()
            case .failed(let message):
                LoadFailureView(message: message) { Task { await load() } }
            case .loaded(let shows):
                CatalogList(shows: shows)
            }
        }
        .navigationTitle(term)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        state = .loading
        do { state = .loaded(try await env.catalog.search(term: term + " podcast")) }
        catch is CancellationError { return }
        catch { state = .failed(error.localizedDescription) }
    }
}

struct CatalogList: View {
    let shows: [CatalogShow]

    var body: some View {
        List(shows.filter { $0.podcast != nil }) { show in
            NavigationLink(value: show.podcast!) {
                HStack(spacing: 12) {
                    ArtworkView(url: show.artworkURL, size: 64, cornerRadius: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(show.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text(show.author).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        if let genre = show.genre {
                            Text(genre).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if shows.isEmpty { ContentUnavailableView.search }
        }
    }
}
