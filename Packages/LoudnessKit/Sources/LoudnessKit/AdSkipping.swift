import Foundation

/// Decides when playback should jump past an ad.
///
/// Rules:
/// - Only skips when playback *runs into* an ad on its own. If the listener seeks or scrubs into
///   an ad (or resumes in the middle of one), it plays: that was their choice.
/// - Each ad is skipped at most once per episode, so "Undo" (seek back to its start) sticks.
/// - Very short ranges are ignored; skipping them saves nothing and risks clipping content.
public struct AdSkipper: Equatable, Sendable {
    /// Ads shorter than this are not skipped.
    public var minimumAdLength: TimeInterval
    /// Largest forward step between two position updates that still counts as normal playback
    /// (position ticks arrive every 0.25 s; this allows 3× speed and a late tick or two).
    public var maximumPlaybackStep: TimeInterval
    /// How far past an ad's start a playback step may begin and still count as entering it.
    public var entryWindow: TimeInterval
    /// Skip this long *before* the ad starts. Position updates arrive every 0.25 s and the seek
    /// itself takes a moment, so waiting for the ad to start meant hearing its loud opening.
    public var lead: TimeInterval
    /// Land this far past the ad's end: seeks may land up to 0.5 s early, which played the
    /// last half-second of the ad.
    public var landingMargin: TimeInterval

    public private(set) var handled: Set<String> = []
    public private(set) var lastPosition: TimeInterval?

    public init(minimumAdLength: TimeInterval = 5, maximumPlaybackStep: TimeInterval = 3,
                entryWindow: TimeInterval = 1, lead: TimeInterval = 0.4, landingMargin: TimeInterval = 0.6) {
        self.minimumAdLength = minimumAdLength
        self.maximumPlaybackStep = maximumPlaybackStep
        self.entryWindow = entryWindow
        self.lead = lead
        self.landingMargin = landingMargin
    }

    /// Where to seek to skip `ad`.
    public func skipTarget(for ad: AdSegment) -> TimeInterval {
        ad.end + landingMargin
    }

    /// Forget everything (new episode).
    public mutating func reset() {
        handled = []
        lastPosition = nil
    }

    /// Never skip this ad again in this episode (listener chose to hear it, or undid a skip).
    public mutating func allow(_ ad: AdSegment) {
        handled.insert(ad.id)
    }

    /// Feed every position update. Returns the ad to skip (seek to its `end`), or nil.
    public mutating func update(position: TimeInterval, isPlaying: Bool, ads: [AdSegment]) -> AdSegment? {
        let previous = lastPosition
        lastPosition = position
        guard isPlaying, let previous else { return nil }

        let step = position - previous
        guard step >= 0, step <= maximumPlaybackStep else { return nil }   // a seek, not playback

        for ad in ads where !handled.contains(ad.id) && ad.duration >= minimumAdLength {
            let entered = previous <= ad.start + entryWindow && position >= ad.start - lead
            // Leave the last second alone: jumping there gains nothing.
            if entered, position < ad.end - 1 {
                handled.insert(ad.id)
                return ad
            }
        }
        return nil
    }
}
