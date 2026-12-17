import Combine
import Foundation
import Network

/// Downloads and measures the latest episode of each followed show — only that one, never a
/// backlog — on Wi-Fi (and cellular if allowed), so it starts instantly with its ads already found.
/// Skipped when that episode is already played or on the phone. Runs after each feed refresh
/// (launch, pull-to-refresh, returning to the app) and from the background download task.
@MainActor
final class AutoDownloader: ObservableObject {
    static let enabledDefaultsKey = "autoDownload.enabled"
    /// A show's latest episode is only fetched if it came out this recently (inactive shows are left alone).
    static let maxAge: TimeInterval = 7 * 24 * 3600
    /// Safety limit only (one per show, so normally the number of shows followed); keeps
    /// room in the playback-copy cache for what you're listening to.
    static let maxPerRun = DownloadManager.maxPlaybackCopies - 3

    @Published var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Self.enabledDefaultsKey)
            if isEnabled { run() }
        }
    }
    static let cellularDefaultsKey = "autoDownload.allowCellular"
    /// Also download on cellular (and personal hotspots). Low Data Mode always blocks it.
    @Published var allowsCellular: Bool {
        didSet {
            defaults.set(allowsCellular, forKey: Self.cellularDefaultsKey)
            if networkAllows { run() }
        }
    }
    /// The current connection: online, metered (cellular/hotspot), Low Data Mode.
    private var online = false
    private var expensive = false
    private var constrained = false
    /// True once the network monitor has reported at least once (it starts unknown).
    private var networkKnown = false

    /// Whether the current connection may be used for automatic downloads.
    var networkAllows: Bool {
        online && !constrained && (allowsCellular || !expensive)
    }
    /// "Downloading 2 of 5…" while working, nil otherwise.
    @Published private(set) var activity: String?

    private let library: LibraryStore
    private let downloads: DownloadManager
    private let loudness: LoudnessController
    private let defaults: UserDefaults
    private let monitor = NWPathMonitor()
    private var task: Task<Void, Never>?

    init(library: LibraryStore, downloads: DownloadManager, loudness: LoudnessController, defaults: UserDefaults = .standard) {
        self.library = library
        self.downloads = downloads
        self.loudness = loudness
        self.defaults = defaults
        self.isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
        self.allowsCellular = defaults.object(forKey: Self.cellularDefaultsKey) as? Bool ?? true

        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let expensive = path.isExpensive        // cellular or a personal hotspot
            let constrained = path.isConstrained    // Low Data Mode
            Task { @MainActor in
                guard let self else { return }
                let before = self.networkKnown && self.networkAllows
                self.networkKnown = true
                self.online = online
                self.expensive = expensive
                self.constrained = constrained
                if self.networkAllows, !before { self.run() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "LevelCast.AutoDownloader.network"))
    }

    deinit { monitor.cancel() }

    /// The episodes that would be fetched now, newest first.
    func candidates(now: Date = Date()) -> [Episode] {
        library.podcasts.compactMap { podcast -> Episode? in
            // The show's latest episode only (not the latest *unplayed* one: if you've played
            // the latest, nothing older is fetched).
            guard let latest = library.episodes(for: podcast)
                .max(by: { ($0.publishedAt ?? .distantPast) < ($1.publishedAt ?? .distantPast) }),
                  (latest.publishedAt ?? .distantPast) > now.addingTimeInterval(-Self.maxAge)
            else { return nil }
            return latest
        }
        .filter { !library.progress(for: $0.id).isPlayed && downloads.localFileURL(for: $0) == nil }
        .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        .prefix(Self.maxPerRun)
        .map { $0 }
    }

    /// For the background download task: runs a full pass (or joins the one already running)
    /// and returns true if it got through every episode.
    func runToCompletion() async -> Bool {
        // Woken in the background, the network monitor needs a moment to report.
        for _ in 0..<30 where !networkKnown {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard isEnabled, networkAllows else { return false }
        run()
        if let task { await task.value }
        return !Task.isCancelled && candidates().isEmpty
    }

    func cancel() {
        task?.cancel()
        task = nil
        activity = nil
    }

    /// Starts a pass if enabled, on an allowed connection and not already running.
    func run() {
        guard isEnabled, networkAllows, task == nil else { return }
        let episodes = candidates()
        guard !episodes.isEmpty else { return }
        task = Task { [weak self] in
            guard let self else { return }
            for (i, episode) in episodes.enumerated() {
                guard !Task.isCancelled, self.isEnabled, self.networkAllows else { break }
                self.activity = "Downloading \(i + 1) of \(episodes.count): \(episode.podcastTitle)"
                guard await self.downloads.preparePlaybackCopy(for: episode) != nil else { continue }
                self.activity = "Finding ads \(i + 1) of \(episodes.count): \(episode.podcastTitle)"
                await self.loudness.measureAhead(episode)
            }
            self.activity = nil
            self.task = nil
        }
    }
}
