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
    private var transportObservation: NSKeyValueObservation?
    private var timeToken: Any?
    private var notificationTokens: [NSObjectProtocol] = []

    private var loadGeneration = 0
    private var mixGeneration = 0
    private var pendingStart: TimeInterval = 0
    private var envelope: GainEnvelope?
    private var usesVolumeFallback = false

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
        let target = CMTime(seconds: max(0, time), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            Task { @MainActor in
                guard let self else { return }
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
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
        notificationTokens = []
        player.pause()
        player.replaceCurrentItem(with: nil)
        item = nil
        usesVolumeFallback = false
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
        if usesVolumeFallback, let envelope {
            player.volume = Float(min(1, envelope.gain(at: t)))
        }
        onEvent?(.time(max(0, t)))
    }

    private func applyEnvelope() {
        guard let item else { return }
        mixGeneration += 1
        let generation = mixGeneration

        guard let envelope else {
            item.audioMix = nil
            usesVolumeFallback = false
            player.volume = 1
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
                usesVolumeFallback = true
            }
        }
    }
}
