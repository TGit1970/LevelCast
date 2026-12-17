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
    let adSkip: AdSkipController
    let autoDownloader: AutoDownloader
    let ui = UIState()
    let feeds = FeedService()
    let catalog = CatalogService()

    @Published private(set) var isRefreshing = false
    private var lastRefresh: Date?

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
            sink: engine,
            detectionDefaults: isTesting ? nil : .standard
        )
        self.library = library
        self.downloads = downloads
        self.engine = engine
        self.loudness = loudness
        self.adSkip = AdSkipController(engine: engine, loudness: loudness)
        self.autoDownloader = AutoDownloader(library: library, downloads: downloads, loudness: loudness,
                                             defaults: isTesting ? UserDefaults(suiteName: "LevelCastTests")! : .standard)
        if isTesting { autoDownloader.isEnabled = false }

        // With Level Ads on, play the same downloaded copy that gets measured. Hosts that insert
        // ads dynamically serve different ads in every download, so a separate stream wouldn't line up.
        engine.localCopyPreparer = { [weak loudness, weak downloads] episode in
            guard let loudness, let downloads, loudness.settings.isEnabled else { return nil }
            return await downloads.preparePlaybackCopy(for: episode)
        }
        engine.$isPlayingLocalCopy
            .removeDuplicates()
            .sink { isLocal in loudness.playbackSourceChanged(isLocalCopy: isLocal) }
            .store(in: &cancellables)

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
    /// `startDownloads`: false in the short background refresh, which hands downloading to the
    /// longer background download task instead.
    func refreshAll(startDownloads: Bool = true) async {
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
        lastRefresh = Date()
        if startDownloads { autoDownloader.run() }    // new episodes: fetch and measure on Wi-Fi
    }

    /// Refreshes when the app comes back to the foreground, at most every 15 minutes.
    /// (Pull-to-refresh always refreshes.)
    func refreshIfStale(maxAge: TimeInterval = 15 * 60) async {
        if let lastRefresh, Date().timeIntervalSince(lastRefresh) < maxAge { return }
        await refreshAll()
    }
}
