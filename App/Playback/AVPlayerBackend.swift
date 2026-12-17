import AVFoundation
import Foundation
import LoudnessKit

/// AVPlayer-based backend.
///
/// Gain is applied with an `AVAudioMix` (sample-accurate volume ramps evaluated inside
/// the media pipeline — so it keeps working with the screen locked). If the audio track
/// can't be loaded for the mix, we fall back to driving `AVPlayer.volume` from the
/// periodic time observer (coarser, but still functional).
@MainActor
final class AVPlayerBackend: PlayerBackend {
    var onEvent: ((PlayerBackendEvent) -> Void)?

    private let player = AVPlayer()
    private var item: AVPlayerItem?
    private var itemObservation: NSKeyValueObservation?
    private var durationObservation: NSKeyValueObservation?
    private var transportObservation: NSKeyValueObservation?
    /// Set while a seek is in flight, so periodic ticks don't report the old position and
    /// make the scrubber snap back before the seek lands.
    private var seekTarget: TimeInterval?
    private var seekGeneration = 0
    private var timeToken: Any?
    private var notificationTokens: [NSObjectProtocol] = []

    private var loadGeneration = 0
    private var mixGeneration = 0
    private var pendingStart: TimeInterval = 0
    private var envelope: GainEnvelope?
    private var usesVolumeFallback = false
    /// Fires exactly at each gain change while `player.volume` drives the gain.
    private var boundaryToken: Any?

    init() {
        // Lets AVPlayer buffer enough to avoid stutter on slow networks (it reports `.buffering` meanwhile).
        player.automaticallyWaitsToMinimizeStalling = true

        timeToken = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.handleTick(time) }
        }

        transportObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            // Re-read the status when the hop to the main actor lands, so a burst of quick
            // pause/play toggles can never deliver a stale value.
            Task { @MainActor in self?.emitTransport() }
        }
    }

    // MARK: PlayerBackend

    var currentTime: TimeInterval {
        let t = player.currentTime().seconds
        return t.isFinite ? max(0, t) : 0
    }

    func load(url: URL, startPosition: TimeInterval) {
        unload()
        loadGeneration += 1
        let generation = loadGeneration
        pendingStart = max(0, startPosition)
        envelope = nil

        let asset = AVURLAsset(url: url)
        let newItem = AVPlayerItem(asset: asset)
        newItem.audioTimePitchAlgorithm = .timeDomain     // best quality for speech at 0.5–3×
        item = newItem

        itemObservation = newItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in self?.itemStatusChanged(observed, generation: generation) }
        }
        durationObservation = newItem.observe(\.duration, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, generation == self.loadGeneration, observed === self.item else { return }
                let d = observed.duration.seconds
                if d.isFinite, d > 0 { self.onEvent?(.duration(d)) }
            }
        }

        let center = NotificationCenter.default
        notificationTokens = [
            center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: newItem, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onEvent?(.ended) }
            },
            center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: newItem, queue: .main) { [weak self] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                MainActor.assumeIsolated { self?.onEvent?(.failed(.from(error))) }
            }
        ]

        player.replaceCurrentItem(with: newItem)
    }

    func play(rate: Float) {
        player.defaultRate = rate
        player.rate = rate
    }

    func pause() {
        player.pause()
    }

    func seek(to time: TimeInterval) {
        let clamped = max(0, time)
        seekGeneration += 1
        let generation = seekGeneration
        seekTarget = clamped
        // A little tolerance keeps seeks in streamed MP3s fast; exact (zero) tolerance can make
        // AVPlayer read the file from the start, which looks like the scrubber "not working".
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self, generation == self.seekGeneration else { return }
                self.seekTarget = nil
                self.updateFallbackVolume(at: self.currentTime)
                self.onEvent?(.time(self.currentTime))
            }
        }
    }

    func setGainEnvelope(_ envelope: GainEnvelope?) {
        self.envelope = (envelope?.isUnity ?? true) ? nil : envelope
        applyEnvelope()
    }

    func unload() {
        itemObservation = nil
        durationObservation = nil
        seekTarget = nil
        seekGeneration += 1
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
        notificationTokens = []
        player.pause()
        player.replaceCurrentItem(with: nil)
        item = nil
        usesVolumeFallback = false
        removeBoundaryObserver()
        player.volume = 1
        mixGeneration += 1
    }

    // MARK: Internals

    private func itemStatusChanged(_ observed: AVPlayerItem, generation: Int) {
        guard generation == loadGeneration, observed === item else { return }
        switch observed.status {
        case .readyToPlay:
            let d = observed.duration.seconds
            let duration: TimeInterval? = d.isFinite && d > 0 ? d : nil
            let start = pendingStart
            pendingStart = 0
            Task { @MainActor [self] in
                if start > 0.5 {
                    _ = await player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                }
                guard generation == loadGeneration else { return }
                applyEnvelope()
                onEvent?(.ready(duration: duration))
            }
        case .failed:
            onEvent?(.failed(.from(observed.error)))
        default:
            break
        }
    }

    private func emitTransport() {
        switch player.timeControlStatus {
        case .playing: onEvent?(.transport(isPlaying: true, isBuffering: false))
        case .waitingToPlayAtSpecifiedRate: onEvent?(.transport(isPlaying: false, isBuffering: true))
        case .paused: onEvent?(.transport(isPlaying: false, isBuffering: false))
        @unknown default: break
        }
    }

    private func handleTick(_ time: CMTime) {
        let t = time.seconds
        guard t.isFinite else { return }
        updateFallbackVolume(at: t)
        guard seekTarget == nil else { return }   // the engine already shows the seek target
        onEvent?(.time(max(0, t)))
    }

    private func applyEnvelope() {
        guard let item else { return }
        mixGeneration += 1
        let generation = mixGeneration

        removeBoundaryObserver()
        guard let envelope else {
            item.audioMix = nil
            usesVolumeFallback = false
            player.volume = 1
            return
        }

        // AVAudioMix is only honoured for local files; on a streamed (http) item AVPlayer
        // silently ignores it and ads played at full volume. Streamed items use the volume path.
        if let url = (item.asset as? AVURLAsset)?.url, !url.isFileURL {
            item.audioMix = nil
            useVolumeFallback(envelope)
            return
        }

        Task { @MainActor [self] in
            do {
                let tracks = try await item.asset.loadTracks(withMediaType: .audio)
                guard generation == mixGeneration, item === self.item else { return }
                guard let track = tracks.first else { throw PlaybackError.unsupportedFormat }

                let params = AVMutableAudioMixInputParameters(track: track)
                params.setVolume(Float(envelope.initialGain), at: .zero)
                for ramp in envelope.ramps {
                    let start = max(0, ramp.start)
                    guard ramp.end > start else { continue }
                    params.setVolumeRamp(
                        fromStartVolume: Float(ramp.from),
                        toEndVolume: Float(ramp.to),
                        timeRange: CMTimeRange(
                            start: CMTime(seconds: start, preferredTimescale: 600),
                            end: CMTime(seconds: ramp.end, preferredTimescale: 600)
                        )
                    )
                }
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                item.audioMix = mix
                usesVolumeFallback = false
                player.volume = 1
            } catch {
                guard generation == mixGeneration else { return }
                item.audioMix = nil
                useVolumeFallback(envelope)
            }
        }
    }

    /// Drives the gain with `player.volume`: set exactly at every gain change by a boundary
    /// observer (so an ad is turned down the moment it starts), and kept up to date by the
    /// 4 Hz tick and after every seek.
    private func useVolumeFallback(_ envelope: GainEnvelope) {
        usesVolumeFallback = true
        removeBoundaryObserver()
        var times: [NSValue] = []
        for ramp in envelope.ramps {
            for t in [ramp.start, (ramp.start + ramp.end) / 2, ramp.end] where t > 0 {
                times.append(NSValue(time: CMTime(seconds: t, preferredTimescale: 600)))
            }
        }
        if !times.isEmpty {
            boundaryToken = player.addBoundaryTimeObserver(forTimes: times, queue: .main) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateFallbackVolume(at: self.currentTime)
                }
            }
        }
        updateFallbackVolume(at: currentTime)
    }

    private func updateFallbackVolume(at t: TimeInterval) {
        guard usesVolumeFallback, let envelope else { return }
        player.volume = Float(min(1, max(0, envelope.gain(at: t))))
    }

    private func removeBoundaryObserver() {
        if let boundaryToken { player.removeTimeObserver(boundaryToken) }
        boundaryToken = nil
    }
}
