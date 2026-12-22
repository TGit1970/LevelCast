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
    /// Ads that Skip Ads may jump over: like `ads`, but without the provisional range of an
    /// open "Ad starts now" mark (its end is only a guess).
    @Published private(set) var skippableAds: [AdSegment] = []
    @Published private(set) var manualMarks = ManualAdMarks()
    @Published private(set) var plan: GainPlan?
    /// Also level stretches that are steadily louder than the show, for shows that don't mark
    /// their ads (dynamically inserted ads). Those are leveled only, never skipped.
    @Published var detectsLoudStretches: Bool {
        didSet {
            guard detectsLoudStretches != oldValue else { return }
            detectionDefaults?.set(detectsLoudStretches, forKey: Self.detectionDefaultsKey)
            recompute()
        }
    }
    static let detectionDefaultsKey = "loudness.detectLoudStretches"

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
    /// Loud stretches found in the current profile (used only when `detectsLoudStretches`).
    private var detectedAds: [AdSegment] = []
    /// The detected stretches that are clear-cut ads (steady and far louder): these may be skipped.
    private var clearCutAds: [AdSegment] = []
    /// Loud parts that aren't ads (music, stings, intros): turned down to the show, not listed or skipped.
    private var loudParts: [AdSegment] = []
    private var markerTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Never>?
    private var detectionTask: Task<Void, Never>?
    private let detectionDefaults: UserDefaults?
    /// False while the episode is streamed instead of played from the measured local copy:
    /// a stream can carry different ads at different times, so detected ranges don't apply.
    private var playingMeasuredCopy = true

    func playbackSourceChanged(isLocalCopy: Bool) {
        guard isLocalCopy != playingMeasuredCopy else { return }
        playingMeasuredCopy = isLocalCopy
        recompute()
    }

    /// `detectionDefaults`: where the loud-stretch switch is stored (on by default). Without it
    /// detection is off, which keeps tests that build their own profiles unaffected.
    init(analyzer: EpisodeAnalyzing,
         files: AnalysisFileProviding,
         profiles: LoudnessProfileStoring,
         chapters: ChapterProviding,
         marksStore: ManualMarksStoring,
         settingsStore: LoudnessSettingsStoring,
         sink: GainEnvelopeSink,
         detectionDefaults: UserDefaults? = nil) {
        self.detectionDefaults = detectionDefaults
        self.detectsLoudStretches = detectionDefaults.map {
            $0.object(forKey: Self.detectionDefaultsKey) as? Bool ?? true
        } ?? false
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
        detectionTask?.cancel()
        markerTask = nil
        analysisTask = nil
        detectionTask = nil
        detectedAds = []
        clearCutAds = []
        loudParts = []

        episode = newEpisode
        duration = newEpisode?.duration
        profile = nil
        metadataAds = []
        ads = []
        skippableAds = []
        plan = nil
        status = settings.isEnabled ? .idle : .off
        sink.setGainEnvelope(nil)

        guard let newEpisode else {
            manualMarks = ManualAdMarks()
            status = settings.isEnabled ? .idle : .off
            return
        }
        manualMarks = marksStore.marks(for: newEpisode.id)
        // Only a measurement of the exact local file is trusted (hosts insert different ads per download).
        profile = files.profileKey(for: newEpisode, analysedFile: nil).flatMap { profiles.profile(for: $0) }
        if let profile { detectLoudStretches(in: profile, for: newEpisode) }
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
                let (result, key) = try await files.withAnalysisFile(for: episode) { url in
                    let measured = try await analyzer.analyze(fileURL: url) { fraction in
                        Task { @MainActor [weak self] in self?.analysisProgress(fraction, episodeID: id) }
                    }
                    return (measured, files.profileKey(for: episode, analysedFile: url))
                }
                self?.analysisFinished(result, key: key, for: episode)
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

    private func analysisFinished(_ result: LoudnessProfile, key: String?, for analysed: Episode) {
        guard episode?.id == analysed.id else { return }
        analysisTask = nil
        if let key { profiles.save(result, for: key) }
        profile = result
        detectLoudStretches(in: result, for: analysed)
        recompute()
    }

    /// Runs `LoudStretchDetector` off the main thread (a second or so for a long episode).
    private func detectLoudStretches(in profile: LoudnessProfile, for target: Episode) {
        guard detectionDefaults != nil else { return }
        detectionTask?.cancel()
        detectionTask = Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                LoudStretchDetector().detectStretches(in: profile)
            }.value
            guard let self, !Task.isCancelled, self.episode?.id == target.id else { return }
            self.detectedAds = found.filter(\.isAd).map(\.segment)
            self.clearCutAds = found.filter(\.isClearCut).map(\.segment)
            self.loudParts = found.filter { !$0.isAd }.map(\.segment)
            self.detectionTask = nil
            self.recompute()
        }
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
        let known = metadataAds + manualMarks.effectiveSegments(duration: duration)
        // Detected stretches that overlap a known ad are left out: the known range is more exact.
        func unmarked(_ list: [AdSegment]) -> [AdSegment] {
            list.filter { d in !known.contains { $0.start < d.end && $0.end > d.start } }
        }
        let useDetections = detectsLoudStretches && playingMeasuredCopy
        let extra = useDetections ? unmarked(detectedAds) : []
        ads = AdSegment.normalize(known + extra, duration: duration)
        // Skip Ads may also jump over clear-cut detections; the rest are only leveled.
        let extraSkippable = useDetections ? unmarked(clearCutAds) : []
        skippableAds = AdSegment.normalize(metadataAds + manualMarks.segments + extraSkippable, duration: duration)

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

        // Loud parts are turned down like ads, but aren't counted or listed as ads.
        let parts = useDetections ? unmarked(loudParts).filter { p in !ads.contains { $0.start < p.end && $0.end > p.start } } : []
        let leveled = AdSegment.normalize(ads + parts, duration: duration)
        let newPlan = planner.plan(profile: profile, ads: leveled, duration: duration, settings: settings)
        plan = newPlan
        sink.setGainEnvelope(newPlan.envelope.isUnity ? nil : newPlan.envelope)
        status = (ads.isEmpty && settings.targetMode == .matchShow) ? .noAdsMarked : .active(adCount: ads.count)
    }

    /// Measures an episode that isn't playing, if it has a local copy and no measurement yet,
    /// so its ads are known before it's played. One at a time; skips the playing episode
    /// (that one is measured by the normal pipeline).
    func measureAhead(_ target: Episode) async {
        guard settings.isEnabled, target.id != episode?.id,
              let url = files.localFileURL(for: target),
              let key = files.profileKey(for: target, analysedFile: url),
              profiles.profile(for: key) == nil else { return }
        guard let measured = try? await analyzer.analyze(fileURL: url, progress: { _ in }) else { return }
        profiles.save(measured, for: key)
        // It may have become the playing episode meanwhile.
        if episode?.id == target.id, profile == nil {
            analysisTask?.cancel()
            analysisTask = nil
            profile = measured
            detectLoudStretches(in: measured, for: target)
            recompute()
        }
    }

    /// Retry after a failed analysis (user-initiated).
    func retryAnalysis() {
        guard case .failed = status else { return }
        status = .idle
        ensureAnalysis()
    }
}
