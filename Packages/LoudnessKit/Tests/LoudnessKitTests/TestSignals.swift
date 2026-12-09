import Foundation
@testable import LoudnessKit

/// Synthetic signal helpers. Everything is generated at 48 kHz stereo (interleaved).
enum TestSignals {
    static let sampleRate = 48_000.0

    /// Stereo sine, `dBFS` is the *peak* level on each channel.
    static func sine(frequency: Double = 1000, dBFS: Double, seconds: Double, sampleRate: Double = TestSignals.sampleRate) -> [Float] {
        let amplitude = pow(10, dBFS / 20)
        let frames = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: frames * 2)
        for n in 0..<frames {
            let v = Float(amplitude * sin(2 * Double.pi * frequency * Double(n) / sampleRate))
            out[2 * n] = v
            out[2 * n + 1] = v
        }
        return out
    }

    static func silence(seconds: Double, sampleRate: Double = TestSignals.sampleRate) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * sampleRate) * 2)
    }

    static func profile(of samples: [Float], sampleRate: Double = TestSignals.sampleRate) -> LoudnessProfile {
        let meter = LoudnessMeter(sampleRate: sampleRate, channelCount: 2)
        // Feed in odd-sized chunks to prove chunk boundaries don't matter.
        var offset = 0
        let chunk = 4_098
        while offset < samples.count {
            let end = min(offset + chunk, samples.count)
            meter.process(interleaved: Array(samples[offset..<end]))
            offset = end
        }
        return meter.finish()
    }
}
