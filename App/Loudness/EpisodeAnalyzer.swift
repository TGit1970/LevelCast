import AVFoundation
import Foundation
import LoudnessKit

enum AnalysisError: LocalizedError, Equatable {
    case noAudioTrack
    case readerFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "The episode has no readable audio."
        case .readerFailed(let m): return "The episode's audio couldn't be analyzed. \(m)"
        }
    }
}

final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        value = true
    }
}

protocol EpisodeAnalyzing {
    /// Decodes the whole file and measures it. `progress` is 0…1 and may be called from any thread.
    func analyze(fileURL: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LoudnessProfile
}

/// Decodes with AVAssetReader (hardware-accelerated, handles MP3/AAC/ALAC/…) to 48 kHz stereo
/// Float32 and streams it into `LoudnessMeter`. Decoding to a fixed format means mono shows are
/// measured as dual-mono (which is how they are actually played) and that K-weighting
/// always runs at the reference rate.
struct AVAssetReaderEpisodeAnalyzer: EpisodeAnalyzing {
    static let sampleRate = 48_000.0
    static let channels = 2

    func analyze(fileURL: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LoudnessProfile {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AnalysisError.noAudioTrack
        }
        let totalSeconds = (try? await asset.load(.duration).seconds) ?? 0

        // Decoding is CPU-bound and `copyNextSampleBuffer` blocks, so keep it off the cooperative pool.
        // Detached tasks do not inherit cancellation, so bridge it with an explicit flag.
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                try Self.run(asset: asset, track: track, totalSeconds: totalSeconds,
                             isCancelled: { flag.isCancelled }, progress: progress)
            }.value
        } onCancel: {
            flag.cancel()
        }
    }

    private static func run(asset: AVURLAsset, track: AVAssetTrack, totalSeconds: Double,
                            isCancelled: @Sendable () -> Bool,
                            progress: @Sendable (Double) -> Void) throws -> LoudnessProfile {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw AnalysisError.readerFailed(error.localizedDescription)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AnalysisError.readerFailed("Unsupported audio format.") }
        reader.add(output)
        guard reader.startReading() else {
            throw AnalysisError.readerFailed(reader.error?.localizedDescription ?? "Could not start reading.")
        }

        let meter = LoudnessMeter(sampleRate: sampleRate, channelCount: channels)
        var scratch = [Float]()
        var lastReported = 0.0

        while true {
            if isCancelled() {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let buffer = output.copyNextSampleBuffer() else { break }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }

            let byteCount = CMBlockBufferGetDataLength(block)
            let floatCount = byteCount / MemoryLayout<Float>.size
            guard floatCount > 0 else { continue }
            if scratch.count < floatCount { scratch = [Float](repeating: 0, count: floatCount) }

            // Copy rather than borrow a pointer: the block buffer may be non-contiguous.
            let status = scratch.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: floatCount * MemoryLayout<Float>.size,
                                           destination: raw.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else {
                throw AnalysisError.readerFailed("Could not read decoded audio (\(status)).")
            }
            scratch.withUnsafeBufferPointer { all in
                meter.process(interleaved: UnsafeBufferPointer(rebasing: all[0..<floatCount]))
            }

            if totalSeconds > 0 {
                let fraction = min(1, Double(meter.processedHops) * 0.1 / totalSeconds)
                if fraction - lastReported >= 0.01 {
                    lastReported = fraction
                    progress(fraction)
                }
            }
        }

        switch reader.status {
        case .completed:
            progress(1)
            return meter.finish()
        case .cancelled:
            throw CancellationError()
        default:
            throw AnalysisError.readerFailed(reader.error?.localizedDescription ?? "Unknown error.")
        }
    }
}
