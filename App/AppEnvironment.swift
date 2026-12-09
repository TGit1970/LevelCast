import Combine
import Foundation
import SwiftUI

/// UI-level state shared across tabs.
@MainActor
final class UIState: ObservableObject {
    struct AlertItem: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    @Published var isNowPlayingPresented = false
    @Published var alert: AlertItem?

    func show(error: Error, title: String = "Something Went Wrong") {
        alert = AlertItem(title: title, message: error.localizedDescription)
    }
}

/// Composition root. Everything is constructed here so views and tests never reach for singletons.
@MainActor
final class AppEnvironment: ObservableObject {
    let library: LibraryStore
    let downloads: DownloadManager
    let engine: PlaybackEngine
    let loudness: LoudnessController
    let ui = UIState()
    let feeds = FeedService()
    let catalog = CatalogService()

    @Published private(set) var isRefreshing = false

    private var cancellables = Set<AnyCancellable>()

    init() {
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let library = LibraryStore(fileURL: isTesting ? nil : LibraryStore.defaultFileURL())
        let downloads = DownloadManager()
        let engine = PlaybackEngine(
            backend: AVPlayerBackend(),
            system: MediaSessionController(),
            store: library
        )
        engine.localURLResolver = { downloads.localFileURL(for: $0) }
        let loudness = LoudnessController(
            analyzer: AVAssetReaderEpisodeAnalyzer(),
            files: downloads,
            profiles: FileLoudnessProfileStore(),
            chapters: ChapterService(),
            marksStore: library,
            settingsStore: UserDefaultsLoudnessSettingsStore(),
            sink: engine
        )
        self.library = library
        self.downloads = downloads
        self.engine = engine
        self.loudness = loudness

        // Keep the loudness pipeline in step with what is playing.
        engine.$currentEpisode
            .removeDuplicates { $0?.id == $1?.id }
            .sink { episode in loudness.episodeChanged(episode) }
            .store(in: &cancellables)

        engine.$duration
            .removeDuplicates()
            .sink { duration in loudness.durationChanged(duration) }
            .store(in: &cancellables)

        library.$recoveryMessage
            .compactMap { $0 }
            .sink { [ui] message in ui.alert = .init(title: "Library Restored", message: message) }
            .store(in: &cancellables)
    }

    // MARK: Feed operations

    /// Fetches and subscribes to a feed typed or pasted by the user.
    @discardableResult
    func addFeed(from input: String) async throws -> ParsedFeed {
        let feed = try await feeds.loadFeed(from: input)
        library.follow(feed)
        return feed
    }

    /// Refreshes every followed show in parallel. One failing feed never blocks the others.
    func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let service = feeds
        let urls = library.podcasts.map(\.feedURL)
        await withTaskGroup(of: ParsedFeed?.self) { group in
            for url in urls {
                group.addTask { try? await service.loadFeed(from: url) }
            }
            for await feed in group {
                if let feed { library.updateFeed(feed) }
            }
        }
    }
}
