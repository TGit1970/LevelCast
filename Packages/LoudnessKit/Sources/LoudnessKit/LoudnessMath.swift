import Foundation

/// Unit conversions and the gating algorithm from ITU-R BS.1770-4 / EBU R128.
public enum LoudnessMath {
    /// The constant offset in the BS.1770 loudness formula: L = -0.691 + 10·log10(Σ G·z).
    public static let offset: Double = -0.691
    /// Absolute gate (LUFS). Blocks quieter than this are ignored (digital silence, room tone).
    public static let absoluteGateLUFS: Double = -70
    /// Relative gate, in LU below the absolute-gated mean.
    public static let relativeGateLU: Double = 10

    /// Mean-square energy → LUFS. Zero energy is -infinity.
    public static func lufs(fromEnergy energy: Double) -> Double {
        energy > 0 ? offset + 10 * log10(energy) : -.infinity
    }

    /// LUFS → mean-square energy.
    public static func energy(fromLUFS lufs: Double) -> Double {
        pow(10, (lufs - offset) / 10)
    }

    public static func linear(fromDB db: Double) -> Double { pow(10, db / 20) }

    public static func db(fromLinear linear: Double) -> Double {
        linear > 0 ? 20 * log10(linear) : -.infinity
    }

    /// Two-stage gated loudness of a set of 400 ms block energies (BS.1770-4 §5.1).
    /// Returns nil when every block is below the absolute gate (i.e. silence).
    public static func gatedLoudness(blockEnergies: [Double]) -> Double? {
        let absoluteThreshold = energy(fromLUFS: absoluteGateLUFS)
        let absGated = blockEnergies.filter { $0 > absoluteThreshold }
        guard !absGated.isEmpty else { return nil }

        let absMean = absGated.reduce(0, +) / Double(absGated.count)
        let relativeThreshold = absMean * pow(10, -relativeGateLU / 10)
        let relGated = absGated.filter { $0 > relativeThreshold }
        guard !relGated.isEmpty else { return nil }

        let mean = relGated.reduce(0, +) / Double(relGated.count)
        return lufs(fromEnergy: mean)
    }
}
