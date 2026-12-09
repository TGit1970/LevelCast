import Foundation
import LoudnessKit
import XCTest
@testable import LevelCast

// MARK: - Fixtures

enum Fixtures {
    static func episode(_ n: Int = 1, duration: TimeInterval? = 100) -> Episode {
        Episode(
            id: "ep-\(n)",
            podcastID: "https://example.com/feed.xml",
            podcastTitle: "Test Show",
            title: "Episode \(n)",
            summary: "",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(n) * 86_400),
            duration: duration,
            audioURL: URL(string: "https://example.com/ep\(n).mp3")!,
            chaptersURL: nil,
            artworkURL: nil
        )
    }

    static let feedURL = URL(string: "https://example.com/feed.xml")!

    /// Profile of `total` seconds: the show at `show` LUFS with an ad range at `ad` LUFS.
    static func profile(show: Double = -24, ad: Double = -16, adRange: Range<Double> = 30..<40, total: Double = 60) -> LoudnessProfile {
        let hop = 0.1
        let count = Int(total / hop)
        let energies = (0..<count).map { i -> Double in
            let t = Double(i) / 10      // exact for multiples of 0.1 s, so range edges are unambiguous
            return LoudnessMath.energy(fromLUFS: adRange.contains(t) ? ad : show)
        }
        return LoudnessProfile(sampleRate: 48_000, hopDuration: hop, hopEnergies: energies)
    }
}

/// Polls until `condition` holds (async work on the main actor needs a few run-loop turns).
@MainActor
func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline {
            XCTFail("Timed out waiting for condition", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

// MARK: - Playback fakes

@MainActor
final class MockBackend: PlayerBackend {
    var onEvent: ((PlayerBackendEvent) -> Void)?
    var currentTime: TimeInterval = 0

    private(set) var loads: [(url: URL, start: TimeInterval)] = []
    private(set) var playRates: [Float] = []
    private(set) var pauseCount = 0
    private(set) var seeks: [TimeInterval] = []
    private(set) var envelopes: [GainEnvelope?] = []
    private(set) var unloadCount = 0

    func load(url: URL, startPosition: TimeInterval) { loads.append((url, startPosition)) }
    func play(rate: Float) { playRates.append(rate) }
    func pause() { pauseCount += 1 }
    func seek(to time: TimeInterval) { seeks.append(time) }
    func setGainEnvelope(_ envelope: GainEnvelope?) { envelopes.append(envelope) }
    func unload() { unloadCount += 1 }

    func emit(_ event: PlayerBackendEvent) { onEvent?(event) }
}

@MainActor
final class MockSystem: SystemPlaybackIntegration {
    var onRemoteCommand: ((RemoteCommand) -> Void)?
    var onSessionEvent: ((SessionEvent) -> Void)?
    var activationError: Error?
    private(set) var activations = 0
    private(set) var nowPlaying: [NowPlayingMetadata?] = []

    var lastMetadata: NowPlayingMetadata? { nowPlaying.last ?? nil }

    func activateSession() throws {
        activations += 1
        if let activationError { throw activationError }
    }
    func deactivateSession() {}
    func updateNowPlaying(_ metadata: NowPlayingMetadata?) { nowPlaying.append(metadata) }
}

@MainActor
final class MemoryPlaybackStore: PlaybackStateStoring, ManualMarksStoring {
    var progressByID: [String: EpisodeProgress] = [:]
    var queue: [Episode] = []
    var marksByID: [String: ManualAdMarks] = [:]

    func progress(for episodeID: String) -> EpisodeProgress { progressByID[episodeID] ?? EpisodeProgress() }
    func savePosition(_ position: TimeInterval, for episode: Episode) {
        var p = progress(for: episode.id); p.position = position; progressByID[episode.id] = p
    }
    func setPlayed(_ played: Bool, for episode: Episode) {
        var p = progress(for: episode.id); p.isPlayed = played; if played { p.position = 0 }; progressByID[episode.id] = p
    }
    func loadQueue() -> [Episode] { queue }
    func saveQueue(_ queue: [Episode]) { self.queue = queue }
    func marks(for episodeID: String) -> ManualAdMarks { marksByID[episodeID] ?? ManualAdMarks() }
    func saveMarks(_ marks: ManualAdMarks, for episodeID: String) { marksByID[episodeID] = marks }
}

// MARK: - Network fake

struct StubFetcher: HTTPFetching {
    var handler: (URLRequest) throws -> (Data, URLResponse)

    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try handler(request)
    }

    static func response(_ url: URL, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    static func ok(_ data: Data) -> StubFetcher {
        StubFetcher { req in (data, response(req.url!)) }
    }

    static func failing(_ error: Error) -> StubFetcher {
        StubFetcher { _ in throw error }
    }
}
