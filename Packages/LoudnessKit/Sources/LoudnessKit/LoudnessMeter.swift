import Foundation

/// Streaming BS.1770 meter. Feed it interleaved Float PCM in any chunk size,
/// call `finish()` to get a `LoudnessProfile`.
///
/// All channels are weighted 1.0 (correct for mono/stereo; no surround weighting).
/// Callers should decode to stereo: a mono podcast then measures as dual-mono,
/// which is how it is actually reproduced on both speakers.
public final class LoudnessMeter {
    public let sampleRate: Double
    public let channelCount: Int

    private var filters: [KWeightingFilter]
    private let hopLength: Int
    private var frameInHop = 0
    private var hopAccumulator = 0.0
    private var hopEnergies: [Double] = []

    public init(sampleRate: Double, channelCount: Int) {
        precondition(sampleRate > 0, "sampleRate must be positive")
        precondition(channelCount >= 1, "need at least one channel")
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.filters = Array(repeating: KWeightingFilter(sampleRate: sampleRate), count: channelCount)
        self.hopLength = max(1, Int((sampleRate * 0.1).rounded()))
    }

    /// Number of complete hops processed so far.
    public var processedHops: Int { hopEnergies.count }

    public func process(interleaved samples: UnsafeBufferPointer<Float>) {
        let frames = samples.count / channelCount
        var index = 0
        for _ in 0..<frames {
            for channel in 0..<channelCount {
                let raw = Double(samples[index])
                index += 1
                let x = raw.isFinite ? raw : 0
                let y = filters[channel].process(x)
                hopAccumulator += y * y
            }
            frameInHop += 1
            if frameInHop == hopLength {
                hopEnergies.append(hopAccumulator / Double(hopLength))
                hopAccumulator = 0
                frameInHop = 0
            }
        }
    }

    public func process(interleaved samples: [Float]) {
        samples.withUnsafeBufferPointer { process(interleaved: $0) }
    }

    /// Returns the profile for everything processed so far. A trailing partial hop is dropped.
    public func finish() -> LoudnessProfile {
        LoudnessProfile(
            sampleRate: sampleRate,
            hopDuration: Double(hopLength) / sampleRate,
            hopEnergies: hopEnergies
        )
    }
}
