import AVFoundation
import LoudnessKit
import XCTest
@testable import LevelCast

@MainActor
final class LibraryStoreTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL { directory.appendingPathComponent("library.json") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func feed(episodes: Int = 2) -> ParsedFeed {
        let podcast = Podcast(feedURL: Fixtures.feedURL, title: "Test Show", author: "Me", summary: "", artworkURL: nil)
        return ParsedFeed(podcast: podcast, episodes: (1...episodes).map { Fixtures.episode($0) })
    }

    func testFollowAndUnfollow() {
        let store = LibraryStore(fileURL: nil)
        let parsed = feed()
        XCTAssertFalse(store.isFollowing(parsed.podcast))

        store.follow(parsed)
        XCTAssertTrue(store.isFollowing(parsed.podcast))
        XCTAssertEqual(store.episodes(for: parsed.podcast).count, 2)

        store.unfollow(parsed.podcast)
        XCTAssertFalse(store.isFollowing(parsed.podcast))
        XCTAssertTrue(store.episodes(for: parsed.podcast).isEmpty)
    }

    func testFollowingTwiceDoesNotDuplicate() {
        let store = LibraryStore(fileURL: nil)
        store.follow(feed())
        store.follow(feed(episodes: 3))
        XCTAssertEqual(store.podcasts.count, 1)
        XCTAssertEqual(store.episodes(for: feed().podcast).count, 3)
    }

    func testRefreshOfUnfollowedShowIsIgnored() {
        let store = LibraryStore(fileURL: nil)
        store.updateFeed(feed())
        XCTAssertTrue(store.podcasts.isEmpty)
    }

    func testEpisodesAreCappedPerShow() {
        let store = LibraryStore(fileURL: nil)
        let big = feed(episodes: LibraryStore.maxEpisodesPerShow + 50)
        store.follow(big)
        XCTAssertEqual(store.episodes(for: big.podcast).count, LibraryStore.maxEpisodesPerShow)
    }

    func testLatestEpisodesAreNewestFirst() {
        let store = LibraryStore(fileURL: nil)
        store.follow(feed(episodes: 3))
        XCTAssertEqual(store.latestEpisodes(limit: 2).map(\.id), ["ep-3", "ep-2"])
    }

    func testProgressAndPlayedState() {
        let store = LibraryStore(fileURL: nil)
        let ep = Fixtures.episode(1)
        store.savePosition(120, for: ep)
        XCTAssertEqual(store.progress(for: ep.id).position, 120)
        store.setPlayed(true, for: ep)
        XCTAssertTrue(store.progress(for: ep.id).isPlayed)
        XCTAssertEqual(store.progress(for: ep.id).position, 0)
    }

    func testEverythingSurvivesARelaunch() {
        let ep = Fixtures.episode(1)
        var marks = ManualAdMarks()
        marks.addAd(from: 30, to: 40)

        let first = LibraryStore(fileURL: fileURL)
        first.follow(feed())
        first.savePosition(77, for: ep)
        first.saveQueue([Fixtures.episode(2)])
        first.saveMarks(marks, for: ep.id)
        first.saveNow()

        let second = LibraryStore(fileURL: fileURL)
        XCTAssertEqual(second.podcasts.count, 1)
        XCTAssertEqual(second.progress(for: ep.id).position, 77)
        XCTAssertEqual(second.loadQueue().map(\.id), ["ep-2"])
        XCTAssertEqual(second.marks(for: ep.id).segments, marks.segments)
        XCTAssertNil(second.recoveryMessage)
    }

    func testCorruptFileIsSetAsideNotOverwritten() throws {
        try Data("{ this is not json".utf8).write(to: fileURL)

        let store = LibraryStore(fileURL: fileURL)
        XCTAssertTrue(store.podcasts.isEmpty, "starts fresh")
        XCTAssertNotNil(store.recoveryMessage, "user is told")

        let backups = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("library.corrupt-") }
        XCTAssertEqual(backups.count, 1, "the unreadable file is preserved for recovery")
    }

    func testLibraryFileFromAnOlderVersionStillLoads() throws {
        // A file written before queue/manualMarks existed.
        let json = #"{"podcasts":[],"episodes":{},"progress":{"ep-1":{"position":5,"isPlayed":false}}}"#
        try Data(json.utf8).write(to: fileURL)
        let store = LibraryStore(fileURL: fileURL)
        XCTAssertEqual(store.progress(for: "ep-1").position, 5)
        XCTAssertNil(store.recoveryMessage)
    }

    func testClearedMarksAreRemovedFromStorage() {
        let store = LibraryStore(fileURL: nil)
        var marks = ManualAdMarks()
        marks.addAd(from: 1, to: 20)
        store.saveMarks(marks, for: "ep-1")
        marks.removeAll()
        store.saveMarks(marks, for: "ep-1")
        XCTAssertTrue(store.snapshot.manualMarks.isEmpty)
    }
}

final class PlaybackErrorTests: XCTestCase {
    func testConnectivityErrorsAreRetryableNetworkErrors() {
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost] {
            let error = NSError(domain: NSURLErrorDomain, code: code)
            let mapped = PlaybackError.from(error)
            guard case .network = mapped else { return XCTFail("\(code) → \(mapped)") }
            XCTAssertTrue(mapped.isRetryable)
        }
    }

    func testMissingFileIsNotRetryable() {
        let mapped = PlaybackError.from(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
        guard case .mediaUnavailable = mapped else { return XCTFail("\(mapped)") }
        XCTAssertFalse(mapped.isRetryable)
    }

    func testUnderlyingErrorsAreInspected() {
        // AVFoundation wraps the URL error: "Cannot Open" → underlying "offline".
        let underlying = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let wrapper = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: underlying])
        guard case .network = PlaybackError.from(wrapper) else { return XCTFail() }
    }

    func testUndecodableAudioIsUnsupportedFormat() {
        let error = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue)
        XCTAssertEqual(PlaybackError.from(error), .unsupportedFormat)
    }

    func testUnknownAndNilErrorsStillProduceAMessage() {
        XCTAssertFalse(PlaybackError.from(nil).errorDescription?.isEmpty ?? true)
        let mapped = PlaybackError.from(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "weird"]))
        XCTAssertEqual(mapped, .unknown("weird"))
        XCTAssertFalse(mapped.isRetryable)
    }

    func testEveryCaseHasUserFacingText() {
        let all: [PlaybackError] = [.network("x"), .mediaUnavailable("x"), .unsupportedFormat, .audioSession("x"), .unknown("")]
        for e in all { XCTAssertFalse(e.errorDescription?.isEmpty ?? true, "\(e)") }
    }
}

final class DownloadNamingTests: XCTestCase {
    func testFileNamesAreStableAndKeepKnownExtensions() {
        let ep = Fixtures.episode(1)
        XCTAssertEqual(DownloadManager.fileName(for: ep), DownloadManager.fileName(for: ep))
        XCTAssertTrue(DownloadManager.fileName(for: ep).hasSuffix(".mp3"))

        let m4a = Episode(id: ep.id, podcastID: ep.podcastID, podcastTitle: ep.podcastTitle, title: ep.title, summary: "",
                      publishedAt: nil, duration: nil, audioURL: URL(string: "https://x.example/a.M4A?token=1")!,
                      chaptersURL: nil, artworkURL: nil)
        XCTAssertTrue(DownloadManager.fileName(for: m4a).hasSuffix(".m4a"))

        let odd = Episode(id: "other", podcastID: "p", podcastTitle: "", title: "", summary: "", publishedAt: nil, duration: nil,
                          audioURL: URL(string: "https://x.example/stream")!, chaptersURL: nil, artworkURL: nil)
        XCTAssertTrue(DownloadManager.fileName(for: odd).hasSuffix(".mp3"), "unknown extensions fall back to mp3")
        XCTAssertNotEqual(DownloadManager.fileName(for: odd), DownloadManager.fileName(for: ep))
    }
}
