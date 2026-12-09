import LoudnessKit
import XCTest
@testable import LevelCast

// MARK: - Fakes

@MainActor
private final class SpySink: GainEnvelopeSink {
    private(set) var history: [GainEnvelope?] = []
    var last: GainEnvelope? { history.last ?? nil }
    func setGainEnvelope(_ envelope: GainEnvelope?) { history.append(envelope) }
}

private final class FakeAnalyzer: EpisodeAnalyzing, @unchecked Sendable {
    var result: Result<LoudnessProfile, Error>
    private(set) var callCount = 0
    init(_ result: Result<LoudnessProfile, Error>) { self.result = result }

    func analyze(fileURL: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LoudnessProfile {
        callCount += 1
        progress(0.5)
        return try result.get()
    }
}

@MainActor
private final class FakeFiles: AnalysisFileProviding {
    func localFileURL(for episode: Episode) -> URL? { nil }
    func withAnalysisFile<T>(for episode: Episode, _ body: (URL) async throws -> T) async throws -> T {
        try await body(URL(fileURLWithPath: "/tmp/\(episode.id).mp3"))
    }
}

@MainActor
private final class FakeProfiles: LoudnessProfileStoring {
    var stored: [String: LoudnessProfile] = [:]
    func profile(for episodeID: String) -> LoudnessProfile? { stored[episodeID] }
    func save(_ profile: LoudnessProfile, for episodeID: String) { stored[episodeID] = profile }
}

private struct FakeChapters: ChapterProviding {
    var result: Result<[ChapterMark], Error>
    func chapters(for episode: Episode, localFile: URL?) async throws -> [ChapterMark] { try result.get() }
}

private final class MemorySettings: LoudnessSettingsStoring {
    var stored = LoudnessSettings()
    func load() -> LoudnessSettings { stored }
    func save(_ settings: LoudnessSettings) { stored = settings }
}

private struct Boom: LocalizedError {
    var errorDescription: String? { "boom" }
}

// MARK: - Tests

@MainActor
final class LoudnessControllerTests: XCTestCase {
    private var sink: SpySink!
    private var analyzer: FakeAnalyzer!
    private var profiles: FakeProfiles!
    private var marks: MemoryPlaybackStore!
    private var settings: MemorySettings!

    private let episode = Fixtures.episode(1, duration: 60)
    private let adChapters = [
        ChapterMark(start: 0, title: "Intro"),
        ChapterMark(start: 30, title: "Sponsor: Acme"),
        ChapterMark(start: 40, title: "Interview")
    ]

    override func setUp() async throws {
        sink = SpySink()
        analyzer = FakeAnalyzer(.success(Fixtures.profile()))
        profiles = FakeProfiles()
        marks = MemoryPlaybackStore()
        settings = MemorySettings()
    }

    private func makeController(chapters: Result<[ChapterMark], Error> = .success([])) -> LoudnessController {
        LoudnessController(
            analyzer: analyzer,
            files: FakeFiles(),
            profiles: profiles,
            chapters: FakeChapters(result: chapters),
            marksStore: marks,
            settingsStore: settings,
            sink: sink
        )
    }

    func testChapterAdsAreLeveledUsingACachedProfile() async throws {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController(chapters: .success(adChapters))

        controller.episodeChanged(episode)
        await waitUntil { controller.status == .active(adCount: 1) }

        XCTAssertEqual(analyzer.callCount, 0, "cached profile must not be re-analysed")
        let ad = try XCTUnwrap(controller.plan?.segments.first { $0.kind == .ad })
        XCTAssertEqual(ad.start, 30, accuracy: 0.001)
        XCTAssertEqual(ad.gainDB, -8, accuracy: 0.2)
        XCTAssertNotNil(sink.last)
        XCTAssertEqual(controller.ads.first?.source, .chapter)
    }

    func testFreshEpisodeIsAnalyzedAndProfileCached() async {
        let controller = makeController(chapters: .success(adChapters))
        controller.episodeChanged(episode)

        await waitUntil { controller.status == .active(adCount: 1) }
        XCTAssertEqual(analyzer.callCount, 1)
        XCTAssertNotNil(profiles.stored[episode.id])
    }

    func testNoAdMarkersLeavesPlaybackUntouched() async {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController()
        controller.episodeChanged(episode)

        await waitUntil { controller.status == .noAdsMarked }
        XCTAssertNil(sink.last, "no ads → no volume automation at all")
    }

    func testDisablingRemovesAutomationAndReenablingRestoresIt() async {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController(chapters: .success(adChapters))
        controller.episodeChanged(episode)
        await waitUntil { controller.status == .active(adCount: 1) }

        controller.settings.isEnabled = false
        XCTAssertEqual(controller.status, .off)
        XCTAssertNil(sink.last)
        XCTAssertFalse(settings.stored.isEnabled, "setting persisted")

        controller.settings.isEnabled = true
        XCTAssertEqual(controller.status, .active(adCount: 1))
        XCTAssertNotNil(sink.last)
    }

    func testManualMarksLevelAdsAndCanBeRemoved() async {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController()
        controller.episodeChanged(episode)
        await waitUntil { controller.status == .noAdsMarked }

        controller.markAdStart(at: 30)
        XCTAssertEqual(controller.status, .active(adCount: 1), "open mark is provisionally leveled straight away")
        controller.markAdEnd(at: 40)
        XCTAssertEqual(controller.ads, [AdSegment(start: 30, end: 40, source: .manual)])
        XCTAssertEqual(marks.marksByID[episode.id]?.segments.count, 1, "marks persisted per episode")
        XCTAssertNotNil(sink.last)

        controller.removeManualAd(id: controller.ads[0].id)
        XCTAssertEqual(controller.status, .noAdsMarked)
        XCTAssertNil(sink.last)
    }

    func testManualMarksAreRestoredWhenEpisodeReopens() async {
        var saved = ManualAdMarks()
        saved.addAd(from: 30, to: 40)
        marks.marksByID[episode.id] = saved
        profiles.stored[episode.id] = Fixtures.profile()

        let controller = makeController()
        controller.episodeChanged(episode)
        await waitUntil { controller.status == .active(adCount: 1) }
    }

    func testAnalysisFailureIsReportedAndLeavesNoStaleAutomation() async {
        analyzer.result = .failure(Boom())
        let controller = makeController(chapters: .success(adChapters))
        controller.episodeChanged(episode)

        await waitUntil { if case .failed = controller.status { return true } else { return false } }
        XCTAssertNil(sink.last)

        // Retry after the problem is fixed.
        analyzer.result = .success(Fixtures.profile())
        controller.retryAnalysis()
        await waitUntil { controller.status == .active(adCount: 1) }
    }

    func testChapterLookupFailureIsNonFatal() async {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController(chapters: .failure(Boom()))
        controller.episodeChanged(episode)
        await waitUntil { controller.status == .noAdsMarked }

        controller.markAdStart(at: 30)
        controller.markAdEnd(at: 40)
        XCTAssertEqual(controller.status, .active(adCount: 1))
    }

    func testChangingEpisodeClearsAutomation() async {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController(chapters: .success(adChapters))
        controller.episodeChanged(episode)
        await waitUntil { controller.status == .active(adCount: 1) }

        controller.episodeChanged(nil)
        XCTAssertNil(sink.last)
        XCTAssertEqual(controller.status, .idle)
        XCTAssertTrue(controller.ads.isEmpty)
    }

    func testSettingsChangesReplanWithoutReanalysing() async throws {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController(chapters: .success(adChapters))
        controller.episodeChanged(episode)
        await waitUntil { controller.status == .active(adCount: 1) }

        controller.settings.strength = 0.5
        let gain = try XCTUnwrap(controller.plan?.segments.first { $0.kind == .ad }?.gainDB)
        XCTAssertEqual(gain, -4, accuracy: 0.2)
        XCTAssertEqual(analyzer.callCount, 0)
    }

    func testRealPlayerDurationReplacesFeedDuration() async {
        profiles.stored[episode.id] = Fixtures.profile()
        let controller = makeController(chapters: .success(adChapters))
        controller.episodeChanged(episode)
        await waitUntil { controller.status == .active(adCount: 1) }

        controller.durationChanged(45)      // shorter than the ad's end → ad is clamped
        XCTAssertEqual(controller.ads.first?.end, 40)
        controller.durationChanged(35)
        XCTAssertEqual(controller.ads.first?.end, 35)
    }

    func testDisabledFeatureDoesNotAnalyze() async throws {
        settings.stored.isEnabled = false
        let controller = makeController(chapters: .success(adChapters))
        controller.episodeChanged(episode)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(analyzer.callCount, 0)
        XCTAssertEqual(controller.status, .off)
    }
}
