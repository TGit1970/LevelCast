import LoudnessKit
import XCTest
@testable import LevelCast

@MainActor
final class PlaybackEngineTests: XCTestCase {
    var backend: MockBackend!
    var system: MockSystem!
    var store: MemoryPlaybackStore!
    var engine: PlaybackEngine!

    override func setUp() async throws {
        backend = MockBackend()
        system = MockSystem()
        store = MemoryPlaybackStore()
        let defaults = UserDefaults(suiteName: "PlaybackEngineTests-\(UUID().uuidString)")!
        engine = PlaybackEngine(backend: backend, system: system, store: store, defaults: defaults)
        engine.retryScheduler = { _, work in work() }       // no real delays in tests
    }

    // MARK: Helpers

    /// Drives the engine through load → ready → playing.
    private func startPlaying(_ episode: Episode = Fixtures.episode(1), duration: TimeInterval = 100) {
        engine.play(episode)
        backend.emit(.ready(duration: duration))
        backend.emit(.transport(isPlaying: true, isBuffering: false))
    }

    // MARK: Start / transport

    func testPlayLoadsThenStartsOnlyWhenReady() {
        let ep = Fixtures.episode(1)
        engine.play(ep)

        XCTAssertEqual(engine.state, .loading)
        XCTAssertEqual(backend.loads.count, 1)
        XCTAssertEqual(backend.loads[0].url, ep.audioURL)
        XCTAssertTrue(backend.playRates.isEmpty, "must not play before the item is ready (avoids a blip before the resume seek)")

        backend.emit(.ready(duration: 100))
        XCTAssertEqual(backend.playRates, [1.0])
        XCTAssertEqual(engine.state, .buffering)
        XCTAssertEqual(engine.duration, 100)

        backend.emit(.transport(isPlaying: true, isBuffering: false))
        XCTAssertEqual(engine.state, .playing)
        XCTAssertTrue(engine.isPlaying)
    }

    func testResumesFromSavedPosition() {
        let ep = Fixtures.episode(1)
        store.progressByID[ep.id] = EpisodeProgress(position: 42, isPlayed: false)
        engine.play(ep)
        XCTAssertEqual(backend.loads.last?.start, 42)
        XCTAssertEqual(engine.position, 42)
    }

    func testPlayedEpisodeStartsFromTheBeginning() {
        let ep = Fixtures.episode(1)
        store.progressByID[ep.id] = EpisodeProgress(position: 90, isPlayed: true)
        engine.play(ep)
        XCTAssertEqual(backend.loads.last?.start, 0)
    }

    func testPauseAndResume() {
        startPlaying()
        backend.emit(.time(30))

        engine.pause()
        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(backend.pauseCount, 1)
        XCTAssertEqual(store.progressByID["ep-1"]?.position, 30, "position saved on pause")

        engine.resume()
        XCTAssertEqual(backend.playRates.count, 2)
        XCTAssertTrue(engine.isPlaying)
    }

    func testTogglePlayPause() {
        startPlaying()
        engine.togglePlayPause()
        XCTAssertFalse(engine.isPlaying)
        engine.togglePlayPause()
        XCTAssertTrue(engine.isPlaying)
    }

    func testPlayingSameEpisodeAgainDoesNotReload() {
        let ep = Fixtures.episode(1)
        startPlaying(ep)
        engine.pause()
        engine.play(ep)
        XCTAssertEqual(backend.loads.count, 1)
        XCTAssertTrue(engine.isPlaying)
    }

    func testPauseDuringLoadingPausesOnceReady() {
        engine.play(Fixtures.episode(1))
        engine.pause()
        backend.emit(.ready(duration: 100))
        XCTAssertTrue(backend.playRates.isEmpty)
        XCTAssertEqual(engine.state, .paused)
    }

    func testResumeAfterFinishingRestartsFromTop() {
        startPlaying(duration: 100)
        backend.emit(.time(100))
        engine.pause()
        engine.resume()
        XCTAssertEqual(backend.seeks.last, 0)
    }

    // MARK: Seeking & skipping

    func testSkipForwardAndBackwardUseAppleIntervals() {
        startPlaying()
        backend.emit(.time(50))
        engine.skipForward()
        XCTAssertEqual(backend.seeks.last, 80)
        backend.emit(.time(80))
        engine.skipBackward()
        XCTAssertEqual(backend.seeks.last, 65)
    }

    func testSeekClampsToValidRange() {
        startPlaying(duration: 100)
        backend.emit(.time(10))
        engine.skipBackward()
        XCTAssertEqual(engine.position, 0)
        engine.seek(to: 500)
        XCTAssertEqual(engine.position, 100)
        engine.seek(to: -20)
        XCTAssertEqual(engine.position, 0)
    }

    func testSeekWhileLoadingRestartsLoadAtNewPosition() {
        engine.play(Fixtures.episode(1))
        engine.seek(to: 60)
        XCTAssertEqual(backend.loads.count, 2)
        XCTAssertEqual(backend.loads.last?.start, 60)
    }

    // MARK: Rate

    func testRateIsClampedPersistedAndAppliedLive() {
        startPlaying()
        engine.setRate(1.5)
        XCTAssertEqual(backend.playRates.last, 1.5)
        engine.setRate(9)
        XCTAssertEqual(engine.rate, 3.0)
        engine.setRate(0.1)
        XCTAssertEqual(engine.rate, 0.5)
    }

    // MARK: Failures

    func testNetworkFailureRetriesWithinBudgetThenGivesUp() {
        engine.play(Fixtures.episode(1))
        let error = PlaybackError.network("offline")

        for attempt in 1...PlaybackEngine.maxRetries {
            backend.emit(.failed(error))
            XCTAssertEqual(engine.state, .loading, "retry \(attempt) should be scheduled")
            XCTAssertEqual(backend.loads.count, attempt + 1)
        }
        backend.emit(.failed(error))
        XCTAssertEqual(engine.state, .failed(error))
        XCTAssertFalse(engine.isPlaying)
    }

    func testRetryResumesWhereItStopped() {
        startPlaying()
        backend.emit(.time(37))
        backend.currentTime = 37
        backend.emit(.failed(.network("dropped")))
        XCTAssertEqual(backend.loads.last?.start, 37)
    }

    func testNonRetryableFailureFailsImmediately() {
        engine.play(Fixtures.episode(1))
        backend.emit(.failed(.unsupportedFormat))
        XCTAssertEqual(engine.state, .failed(.unsupportedFormat))
        XCTAssertEqual(backend.loads.count, 1)
    }

    func testManualRetryAfterFailureReloads() {
        engine.play(Fixtures.episode(1))
        backend.emit(.failed(.mediaUnavailable("404")))
        engine.resume()
        XCTAssertEqual(engine.state, .loading)
        XCTAssertEqual(backend.loads.count, 2)
        XCTAssertTrue(engine.isPlaying)
    }

    func testRetryBudgetResetsAfterSuccessfulPlayback() {
        startPlaying()
        backend.emit(.failed(.network("blip")))          // retry 1
        backend.emit(.ready(duration: 100))
        backend.emit(.transport(isPlaying: true, isBuffering: false))
        for _ in 1...PlaybackEngine.maxRetries {
            backend.emit(.failed(.network("blip")))
            XCTAssertEqual(engine.state, .loading)
        }
    }

    func testAudioSessionFailureSurfacesAsPlaybackError() {
        struct SessionBusy: Error {}
        system.activationError = SessionBusy()
        engine.play(Fixtures.episode(1))
        guard case .failed(.audioSession) = engine.state else {
            return XCTFail("expected audioSession failure, got \(engine.state)")
        }
        XCTAssertTrue(backend.loads.isEmpty)
    }

    func testStaleFailureAfterPauseDoesNotRetry() {
        startPlaying()
        engine.pause()
        backend.emit(.failed(.network("late")))
        XCTAssertEqual(engine.state, .failed(.network("late")))
        XCTAssertEqual(backend.loads.count, 1)
    }

    // MARK: Ending & queue

    func testEndMarksPlayedAndAdvancesQueue() {
        let first = Fixtures.episode(1), second = Fixtures.episode(2)
        engine.enqueue(second)
        startPlaying(first)

        backend.emit(.ended)

        XCTAssertEqual(store.progressByID[first.id]?.isPlayed, true)
        XCTAssertEqual(engine.currentEpisode?.id, second.id)
        XCTAssertTrue(engine.queue.isEmpty)
        XCTAssertEqual(backend.loads.last?.url, second.audioURL)
        XCTAssertTrue(engine.isPlaying)
    }

    func testEndWithEmptyQueueStopsAtTheEnd() {
        startPlaying()
        backend.emit(.ended)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(store.progressByID["ep-1"]?.isPlayed, true)
    }

    func testQueueOrderingDedupingAndPersistence() {
        let a = Fixtures.episode(1), b = Fixtures.episode(2), c = Fixtures.episode(3)
        startPlaying(a)

        engine.enqueue(b)
        engine.enqueue(b)             // duplicate ignored
        engine.enqueue(a)             // currently playing: ignored
        engine.playNext(c)            // goes to the front
        XCTAssertEqual(engine.queue.map(\.id), [c.id, b.id])
        XCTAssertEqual(store.queue.map(\.id), [c.id, b.id], "queue is persisted")

        engine.moveInQueue(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(engine.queue.map(\.id), [b.id, c.id])
        engine.removeFromQueue(at: IndexSet(integer: 0))
        XCTAssertEqual(engine.queue.map(\.id), [c.id])
    }

    func testPlayingAQueuedEpisodeRemovesItFromTheQueue() {
        let b = Fixtures.episode(2)
        engine.enqueue(b)
        engine.play(b)
        XCTAssertTrue(engine.queue.isEmpty)
    }

    func testSleepTimerEndOfEpisodeStopsInsteadOfAdvancing() {
        engine.enqueue(Fixtures.episode(2))
        startPlaying()
        engine.setSleepTimer(.endOfEpisode)
        backend.emit(.ended)
        XCTAssertEqual(engine.currentEpisode?.id, "ep-1")
        XCTAssertEqual(engine.sleepTimer, .off)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.queue.count, 1)
    }

    // MARK: System events

    func testInterruptionPausesAndAutoResumesWhenSystemAllows() {
        startPlaying()
        system.onSessionEvent?(.interruptionBegan)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(engine.isPlaying)

        system.onSessionEvent?(.interruptionEnded(shouldResume: true))
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(backend.playRates.count, 2)
    }

    func testInterruptionDoesNotResumeWithoutShouldResume() {
        startPlaying()
        system.onSessionEvent?(.interruptionBegan)
        system.onSessionEvent?(.interruptionEnded(shouldResume: false))
        XCTAssertFalse(engine.isPlaying)
    }

    func testInterruptionWhilePausedDoesNotStartPlayback() {
        startPlaying()
        engine.pause()
        system.onSessionEvent?(.interruptionBegan)
        system.onSessionEvent?(.interruptionEnded(shouldResume: true))
        XCTAssertFalse(engine.isPlaying)
    }

    func testRouteLossPausesAndNeverAutoResumes() {
        startPlaying()
        system.onSessionEvent?(.routeLost)
        XCTAssertFalse(engine.isPlaying)
        system.onSessionEvent?(.interruptionEnded(shouldResume: true))
        XCTAssertFalse(engine.isPlaying)
    }

    func testExternalPauseIsMirrored() {
        startPlaying()
        backend.emit(.transport(isPlaying: false, isBuffering: false))
        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(engine.isPlaying)
    }

    func testBufferingIsReportedWithoutLosingPlayIntent() {
        startPlaying()
        backend.emit(.transport(isPlaying: false, isBuffering: true))
        XCTAssertEqual(engine.state, .buffering)
        XCTAssertTrue(engine.isPlaying)
    }

    func testRemoteCommandsDriveThePlayer() {
        startPlaying()
        backend.emit(.time(20))

        system.onRemoteCommand?(.pause)
        XCTAssertFalse(engine.isPlaying)
        system.onRemoteCommand?(.play)
        XCTAssertTrue(engine.isPlaying)
        system.onRemoteCommand?(.togglePlayPause)
        XCTAssertFalse(engine.isPlaying)
        system.onRemoteCommand?(.skip(30))
        XCTAssertEqual(backend.seeks.last, 50)
        system.onRemoteCommand?(.skip(-15))
        XCTAssertEqual(backend.seeks.last, 35)      // 50 (after the +30) − 15
        system.onRemoteCommand?(.seek(70))
        XCTAssertEqual(backend.seeks.last, 70)
        system.onRemoteCommand?(.setRate(2))
        XCTAssertEqual(engine.rate, 2)
    }

    func testNowPlayingMetadataTracksState() {
        let ep = Fixtures.episode(1)
        startPlaying(ep)
        XCTAssertEqual(system.lastMetadata?.title, ep.title)
        XCTAssertEqual(system.lastMetadata?.showTitle, ep.podcastTitle)
        XCTAssertEqual(system.lastMetadata?.duration, 100)
        XCTAssertEqual(system.lastMetadata?.rate, 1.0)

        engine.pause()
        XCTAssertEqual(system.lastMetadata?.rate, 0)
    }

    func testStopClearsEverything() {
        startPlaying()
        engine.stop()
        XCTAssertNil(engine.currentEpisode)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(backend.unloadCount, 1)
        XCTAssertNil(system.lastMetadata)
    }

    // MARK: Loudness hooks & local files

    func testGainEnvelopeIsForwardedAndResetOnNewEpisode() {
        startPlaying()
        let envelope = GainEnvelope(initialGain: 1, ramps: [GainRamp(start: 29.75, end: 30.25, from: 1, to: 0.5)])
        engine.setGainEnvelope(envelope)
        XCTAssertEqual(backend.envelopes.count, 1)
        XCTAssertEqual(backend.envelopes[0], envelope)

        // The loudness controller clears automation when the episode changes.
        engine.play(Fixtures.episode(2))
        engine.setGainEnvelope(nil)
        XCTAssertEqual(backend.envelopes.count, 2)
        XCTAssertNil(backend.envelopes[1])
    }

    func testDownloadedCopyIsPreferredOverStreaming() {
        let local = URL(fileURLWithPath: "/tmp/ep1.mp3")
        engine.localURLResolver = { _ in local }
        engine.play(Fixtures.episode(1))
        XCTAssertEqual(backend.loads.last?.url, local)
    }
}
