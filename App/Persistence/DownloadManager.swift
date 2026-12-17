import Combine
import CryptoKit
import Foundation

enum DownloadError: LocalizedError, Equatable {
    case network(String)
    case badStatus(Int)
    case fileSystem(String)

    var errorDescription: String? {
        switch self {
        case .network(let m): return "The download failed. \(m)"
        case .badStatus(let c): return "The server refused the download (\(c))."
        case .fileSystem(let m): return "The episode couldn't be saved. \(m)"
        }
    }
}

enum DownloadState: Equatable {
    case notDownloaded
    case downloading
    case downloaded
}

/// What the loudness pipeline needs from the file layer.
@MainActor
protocol AnalysisFileProviding: AnyObject {
    /// A local copy (user download or playback copy), if any.
    func localFileURL(for episode: Episode) -> URL?
    /// Runs `body` with a readable local file for the episode: the user's download if present,
    /// otherwise a playback copy (downloaded now if needed, and kept so playback uses the same bytes).
    func withAnalysisFile<T>(for episode: Episode, _ body: (URL) async throws -> T) async throws -> T
    /// Key under which a loudness profile of this episode is stored. Many hosts insert different
    /// ads into every download, so a profile is only valid for the exact file it was measured on:
    /// `analysedFile` (or the current local copy when nil). Nil when there is no local copy.
    func profileKey(for episode: Episode, analysedFile: URL?) -> String?
}

extension AnalysisFileProviding {
    func profileKey(for episode: Episode, analysedFile: URL?) -> String? { episode.id }
}

@MainActor
final class DownloadManager: ObservableObject, AnalysisFileProviding {
    @Published private(set) var downloadedIDs: Set<String>
    @Published private(set) var inFlightIDs: Set<String> = []

    private let session: URLSession
    private let directory: URL
    private let tempDirectory: URL
    private let defaults: UserDefaults
    /// Playback copies: downloaded for measuring and kept, so what plays is what was measured.
    static let maxPlaybackCopies = 15
    private var copyTasks: [String: Task<URL, Error>] = [:]
    private static let indexKey = "downloads.index.v1"
    /// episode id → file name inside `directory`
    private var index: [String: String]

    init(session: URLSession = .shared,
         directory: URL? = nil,
         tempDirectory: URL? = nil,
         defaults: UserDefaults = .standard) {
        let fm = FileManager.default
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        // Resolve everything into locals first so no stored property is read before all are initialised.
        var downloadsDir = directory ?? support.appendingPathComponent("Downloads", isDirectory: true)
        let caches = (try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        let analysisDir = tempDirectory ?? caches.appendingPathComponent("PlaybackCopies", isDirectory: true)
        // Copies from older builds were deleted after measuring; nothing to migrate.
        try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent("AnalysisCopies", isDirectory: true))

        let saved = defaults.dictionary(forKey: Self.indexKey) as? [String: String] ?? [:]
        // Drop index entries whose files disappeared (user cleared storage, OS purge, …).
        let valid = saved.filter { fm.fileExists(atPath: downloadsDir.appendingPathComponent($0.value).path) }

        self.session = session
        self.directory = downloadsDir
        self.tempDirectory = analysisDir
        self.defaults = defaults
        self.index = valid
        self.downloadedIDs = Set(valid.keys)

        try? fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: analysisDir, withIntermediateDirectories: true)
        // Downloads can be re-fetched, so keep them out of iCloud/iTunes backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? downloadsDir.setResourceValues(values)
    }

    // MARK: Queries

    func state(for episode: Episode) -> DownloadState {
        if downloadedIDs.contains(episode.id) { return .downloaded }
        if inFlightIDs.contains(episode.id) { return .downloading }
        return .notDownloaded
    }

    func localFileURL(for episode: Episode) -> URL? {
        if let name = index[episode.id] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let copy = tempDirectory.appendingPathComponent(Self.fileName(for: episode))
        return FileManager.default.fileExists(atPath: copy.path) ? copy : nil
    }

    func profileKey(for episode: Episode, analysedFile: URL?) -> String? {
        guard let file = analysedFile ?? localFileURL(for: episode),
              let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
        else { return nil }
        return "\(episode.id)#\(size.int64Value)"
    }

    /// A local copy to play and measure: the user's download, an existing playback copy, or a
    /// new playback copy (one shared download however many callers ask). Nil if it can't be fetched.
    func preparePlaybackCopy(for episode: Episode) async -> URL? {
        try? await playbackCopy(for: episode)
    }

    private func playbackCopy(for episode: Episode) async throws -> URL {
        if let local = localFileURL(for: episode) { return local }
        if let running = copyTasks[episode.id] { return try await running.value }
        let destination = tempDirectory.appendingPathComponent(Self.fileName(for: episode))
        let task = Task { @MainActor [weak self] () -> URL in
            guard let self else { throw CancellationError() }
            try await self.fetch(episode.audioURL, to: destination)
            self.prunePlaybackCopies(keeping: destination)
            return destination
        }
        copyTasks[episode.id] = task
        defer { copyTasks[episode.id] = nil }
        return try await task.value
    }

    private func prunePlaybackCopies(keeping: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: tempDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let dated = files.filter { $0 != keeping }.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in dated.dropFirst(Self.maxPlaybackCopies - 1) { try? fm.removeItem(at: url) }
    }

    // MARK: Actions

    func download(_ episode: Episode) async throws {
        guard state(for: episode) == .notDownloaded else { return }
        inFlightIDs.insert(episode.id)
        defer { inFlightIDs.remove(episode.id) }

        let name = Self.fileName(for: episode)
        let destination = directory.appendingPathComponent(name)
        let copy = tempDirectory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: copy.path) {
            // Keep the very bytes already played and measured (ads included), so the saved
            // loudness measurement stays valid.
            do { try FileManager.default.moveItem(at: copy, to: destination) }
            catch { throw DownloadError.fileSystem(error.localizedDescription) }
        } else {
            try await fetch(episode.audioURL, to: destination)
        }
        index[episode.id] = name
        downloadedIDs.insert(episode.id)
        defaults.set(index, forKey: Self.indexKey)
    }

    func remove(_ episode: Episode) {
        if let name = index[episode.id] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        index[episode.id] = nil
        downloadedIDs.remove(episode.id)
        defaults.set(index, forKey: Self.indexKey)
    }

    func withAnalysisFile<T>(for episode: Episode, _ body: (URL) async throws -> T) async throws -> T {
        try await body(try await playbackCopy(for: episode))
    }

    // MARK: Internals

    private func fetch(_ url: URL, to destination: URL) async throws {
        let downloaded: URL
        let response: URLResponse
        do {
            (downloaded, response) = try await session.download(from: url)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DownloadError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: downloaded)
            throw DownloadError.badStatus(http.statusCode)
        }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: downloaded, to: destination)
        } catch {
            throw DownloadError.fileSystem(error.localizedDescription)
        }
    }

    nonisolated static func fileName(for episode: Episode) -> String {
        let known = ["mp3", "m4a", "aac", "wav", "mp4", "m4b", "flac", "ogg"]
        let ext = episode.audioURL.pathExtension.lowercased()
        return StableHash.hex(episode.id) + "." + (known.contains(ext) ? ext : "mp3")
    }
}

enum StableHash {
    /// First 16 hex chars of SHA-256: stable across launches (unlike `hashValue`), safe as a file name.
    static func hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
