import Foundation

/// Direct-form biquad coefficients, normalised so a0 == 1.
public struct BiquadCoefficients: Equatable {
    public var b0: Double, b1: Double, b2: Double
    public var a1: Double, a2: Double
}

/// The two-stage "K" weighting filter from ITU-R BS.1770-4:
///   stage 1: high-shelf (+4 dB, models head diffraction)
///   stage 2: RLB high-pass (~38 Hz)
/// Coefficients are derived for any sample rate using the bilinear transform
/// (same parameters as libebur128), so 44.1 kHz, 48 kHz etc. are all exact.
public enum KWeighting {
    public static func stage1(sampleRate fs: Double) -> BiquadCoefficients {
        let f0 = 1681.974450955533
        let gain = 3.999843853973347
        let q = 0.7071752369554196

        let k = tan(Double.pi * f0 / fs)
        let vh = pow(10, gain / 20)
        let vb = pow(vh, 0.4996667741545416)
        let a0 = 1 + k / q + k * k

        return BiquadCoefficients(
            b0: (vh + vb * k / q + k * k) / a0,
            b1: 2 * (k * k - vh) / a0,
            b2: (vh - vb * k / q + k * k) / a0,
            a1: 2 * (k * k - 1) / a0,
            a2: (1 - k / q + k * k) / a0
        )
    }

    public static func stage2(sampleRate fs: Double) -> BiquadCoefficients {
        let f0 = 38.13547087602444
        let q = 0.5003270373238773

        let k = tan(Double.pi * f0 / fs)
        let a0 = 1 + k / q + k * k

        return BiquadCoefficients(
            b0: 1, b1: -2, b2: 1,
            a1: 2 * (k * k - 1) / a0,
            a2: (1 - k / q + k * k) / a0
        )
    }
}

/// One biquad section, transposed direct form II (good numerical behaviour in Double).
struct Biquad {
    let c: BiquadCoefficients
    private var z1 = 0.0
    private var z2 = 0.0

    init(_ c: BiquadCoefficients) { self.c = c }

    @inline(__always)
    mutating func process(_ x: Double) -> Double {
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        return y
    }
}

/// Per-channel K-weighting filter state.
public struct KWeightingFilter {
    private var shelf: Biquad
    private var highPass: Biquad

    public init(sampleRate: Double) {
        shelf = Biquad(KWeighting.stage1(sampleRate: sampleRate))
        highPass = Biquad(KWeighting.stage2(sampleRate: sampleRate))
    }

    @inline(__always)
    public mutating func process(_ x: Double) -> Double {
        highPass.process(shelf.process(x))
    }
}
