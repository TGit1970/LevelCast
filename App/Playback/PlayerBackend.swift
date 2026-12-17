import Foundation
import LoudnessKit

enum PlayerBackendEvent: Equatable {
    /// Item is loaded, seeked to its start position, and ready to play.
    case ready(duration: TimeInterval?)
    case time(TimeInterval)
    /// The item's duration became known or changed after `.ready` (common with streamed MP3s).
    case duration(TimeInterval)
    /// Reflects the player's actual transport state (AVPlayer.timeControlStatus).
    case transport(isPlaying: Bool, isBuffering: Bool)
    case ended
    case failed(PlaybackError)
}

/// The slice of AVPlayer the engine depends on. Keeping it this small is what lets the
/// engine be tested without audio hardware or network.
@MainActor
protocol PlayerBackend: AnyObject {
    var onEvent: ((PlayerBackendEvent) -> Void)? { get set }
    var currentTime: TimeInterval { get }

    func load(url: URL, startPosition: TimeInterval)
    func play(rate: Float)
    func pause()
    func seek(to time: TimeInterval)
    /// Volume automation (loudness leveling). nil / unity removes it.
    func setGainEnvelope(_ envelope: GainEnvelope?)
    func unload()
}
