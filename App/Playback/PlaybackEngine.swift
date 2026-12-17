import Combine
import Foundation
import LoudnessKit

/// Receives gain automation (implemented by the engine, faked in loudness tests).
@MainActor
protocol GainEnvelopeSink: AnyObject {
    func setGainEnvelope(_ envelope: GainEnvelope?)
}

enum SleepTimerOption: Equatable {
    case off
    case minutes(Int)
    case endOfEpisode
}

/// Playback orchestration: queue, transport state, resume positions, retries, interruptions,
/// lock-screen metadata. All audio I/O goes through `PlayerBackend`, all OS integration through
/// `SystemPlaybackIntegration`, so this class has no AVFoundation dependency and is unit-tested
/// with fakes.
@MainActor
final class PlaybackEngine: ObservableObject, GainEnvelopeSink {
    enum State: Equatable {
        case idle
        case loading
        case buffering
        case playing
        case paused
        case failed(PlaybackError)
    }

    // MARK: Published state

    @Published private(set) var state: State = .idle
    @Published private(set) var currentEpisode: Episode?
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    /// What the user *wants* (drives the play/pause glyph; stays true while buffering).
    @Published private(set) var isPlaying = false
    @Published private(set) var rate: Float = 1.0
    @Published private(set) var queue: [Episode] = []
    @Published private(set) var sleepTimer: SleepTimerOption = .off
    /// Getting a local copy before playing (so ad handling matches what you hear).
    @Published private(set) var isPreparingLocalCopy = false
    /// The current episode plays from a local file rather than a stream.
    @Published private(set) var isPlayingLocalCopy = false

    static let skipForwardSeconds: TimeInterval = 30
    static let skipBackSeconds: TimeInterval = 15
    static let maxRetries = 3
    static let rateDefaultsKey = "playback.rate"

    /// Resolves a downloaded copy of an episode (nil = stream).
    var localURLResolver: ((Episode) -> URL?)?
    /// When set and there's no local copy yet, playback waits for this to fetch one (nil = stream).
    /// Many podcast hosts insert different ads into every download; playing the copy that was
    /// measured is what makes ad leveling and skipping line up with what you hear.
    var localCopyPreparer: ((Episode) async -> URL?)?
    private var prepareTask: Task<Void, Never>?
    private var streamRequested: String?
    /// Retry scheduling seam: (attempt number starting at 1, work). Tests run the work immediately.
    var retryScheduler: (Int, @escaping @MainActor () -> Void) -> Void = { attempt, work in
        let delay = UInt64(min(pow(2.0, Double(attempt)), 10) * 1_000_000_000)   // 2 s, 4 s, 8 s
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            work()
        }
    }

    // MARK: Dependencies & internals

    private let backend: PlayerBackend
    private let system: SystemPlaybackIntegration
    private let store: PlaybackStateStoring
    private let defaults: UserDefaults

    private var wantsToPlay = false
    private var backendReady = false
    private var retryCount = 0
    private var resumeAfterInterruption = false
    private var lastPersistedPosition: TimeInterval = 0
    private var sleepTask: Task<Void, Never>?
    private var gainEnvelope: GainEnvelope?

    init(backend: PlayerBackend,
         system: SystemPlaybackIntegration,
         store: PlaybackStateStoring,
         defaults: UserDefaults = .standard) {
        self.backend = backend
        self.system = system
        self.store = store
        self.defaults = defaults

        let savedRate = defaults.float(forKey: Self.rateDefaultsKey)
        self.rate = savedRate > 0 ? savedRate : 1.0
        self.queue = store.loadQueue()

        backend.onEvent = { [weak self] event in self?.handle(event) }
        system.onRemoteCommand = { [weak self] command in self?.handle(command) }
        system.onSessionEvent = { [weak self] event in self?.handle(event) }
    }

    // MARK: Transport

    /// Starts (or resumes) an episode. Resumes from the saved position unless `startAt` is given.
    func play(_ episode: Episode, startAt: TimeInterval? = nil) {
        if currentEpisode?.id == episode.id, startAt == nil {
            resume()      // also handles the .failed → reload case
            return
        }
        persistPosition()

        let progress = store.progress(for: episode.id)
        currentEpisode = episode
        duration = episode.duration ?? 0
        position = startAt ?? (progress.isPlayed ? 0 : progress.position)
        retryCount = 0
        lastPersistedPosition = position
        wantsToPlay = true
        isPlaying = true

        // Playing something removes it from Up Next.
        if let i = queue.firstIndex(where: { $0.id == episode.id }) {
            queue.remove(at: i)
            store.saveQueue(queue)
        }
        loadCurrent()
    }

    func resume() {
        guard currentEpisode != nil else { return }
        if case .failed = state {
            retryCount = 0
            wantsToPlay = true
            isPlaying = true
            loadCurrent()
            return
        }
        wantsToPlay = true
        isPlaying = true
        do { try system.activateSession() } catch {
            fail(.audioSession(error.localizedDescription))
            return
        }
        if backendReady {
            // If we played to the end, restart from the top like Apple Podcasts does.
            if duration > 0, position >= duration - 0.5 { seek(to: 0) }
            state = .buffering
            backend.play(rate: rate)
        }
        publishNowPlaying()
    }

    func pause() {
        wantsToPlay = false
        isPlaying = false
        if backendReady { backend.pause() }
        if state == .playing || state == .buffering { state = .paused }
        persistPosition()
        publishNowPlaying()
    }

    func togglePlayPause() {
        if wantsToPlay { pause() } else { resume() }
    }

    func skipForward() { skip(by: Self.skipForwardSeconds) }
    func skipBackward() { skip(by: -Self.skipBackSeconds) }

    func skip(by delta: TimeInterval) {
        seek(to: position + delta)
    }

    func seek(to time: TimeInterval) {
        guard currentEpisode != nil else { return }
        var target = max(0, time)
        if duration > 0 { target = min(target, duration) }
        position = target
        if backendReady {
            backend.seek(to: target)
        } else if state == .loading {
            loadCurrent()      // restart load at the new position
        }
        persistPosition(force: true)
        publishNowPlaying()
    }

    func setRate(_ newRate: Float) {
        let clamped = min(max(newRate, 0.5), 3.0)
        rate = clamped
        defaults.set(clamped, forKey: Self.rateDefaultsKey)
        if wantsToPlay, backendReady { backend.play(rate: clamped) }
        publishNowPlaying()
    }

    func stop() {
        persistPosition()
        wantsToPlay = false
        isPlaying = false
        backendReady = false
        prepareTask?.cancel()
        prepareTask = nil
        isPreparingLocalCopy = false
        isPlayingLocalCopy = false
        backend.unload()
        currentEpisode = nil
        position = 0
        duration = 0
        state = .idle
        system.updateNowPlaying(nil)
        system.deactivateSession()
    }

    // MARK: Up Next

    func enqueue(_ episode: Episode) {
        guard episode.id != currentEpisode?.id, !queue.contains(where: { $0.id == episode.id }) else { return }
        queue.append(episode)
        store.saveQueue(queue)
    }

    func playNext(_ episode: Episode) {
        guard episode.id != currentEpisode?.id else { return }
        queue.removeAll { $0.id == episode.id }
        queue.insert(episode, at: 0)
        store.saveQueue(queue)
    }

    func removeFromQueue(at offsets: IndexSet) {
        queue.remove(atOffsets: offsets)
        store.saveQueue(queue)
    }

    func moveInQueue(from source: IndexSet, to destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
        store.saveQueue(queue)
    }

    func clearQueue() {
        queue = []
        store.saveQueue(queue)
    }

    // MARK: Sleep timer

    func setSleepTimer(_ option: SleepTimerOption) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = option
        if case .minutes(let m) = option {
            sleepTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(m) * 60 * 1_000_000_000)
                guard !Task.isCancelled else { return }
                self?.sleepTimerFired()
            }
        }
    }

    private func sleepTimerFired() {
        sleepTimer = .off
        pause()
    }

    // MARK: Loudness

    func setGainEnvelope(_ envelope: GainEnvelope?) {
        gainEnvelope = envelope
        backend.setGainEnvelope(envelope)
    }

    // MARK: Loading & failure handling

    private func loadCurrent() {
        guard let episode = currentEpisode else { return }
        backendReady = false
        state = .loading
        do { try system.activateSession() } catch {
            fail(.audioSession(error.localizedDescription))
            return
        }
        prepareTask?.cancel()
        prepareTask = nil
        isPreparingLocalCopy = false
        if let local = localURLResolver?(episode) {
            load(url: local)
        } else if let preparer = localCopyPreparer, streamRequested != episode.id {
            isPreparingLocalCopy = true
            publishNowPlaying()
            let id = episode.id
            prepareTask = Task { [weak self] in
                let url = await preparer(episode)
                guard let self, !Task.isCancelled, self.currentEpisode?.id == id, self.isPreparingLocalCopy else { return }
                self.isPreparingLocalCopy = false
                self.prepareTask = nil
                self.load(url: url ?? episode.audioURL)
            }
        } else {
            load(url: episode.audioURL)
        }
    }

    private func load(url: URL) {
        isPlayingLocalCopy = url.isFileURL
        gainEnvelope = nil
        backend.load(url: url, startPosition: position)
        publishNowPlaying()
    }

    /// Stop waiting for the local copy and stream the episode now (ad detection won't apply).
    func streamInstead() {
        guard let episode = currentEpisode, isPreparingLocalCopy else { return }
        streamRequested = episode.id
        prepareTask?.cancel()
        prepareTask = nil
        isPreparingLocalCopy = false
        load(url: episode.audioURL)
    }

    private func fail(_ error: PlaybackError) {
        wantsToPlay = false
        isPlaying = false
        state = .failed(error)
        persistPosition()
        publishNowPlaying()
    }

    private func handleFailure(_ error: PlaybackError) {
        if error.isRetryable, retryCount < Self.maxRetries, wantsToPlay {
            retryCount += 1
            state = .loading
            let episodeID = currentEpisode?.id
            retryScheduler(retryCount) { [weak self] in
                guard let self, self.currentEpisode?.id == episodeID, self.wantsToPlay else { return }
                self.position = max(self.position, self.backend.currentTime)
                self.loadCurrent()
            }
        } else {
            fail(error)
        }
    }

    // MARK: Backend events

    private func handle(_ event: PlayerBackendEvent) {
        switch event {
        case .ready(let d):
            backendReady = true
            if let d, d > 0 { duration = d }
            publishNowPlaying()
            if wantsToPlay {
                state = .buffering
                backend.play(rate: rate)
            } else {
                state = .paused
            }

        case .time(let t):
            guard backendReady else { return }
            position = t
            persistPosition()

        case .duration(let d):
            guard d > 0, abs(d - duration) > 0.5 else { return }
            duration = d
            publishNowPlaying()

        case .transport(let playing, let buffering):
            switch state {
            case .idle, .loading, .failed: return
            default: break
            }
            if playing {
                state = .playing
                retryCount = 0
            } else if buffering {
                state = .buffering
            } else if wantsToPlay, backendReady {
                // Paused by the system (e.g. another app grabbed audio) without an interruption event.
                wantsToPlay = false
                isPlaying = false
                state = .paused
                persistPosition()
            }
            publishNowPlaying()

        case .ended:
            handleEnded()

        case .failed(let error):
            handleFailure(error)
        }
    }

    private func handleEnded() {
        guard let finished = currentEpisode else { return }
        store.setPlayed(true, for: finished)
        // Don't let a later non-forced persist overwrite the "played" reset with a near-end position.
        lastPersistedPosition = position

        if sleepTimer == .endOfEpisode {
            sleepTimer = .off
            wantsToPlay = false
            isPlaying = false
            state = .paused
            position = duration
            publishNowPlaying()
            return
        }
        if !queue.isEmpty {
            let next = queue.removeFirst()
            store.saveQueue(queue)
            play(next)
        } else {
            wantsToPlay = false
            isPlaying = false
            state = .paused
            position = duration
            publishNowPlaying()
        }
    }

    // MARK: System events

    private func handle(_ command: RemoteCommand) {
        switch command {
        case .play: resume()
        case .pause: pause()
        case .togglePlayPause: togglePlayPause()
        case .skip(let delta): skip(by: delta)
        case .seek(let time): seek(to: time)
        case .setRate(let r): setRate(r)
        }
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .interruptionBegan:
            if wantsToPlay { resumeAfterInterruption = true }
            // The system has already silenced us; mirror that in our state.
            wantsToPlay = false
            isPlaying = false
            if state == .playing || state == .buffering { state = .paused }
            persistPosition()
            publishNowPlaying()
        case .interruptionEnded(let shouldResume):
            let shouldAutoResume = resumeAfterInterruption && shouldResume
            resumeAfterInterruption = false
            if shouldAutoResume { resume() }
        case .routeLost:
            resumeAfterInterruption = false
            if wantsToPlay { pause() }
        }
    }

    // MARK: Persistence & Now Playing

    private func persistPosition(force: Bool = false) {
        guard let episode = currentEpisode else { return }
        if !force, abs(position - lastPersistedPosition) < 10 { return }
        lastPersistedPosition = position
        store.savePosition(position, for: episode)
    }

    private func publishNowPlaying() {
        guard let episode = currentEpisode else { return }
        let playing = state == .playing || (wantsToPlay && state == .buffering)
        system.updateNowPlaying(NowPlayingMetadata(
            title: episode.title,
            showTitle: episode.podcastTitle,
            artworkURL: episode.artworkURL,
            duration: duration,
            elapsed: position,
            rate: playing ? rate : 0,
            defaultRate: rate
        ))
    }
}
