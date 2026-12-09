import Combine
import Foundation
import LoudnessKit

/// Everything the engine needs to persist about listening state.
@MainActor
protocol PlaybackStateStoring: AnyObject {
    func progress(for episodeID: String) -> EpisodeProgress
    func savePosition(_ position: TimeInterval, for episode: Episode)
    func setPlayed(_ played: Bool, for episode: Episode)
    func loadQueue() -> [Episode]
    func saveQueue(_ queue: [Episode])
}

@MainActor
protocol ManualMarksStoring: AnyObject {
    func marks(for episodeID: String) -> ManualAdMarks
    func saveMarks(_ marks: ManualAdMarks, for episodeID: String)
}

struct LibrarySnapshot: Codable, Equatable {
    var podcasts: [Podcast] = []
    var episodes: [String: [Episode]] = [:]
    var progress: [String: EpisodeProgress] = [:]
    var queue: [Episode] = []
    var manualMarks: [String: ManualAdMarks] = [:]

    init() {}

    // Tolerant decoding so adding a field never invalidates an existing library.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        podcasts = try c.decodeIfPresent([Podcast].self, forKey: .podcasts) ?? []
        episodes = try c.decodeIfPresent([String: [Episode]].self, forKey: .episodes) ?? [:]
        progress = try c.decodeIfPresent([String: EpisodeProgress].self, forKey: .progress) ?? [:]
        queue = try c.decodeIfPresent([Episode].self, forKey: .queue) ?? []
        manualMarks = try c.decodeIfPresent([String: ManualAdMarks].self, forKey: .manualMarks) ?? [:]
    }
}

@MainActor
final class LibraryStore: ObservableObject, PlaybackStateStoring, ManualMarksStoring {
    static let maxEpisodesPerShow = 500

    @Published private(set) var snapshot = LibrarySnapshot()
    /// Set if the saved library was unreadable and was set aside; shown once to the user.
    @Published var recoveryMessage: String?

    private let fileURL: URL?
    private var saveTask: Task<Void, Never>?

    /// Pass nil for an in-memory store (previews, tests).
    init(fileURL: URL?) {
        self.fileURL = fileURL
        load()
    }

    static func defaultFileURL() -> URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("library.json")
    }

    // MARK: Persistence

    private func load() {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            snapshot = try JSONDecoder.library.decode(LibrarySnapshot.self, from: data)
        } catch {
            // Keep the broken file for diagnosis instead of overwriting the user's data with an empty library.
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = fileURL.deletingLastPathComponent().appendingPathComponent("library.corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            snapshot = LibrarySnapshot()
            recoveryMessage = "Your library file couldn't be read, so LevelCast started fresh. The old file was kept."
        }
    }

    /// Writes immediately. Used on backgrounding and in tests.
    func saveNow() {
        saveTask?.cancel()
        guard let fileURL else { return }
        do {
            let data = try JSONEncoder.library.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Disk full / permissions: nothing sensible to do except keep running in memory.
            NSLog("LibraryStore save failed: \(error.localizedDescription)")
        }
    }

    private func scheduleSave() {
        guard fileURL != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func mutate(_ change: (inout LibrarySnapshot) -> Void) {
        change(&snapshot)
        scheduleSave()
    }

    // MARK: Subscriptions

    var podcasts: [Podcast] { snapshot.podcasts }

    func isFollowing(_ podcast: Podcast) -> Bool {
        snapshot.podcasts.contains { $0.id == podcast.id }
    }

    func follow(_ feed: ParsedFeed) {
        mutate { s in
            if let i = s.podcasts.firstIndex(where: { $0.id == feed.podcast.id }) {
                s.podcasts[i] = feed.podcast
            } else {
                s.podcasts.insert(feed.podcast, at: 0)
            }
            s.episodes[feed.podcast.id] = Self.trimmed(feed.episodes)
        }
    }

    func unfollow(_ podcast: Podcast) {
        mutate { s in
            s.podcasts.removeAll { $0.id == podcast.id }
            s.episodes[podcast.id] = nil
        }
    }

    func updateFeed(_ feed: ParsedFeed) {
        guard isFollowing(feed.podcast) else { return }
        follow(feed)
    }

    func episodes(for podcast: Podcast) -> [Episode] {
        snapshot.episodes[podcast.id] ?? []
    }

    func latestEpisodes(limit: Int = 50) -> [Episode] {
        let all = snapshot.episodes.values.flatMap { $0 }
        return Array(all.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }.prefix(limit))
    }

    func podcast(for episode: Episode) -> Podcast? {
        snapshot.podcasts.first { $0.id == episode.podcastID }
    }

    private static func trimmed(_ episodes: [Episode]) -> [Episode] {
        let sorted = episodes.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        return Array(sorted.prefix(maxEpisodesPerShow))
    }

    // MARK: PlaybackStateStoring

    func progress(for episodeID: String) -> EpisodeProgress {
        snapshot.progress[episodeID] ?? EpisodeProgress()
    }

    func savePosition(_ position: TimeInterval, for episode: Episode) {
        mutate { s in
            var p = s.progress[episode.id] ?? EpisodeProgress()
            p.position = max(0, position)
            p.lastPlayedAt = Date()
            s.progress[episode.id] = p
        }
    }

    func setPlayed(_ played: Bool, for episode: Episode) {
        mutate { s in
            var p = s.progress[episode.id] ?? EpisodeProgress()
            p.isPlayed = played
            if played { p.position = 0 }
            s.progress[episode.id] = p
        }
    }

    func loadQueue() -> [Episode] { snapshot.queue }

    func saveQueue(_ queue: [Episode]) {
        mutate { $0.queue = queue }
    }

    // MARK: ManualMarksStoring

    func marks(for episodeID: String) -> ManualAdMarks {
        snapshot.manualMarks[episodeID] ?? ManualAdMarks()
    }

    func saveMarks(_ marks: ManualAdMarks, for episodeID: String) {
        mutate { $0.manualMarks[episodeID] = marks.segments.isEmpty && !marks.hasOpenMark ? nil : marks }
    }
}

extension JSONEncoder {
    static var library: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var library: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
