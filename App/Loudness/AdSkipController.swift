import Combine
import Foundation
import LoudnessKit

/// Skip Ads: jumps past known ad ranges (publisher chapters / feed markers and ads the listener
/// marked) when playback runs into them. The decision rules live in `LoudnessKit.AdSkipper`.
@MainActor
final class AdSkipController: ObservableObject {
    struct SkipNotice: Equatable, Identifiable {
        let id = UUID()
        let ad: AdSegment
    }

    static let enabledDefaultsKey = "adSkip.enabled"

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledDefaultsKey) }
    }
    /// The most recent skip, for the "Skipped ad · Undo" notice. Cleared after a few seconds.
    @Published private(set) var lastSkip: SkipNotice?

    private let engine: PlaybackEngine
    private let loudness: LoudnessController
    private let defaults: UserDefaults
    private var skipper = AdSkipper()
    private var cancellables = Set<AnyCancellable>()
    private var noticeTask: Task<Void, Never>?

    init(engine: PlaybackEngine, loudness: LoudnessController, defaults: UserDefaults = .standard) {
        self.engine = engine
        self.loudness = loudness
        self.defaults = defaults
        // On unless the listener turned it off.
        self.isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true

        engine.$currentEpisode
            .removeDuplicates { $0?.id == $1?.id }
            .sink { [weak self] _ in
                self?.skipper.reset()
                self?.clearNotice()
            }
            .store(in: &cancellables)

        engine.$position
            .sink { [weak self] position in self?.positionChanged(position) }
            .store(in: &cancellables)
    }

    /// The listener chose to hear this ad (e.g. tapped it in the ad list): never skip it this episode.
    func allow(_ ad: AdSegment) {
        skipper.allow(ad)
    }

    /// Go back to the start of the ad that was just skipped, and let it play.
    func undoLastSkip() {
        guard let notice = lastSkip else { return }
        skipper.allow(notice.ad)
        clearNotice()
        engine.seek(to: notice.ad.start)
    }

    private func positionChanged(_ position: TimeInterval) {
        let playing = engine.state == .playing || engine.state == .buffering
        let ads = isEnabled ? loudness.skippableAds : []
        guard let ad = skipper.update(position: position, isPlaying: playing && engine.isPlaying, ads: ads) else { return }

        // `$position` fires while `position` is being set; seeking right here would set it again
        // inside that write. Hop to the next main-actor turn first.
        let episodeID = engine.currentEpisode?.id
        Task { @MainActor [weak self] in
            guard let self, self.engine.currentEpisode?.id == episodeID else { return }
            self.engine.seek(to: self.skipper.skipTarget(for: ad))
        }
        Haptics.selection()
        lastSkip = SkipNotice(ad: ad)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.lastSkip = nil
        }
    }

    private func clearNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        lastSkip = nil
    }
}
