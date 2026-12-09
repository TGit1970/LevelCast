import AVFoundation
import MediaPlayer
import UIKit

/// Owns the AVAudioSession, interruption/route handling, the lock-screen Now Playing card
/// and the remote command center (lock screen, Control Center, headphones, CarPlay).
@MainActor
final class MediaSessionController: SystemPlaybackIntegration {
    var onRemoteCommand: ((RemoteCommand) -> Void)?
    var onSessionEvent: ((SessionEvent) -> Void)?

    static let skipForwardSeconds: TimeInterval = 30
    static let skipBackSeconds: TimeInterval = 15
    static let supportedRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    private var observers: [NSObjectProtocol] = []
    private var currentArtworkURL: URL?
    private var artworkTask: Task<Void, Never>?

    init() {
        configureRemoteCommands()
        observeSession()
    }

    // MARK: Audio session

    func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            // `.longFormAudio` gives AirPlay 2 / Bluetooth the "podcast" routing behaviour.
            try session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio, options: [])
        } catch {
            // Simulator and some routes reject the policy; plain playback is fine.
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
        }
        try session.setActive(true)
    }

    func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observeSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
            MainActor.assumeIsolated {
                switch type {
                case .began: self?.onSessionEvent?(.interruptionBegan)
                case .ended: self?.onSessionEvent?(.interruptionEnded(shouldResume: shouldResume))
                @unknown default: break
                }
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.onSessionEvent?(.routeLost) }
        })
    }

    // MARK: Remote commands

    private func configureRemoteCommands() {
        // Handlers are installed from a nonisolated context on purpose: MediaPlayer invokes them on
        // arbitrary queues, and closures created inside a @MainActor method would otherwise
        // inherit main-actor isolation and trap at runtime.
        Self.installRemoteCommands { [weak self] command in
            Task { @MainActor in self?.onRemoteCommand?(command) }
        }
    }

    nonisolated private static func installRemoteCommands(_ send: @escaping @Sendable (RemoteCommand) -> Void) {
        let c = MPRemoteCommandCenter.shared()

        func add(_ command: MPRemoteCommand, _ make: @escaping (MPRemoteCommandEvent) -> RemoteCommand?) {
            command.isEnabled = true
            command.addTarget { event in
                guard let mapped = make(event) else { return .commandFailed }
                send(mapped)
                return .success
            }
        }

        add(c.playCommand) { _ in RemoteCommand.play }
        add(c.pauseCommand) { _ in RemoteCommand.pause }
        add(c.togglePlayPauseCommand) { _ in RemoteCommand.togglePlayPause }

        c.skipForwardCommand.preferredIntervals = [NSNumber(value: skipForwardSeconds)]
        add(c.skipForwardCommand) { event in
            guard let e = event as? MPSkipIntervalCommandEvent else { return nil }
            return RemoteCommand.skip(e.interval)
        }
        c.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipBackSeconds)]
        add(c.skipBackwardCommand) { event in
            guard let e = event as? MPSkipIntervalCommandEvent else { return nil }
            return RemoteCommand.skip(-e.interval)
        }

        add(c.changePlaybackPositionCommand) { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return nil }
            return RemoteCommand.seek(e.positionTime)
        }

        c.changePlaybackRateCommand.supportedPlaybackRates = supportedRates.map { NSNumber(value: $0) }
        add(c.changePlaybackRateCommand) { event in
            guard let e = event as? MPChangePlaybackRateCommandEvent else { return nil }
            return RemoteCommand.setRate(e.playbackRate)
        }

        // Apple Podcasts shows ±15/30 on the lock screen, not track skipping.
        c.nextTrackCommand.isEnabled = false
        c.previousTrackCommand.isEnabled = false
    }

    // MARK: Now Playing

    func updateNowPlaying(_ metadata: NowPlayingMetadata?) {
        let center = MPNowPlayingInfoCenter.default()
        guard let m = metadata else {
            center.nowPlayingInfo = nil
            currentArtworkURL = nil
            artworkTask?.cancel()
            return
        }

        var info = center.nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = m.title
        info[MPMediaItemPropertyArtist] = m.showTitle
        info[MPMediaItemPropertyAlbumTitle] = m.showTitle
        info[MPMediaItemPropertyPlaybackDuration] = m.duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = m.elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = Double(m.rate)
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(m.defaultRate)
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if m.artworkURL != currentArtworkURL { info[MPMediaItemPropertyArtwork] = nil }
        center.nowPlayingInfo = info
        center.playbackState = m.rate > 0 ? .playing : .paused

        if let url = m.artworkURL, url != currentArtworkURL {
            currentArtworkURL = url
            artworkTask?.cancel()
            artworkTask = Task { [weak self] in
                guard let image = await ArtworkLoader.shared.image(for: url), !Task.isCancelled else { return }
                guard let self, self.currentArtworkURL == url else { return }
                let artwork = ArtworkLoader.mediaArtwork(for: image)
                var updated = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                updated[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
            }
        }
    }
}

/// Small in-memory + URLCache-backed artwork loader.
final class ArtworkLoader {
    static let shared = ArtworkLoader()
    private let cache = NSCache<NSURL, UIImage>()

    /// Built outside any actor-isolated context: MediaPlayer calls the handler from a background queue.
    static func mediaArtwork(for image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    func image(for url: URL) async -> UIImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}
