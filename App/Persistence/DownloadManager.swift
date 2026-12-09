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
    /// A permanent local copy (user download), if any.
    func localFileURL(for episode: Episode) -> URL?
    /// Runs `body` with a readable local file for the episode: the user's download if present,
    /// otherwise a temporary copy that is deleted afterwards.
    func withAnalysisFile<T>(for episode: Episode, _ body: (URL) async throws -> T) async throws -> T
}

@MainActor
final class DownloadManager: ObservableObject, AnalysisFileProviding {
    @Published private(set) var downloadedIDs: Set<String>
    @Published private(set) var inFlightIDs: Set<String> = []

    private let session: URLSession
    private let directory: URL
    private let tempDirectory: URL
    private let defaults: UserDefaults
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
        let analysisDir = tempDirectory ?? fm.temporaryDirectory.appendingPathComponent("AnalysisCopies", isDirectory: true)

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
        guard let name = index[episode.id] else { return nil }
        let url = directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Actions

    func download(_ episode: Episode) async throws {
        guard state(for: episode) == .notDownloaded else { return }
        inFlightIDs.insert(episode.id)
        defer { inFlightIDs.remove(episode.id) }

        let name = Self.fileName(for: episode)
        let destination = directory.appendingPathComponent(name)
        try await fetch(episode.audioURL, to: destination)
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
        if let local = localFileURL(for: episode) {
            return try await body(local)
        }
        let temp = tempDirectory.appendingPathComponent(Self.fileName(for: episode))
        try await fetch(episode.audioURL, to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        return try await body(temp)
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
