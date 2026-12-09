import XCTest
@testable import LoudnessKit

final class KWeightingTests: XCTestCase {
    /// Reference coefficients for 48 kHz published in ITU-R BS.1770-4 (Tables 1 & 2).
    func testCoefficientsMatchITUReferenceAt48k() {
        let s1 = KWeighting.stage1(sampleRate: 48_000)
        XCTAssertEqual(s1.b0, 1.53512485958697, accuracy: 1e-6)
        XCTAssertEqual(s1.b1, -2.69169618940638, accuracy: 1e-6)
        XCTAssertEqual(s1.b2, 1.19839281085285, accuracy: 1e-6)
        XCTAssertEqual(s1.a1, -1.69065929318241, accuracy: 1e-6)
        XCTAssertEqual(s1.a2, 0.73248077421585, accuracy: 1e-6)

        let s2 = KWeighting.stage2(sampleRate: 48_000)
        XCTAssertEqual(s2.a1, -1.99004745483398, accuracy: 1e-6)
        XCTAssertEqual(s2.a2, 0.99007225036621, accuracy: 1e-6)
    }
}

final class LoudnessMeterTests: XCTestCase {
    /// EBU Tech 3341: a stereo 1 kHz sine at -20 dBFS peak per channel measures -20 LUFS
    /// (two channels sum their power, which offsets the sine's -3 dB RMS).
    func testStereoSineCalibration() throws {
        let profile = TestSignals.profile(of: TestSignals.sine(dBFS: -20, seconds: 10))
        let lufs = try XCTUnwrap(profile.integratedLoudness())
        XCTAssertEqual(lufs, -20.0, accuracy: 0.1)
    }

    func testDoublingAmplitudeAddsSixDecibels() throws {
        let quiet = try XCTUnwrap(TestSignals.profile(of: TestSignals.sine(dBFS: -30, seconds: 6)).integratedLoudness())
        let loud = try XCTUnwrap(TestSignals.profile(of: TestSignals.sine(dBFS: -24, seconds: 6)).integratedLoudness())
        XCTAssertEqual(loud - quiet, 6.0, accuracy: 0.05)
    }

    func testSampleRateIndependence() throws {
        let at44 = TestSignals.profile(of: TestSignals.sine(dBFS: -23, seconds: 8, sampleRate: 44_100), sampleRate: 44_100)
        let lufs = try XCTUnwrap(at44.integratedLoudness())
        XCTAssertEqual(lufs, -23.0, accuracy: 0.1)
    }

    func testSilenceHasNoLoudness() {
        let profile = TestSignals.profile(of: TestSignals.silence(seconds: 5))
        XCTAssertNil(profile.integratedLoudness())
    }

    func testTooShortToMeasureIsNil() {
        // Less than one 400 ms block.
        let profile = TestSignals.profile(of: TestSignals.sine(dBFS: -20, seconds: 0.3))
        XCTAssertNil(profile.integratedLoudness())
    }

    func testAbsoluteGateIgnoresSilence() throws {
        let tone = TestSignals.sine(dBFS: -20, seconds: 5)
        let mixed = tone + TestSignals.silence(seconds: 10)
        let lufs = try XCTUnwrap(TestSignals.profile(of: mixed).integratedLoudness())
        // Three partially-filled blocks at the tone/silence edge pull the mean down by ~0.13 dB.
        XCTAssertEqual(lufs, -20.0, accuracy: 0.3)
    }

    func testRelativeGateIgnoresMuchQuieterPassages() throws {
        // A passage 25 LU below the main programme must not drag the result down.
        let main = TestSignals.sine(dBFS: -20, seconds: 10)
        let quiet = TestSignals.sine(dBFS: -45, seconds: 10)
        let lufs = try XCTUnwrap(TestSignals.profile(of: main + quiet).integratedLoudness())
        XCTAssertEqual(lufs, -20.0, accuracy: 0.15)
    }

    func testRangeLoudnessSeparatesSegments() throws {
        // 0-10 s at -30 dBFS ("show"), 10-20 s at -20 dBFS ("ad").
        let samples = TestSignals.sine(dBFS: -30, seconds: 10) + TestSignals.sine(dBFS: -20, seconds: 10)
        let profile = TestSignals.profile(of: samples)
        let show = try XCTUnwrap(profile.integratedLoudness(in: [0..<10]))
        let ad = try XCTUnwrap(profile.integratedLoudness(in: [10..<20]))
        XCTAssertEqual(show, -30, accuracy: 0.15)
        XCTAssertEqual(ad, -20, accuracy: 0.15)
    }

    func testChunkSizeDoesNotChangeResult() throws {
        let samples = TestSignals.sine(dBFS: -18, seconds: 4)
        let whole = LoudnessMeter(sampleRate: 48_000, channelCount: 2)
        whole.process(interleaved: samples)
        let chunked = TestSignals.profile(of: samples)
        XCTAssertEqual(whole.finish().hopEnergies.count, chunked.hopEnergies.count)
        let a = try XCTUnwrap(whole.finish().integratedLoudness())
        let b = try XCTUnwrap(chunked.integratedLoudness())
        XCTAssertEqual(a, b, accuracy: 1e-9)
    }

    func testNonFiniteSamplesAreTreatedAsSilence() {
        var samples = TestSignals.sine(dBFS: -20, seconds: 2)
        samples[100] = .nan
        samples[101] = .infinity
        let profile = TestSignals.profile(of: samples)
        XCTAssertTrue(profile.hopEnergies.allSatisfy { $0.isFinite })
    }

    func testProfileRoundTripsThroughCodable() throws {
        let profile = TestSignals.profile(of: TestSignals.sine(dBFS: -20, seconds: 2))
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(LoudnessProfile.self, from: data)
        XCTAssertEqual(decoded, profile)
    }
}
