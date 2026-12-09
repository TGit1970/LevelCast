import Foundation

/// A compact, serialisable loudness measurement of a whole episode.
///
/// BS.1770 measures loudness over 400 ms blocks with 75 % overlap, i.e. one block
/// every 100 ms. We store the K-weighted mean-square energy of each 100 ms *hop*;
/// a block is the mean of 4 consecutive hops. That is all the information needed
/// to answer "how loud is the time range A…B?" later, for any set of ad ranges,
/// without decoding the audio again. (~36 000 doubles per hour of audio.)
public struct LoudnessProfile: Codable, Equatable, Sendable {
    public static let hopsPerBlock = 4

    public let sampleRate: Double
    /// Seconds per hop (≈ 0.1; exact value depends on sample rate rounding).
    public let hopDuration: TimeInterval
    /// Sum over channels of the K-weighted mean square of each hop.
    public let hopEnergies: [Double]

    public init(sampleRate: Double, hopDuration: TimeInterval, hopEnergies: [Double]) {
        self.sampleRate = sampleRate
        self.hopDuration = hopDuration
        self.hopEnergies = hopEnergies
    }

    public var duration: TimeInterval { Double(hopEnergies.count) * hopDuration }

    public var blockCount: Int { max(0, hopEnergies.count - (Self.hopsPerBlock - 1)) }

    /// Energy of the 400 ms block that starts at hop `index`.
    public func blockEnergy(at index: Int) -> Double {
        var sum = 0.0
        for i in index..<(index + Self.hopsPerBlock) { sum += hopEnergies[i] }
        return sum / Double(Self.hopsPerBlock)
    }

    /// Start / end time (seconds) of the block at `index`.
    public func blockTimeRange(at index: Int) -> Range<TimeInterval> {
        (Double(index) * hopDuration)..<(Double(index + Self.hopsPerBlock) * hopDuration)
    }

    /// Gated integrated loudness (LUFS) of the blocks that lie *entirely inside*
    /// at least one of `ranges`. Pass nil for the whole programme.
    /// Returns nil if there is no measurable audio (too short, or silence).
    public func integratedLoudness(in ranges: [Range<TimeInterval>]? = nil) -> Double? {
        var energies: [Double] = []
        energies.reserveCapacity(blockCount)
        let eps = 1e-6
        for j in 0..<blockCount {
            if let ranges {
                let block = blockTimeRange(at: j)
                let inside = ranges.contains { block.lowerBound >= $0.lowerBound - eps && block.upperBound <= $0.upperBound + eps }
                if !inside { continue }
            }
            energies.append(blockEnergy(at: j))
        }
        return LoudnessMath.gatedLoudness(blockEnergies: energies)
    }
}
