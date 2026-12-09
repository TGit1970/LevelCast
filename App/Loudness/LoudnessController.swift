import Combine
import Foundation
import LoudnessKit

enum LoudnessStatus: Equatable {
    /// Feature switched off by the listener.
    case off
    /// Nothing playing yet.
    case idle
    case analyzing(Double)
    /// Leveling is armed. `adCount` ranges are being matched to the show.
    case active(adCount: Int)
    /// Analysis finished but no ad markers exist; audio is untouched until the listener marks one.
    case noAdsMarked
    case failed(String)
}

/// Glue between the pure `LoudnessKit` logic and the app: finds ad ranges, obtains a
/// loudness profile (cached or freshly analysed), asks `GainPlanner` for a plan, and hands the
/// resulting volume envelope to the playback engine.
@MainActor
final class LoudnessController: ObservableObject {
    @Published var settings: LoudnessSettings {
        didSet {
            guard settings != oldValue else { return }
            settingsStore.save(settings)
            settingsDidChange(wasEnabled: oldValue.isEnabled)
        }
    }
    @Published private(set) var status: LoudnessStatus = .idle
    /// The merged ad ranges currently in effect (chapters + feed markers + manual).
    @Published private(set) var ads: [AdSegment] = []
    @Published private(set) var manualMarks = ManualAdMarks()
    @Published private(set) var plan: GainPlan?

    private let analyzer: EpisodeAnalyzing
    private let files: AnalysisFileProviding
    private let profiles: LoudnessProfileStoring
    private let chapters: ChapterProviding
    private let marksStore: ManualMarksStoring
    private let settingsStore: LoudnessSettingsStoring
    private let sink: GainEnvelopeSink
    /// AVPlayer / AVAudioMix can only attenuate, so the planner is told it may not boost.
    private let planner = GainPlanner(maxBoostDB: 0)

    private var episode: Episode?
    private var duration: TimeInterval?
    private var profile: LoudnessProfile?
    private var metadataAds: [AdSegment] = []
    private var markerTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Never>?

    init(analyzer: EpisodeAnalyzing,
         files: AnalysisFileProviding,
         profiles: LoudnessProfileStoring,
         chapters: ChapterProviding,
         marksStore: ManualMarksStoring,
         settingsStore: LoudnessSettingsStoring,
         sink: GainEnvelopeSink) {
        self.analyzer = analyzer
        self.files = files
        self.profiles = profiles
        self.chapters = chapters
        self.marksStore = marksStore
        self.settingsStore = settingsStore
        self.sink = sink
        self.settings = settingsStore.load()
        self.status = settings.isEnabled ? .idle : .off
    }

    // MARK: Episode lifecycle

    func episodeChanged(_ newEpisode: Episode?) {
        markerTask?.cancel()
        analysisTask?.cancel()
        markerTask = nil
        analysisTask = nil

        episode = newEpisode
        duration = newEpisode?.duration
        profile = nil
        metadataAds = []
        ads = []
        plan = nil
        status = settings.isEnabled ? .idle : .off
        sink.setGainEnvelope(nil)

        guard let newEpisode else {
            manualMarks = ManualAdMarks()
            status = settings.isEnabled ? .idle : .off
            return
        }
        manualMarks = marksStore.marks(for: newEpisode.id)
        profile = profiles.profile(for: newEpisode.id)
        recompute()

        markerTask = Task { [weak self] in
            await self?.loadMarkers(for: newEpisode)
        }
        ensureAnalysis()
    }

    /// Real duration from the player (feed durations are often rounded or missing).
    func durationChanged(_ newDuration: TimeInterval) {
        guard newDuration > 0, newDuration != duration else { return }
        duration = newDuration
        recompute()
    }

    // MARK: Manual marking

    func markAdStart(at time: TimeInterval) {
        mutateMarks { $0.beginAd(at: time) }
    }

    func markAdEnd(at time: TimeInterval) {
        mutateMarks { $0.endAd(at: time) }
    }

    func cancelOpenMark() {
        mutateMarks { $0.cancelOpenMark() }
    }

    func removeManualAd(id: String) {
        mutateMarks { $0.remove(id: id) }
    }

    func clearManualMarks() {
        mutateMarks { $0.removeAll() }
    }

    private func mutateMarks(_ change: (inout ManualAdMarks) -> Void) {
        guard let episode else { return }
        var updated = manualMarks
        change(&updated)
        manualMarks = updated
        marksStore.saveMarks(updated, for: episode.id)
        recompute()
    }

    // MARK: Pipeline

    private func loadMarkers(for episode: Episode) async {
        let local = files.localFileURL(for: episode)
        let marks = (try? await chapters.chapters(for: episode, localFile: local)) ?? []
        guard !Task.isCancelled, self.episode?.id == episode.id else { return }
        metadataAds = ChapterAdClassifier.adSegments(from: marks, duration: duration ?? episode.duration)
        recompute()
    }

    private func settingsDidChange(wasEnabled: Bool) {
        if settings.isEnabled {
            ensureAnalysis()
        }
        recompute()
    }

    /// Starts measuring the episode if the feature is on and no measurement exists yet.
    /// We always measure when enabled (rather than only once ads are known) because manual
    /// marks need the profile immediately; the cost is one extra download + decode per episode.
    private func ensureAnalysis() {
        guard settings.isEnabled, profile == nil, analysisTask == nil, let episode else { return }
        status = .analyzing(0)

        let analyzer = self.analyzer
        let files = self.files
        analysisTask = Task { [weak self] in
            do {
                let id = episode.id
                let result = try await files.withAnalysisFile(for: episode) { url in
                    try await analyzer.analyze(fileURL: url) { fraction in
                        Task { @MainActor [weak self] in self?.analysisProgress(fraction, episodeID: id) }
                    }
                }
                self?.analysisFinished(result, for: episode)
            } catch is CancellationError {
                self?.analysisCancelled(for: episode)
            } catch {
                self?.analysisFailed(error, for: episode)
            }
        }
    }

    private func analysisProgress(_ fraction: Double, episodeID: String) {
        guard episode?.id == episodeID, profile == nil, case .analyzing = status else { return }
        status = .analyzing(fraction)
    }

    private func analysisFinished(_ result: LoudnessProfile, for analysed: Episode) {
        guard episode?.id == analysed.id else { return }
        analysisTask = nil
        profiles.save(result, for: analysed.id)
        profile = result
        recompute()
    }

    private func analysisCancelled(for analysed: Episode) {
        if episode?.id == analysed.id { analysisTask = nil }
    }

    private func analysisFailed(_ error: Error, for analysed: Episode) {
        guard episode?.id == analysed.id else { return }
        analysisTask = nil
        sink.setGainEnvelope(nil)    // fail safe: never leave stale automation behind
        status = .failed(error.localizedDescription)
    }

    /// Cheap and idempotent — called after every input change (markers, marks, settings, duration, profile).
    private func recompute() {
        let all = metadataAds + manualMarks.effectiveSegments(duration: duration)
        ads = AdSegment.normalize(all, duration: duration)

        guard settings.isEnabled else {
            plan = nil
            status = .off
            sink.setGainEnvelope(nil)
            return
        }
        guard let profile else {
            plan = nil
            sink.setGainEnvelope(nil)
            if case .failed = status { return }
            if case .analyzing = status { return }
            status = episode == nil ? .idle : .analyzing(0)
            return
        }

        let newPlan = planner.plan(profile: profile, ads: ads, duration: duration, settings: settings)
        plan = newPlan
        sink.setGainEnvelope(newPlan.envelope.isUnity ? nil : newPlan.envelope)
        status = (ads.isEmpty && settings.targetMode == .matchShow) ? .noAdsMarked : .active(adCount: ads.count)
    }

    /// Retry after a failed analysis (user-initiated).
    func retryAnalysis() {
        guard case .failed = status else { return }
        status = .idle
        ensureAnalysis()
    }
}
