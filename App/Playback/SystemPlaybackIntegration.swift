import Foundation

enum RemoteCommand: Equatable {
    case play
    case pause
    case togglePlayPause
    case skip(TimeInterval)          // +forward / -backward, in seconds
    case seek(TimeInterval)          // absolute position
    case setRate(Float)
}

enum SessionEvent: Equatable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    /// Headphones unplugged / Bluetooth disconnected: Apple's HIG says playback must pause.
    case routeLost
}

struct NowPlayingMetadata: Equatable {
    var title: String
    var showTitle: String
    var artworkURL: URL?
    var duration: TimeInterval
    var elapsed: TimeInterval
    /// 0 when paused.
    var rate: Float
    var defaultRate: Float
}

/// Audio session + lock screen / Control Center integration, behind a protocol so the engine is testable.
@MainActor
protocol SystemPlaybackIntegration: AnyObject {
    var onRemoteCommand: ((RemoteCommand) -> Void)? { get set }
    var onSessionEvent: ((SessionEvent) -> Void)? { get set }

    func activateSession() throws
    func deactivateSession()
    func updateNowPlaying(_ metadata: NowPlayingMetadata?)
}
