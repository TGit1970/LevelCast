import XCTest
@testable import LoudnessKit

final class LoudStretchDetectorTests: XCTestCase {
    /// A synthetic episode: speech-like audio (alternating 0.6 s talk / 0.4 s pause, with the talk
    /// level wobbling ±2 LU second to second) at `showLUFS`, with `loud` ranges at their own level.
    private func episode(seconds: Int, showLUFS: Double = -20,
                         loud: [(Range<Int>, Double)] = [], seed: UInt64 = 1) -> LoudnessProfile {
        var rng = seed
        func wobble() -> Double {     // deterministic pseudo-random in -2…2
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Double(rng >> 33) / Double(UInt32.max >> 1) * 4 - 2
        }
        var hops: [Double] = []
        for s in 0..<seconds {
            let level = loud.first { $0.0.contains(s) }?.1 ?? showLUFS
            let thisSecond = level + wobble()
            for h in 0..<10 {
                hops.append(h < 6 ? LoudnessMath.energy(fromLUFS: thisSecond) : LoudnessMath.energy(fromLUFS: -60))
            }
        }
        return LoudnessProfile(sampleRate: 48_000, hopDuration: 0.1, hopEnergies: hops)
    }

    func testFindsALoudAdBreak() {
        let profile = episode(seconds: 1800, loud: [(600..<690, -14)])
        let found = LoudStretchDetector().detect(in: profile)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.source, .loudness)
        XCTAssertEqual(found.first?.start ?? 0, 600, accuracy: 2)
        XCTAssertEqual(found.first?.end ?? 0, 690, accuracy: 2)
    }

    func testFindsSeveralBreaks() {
        let profile = episode(seconds: 3600, loud: [(30..<120, -15), (1500..<1620, -14), (3000..<3060, -13)])
        let found = LoudStretchDetector().detect(in: profile)
        XCTAssertEqual(found.count, 3)
        for (seg, expected) in zip(found, [(30.0, 120.0), (1500, 1620), (3000, 3060)]) {
            XCTAssertEqual(seg.start, expected.0, accuracy: 2)
            XCTAssertEqual(seg.end, expected.1, accuracy: 2)
        }
    }

    func testIgnoresShortLoudMoments() {
        // Shouting matches and laughs: loud, but only for a few seconds at a time.
        let profile = episode(seconds: 1800, loud: [(300..<308, -12), (900..<910, -13), (1200..<1205, -10)])
        XCTAssertTrue(LoudStretchDetector().detect(in: profile).isEmpty)
    }

    func testIgnoresAHeatedArgument() {
        // A minute and a half of raised voices: louder overall, but swinging ±5 LU second to
        // second like conversation does, unlike a compressed ad. (Seen in a real episode.)
        let swings = (600..<690).map { s in (s..<(s + 1), s % 4 < 2 ? -13.0 : -23.0) }
        XCTAssertTrue(LoudStretchDetector().detect(in: episode(seconds: 1800, loud: swings)).isEmpty)
    }

    func testKeepsAModeratelyLoudButSteadyAd() {
        // Only 4.5 LU hotter, but flat like a produced spot.
        let found = LoudStretchDetector().detect(in: episode(seconds: 1800, loud: [(600..<660, -15.5)]))
        XCTAssertEqual(found.count, 1)
    }

    func testOnlySteadyAndMuchLouderStretchesAreClearCut() {
        let profile = episode(seconds: 3600, loud: [
            (600..<660, -12),                                                   // +8, steady: clear-cut
            (1200..<1260, -16),                                                 // +4, steady: level only
        ] + (2400..<2490).map { s in (s..<(s + 1), s % 4 < 2 ? -8.0 : -18.0) }) // +8 but swinging: level only
        let found = LoudStretchDetector().detectStretches(in: profile)
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(found.map(\.isClearCut), [true, false, false])
    }

    func testVeryFlatModeratelyLouderSpotIsClearCut() {
        // +5.5 LU and almost no variation: a produced spot (seen in a real episode).
        var hops: [Double] = []
        for s in 0..<1800 {
            let inAd = (600..<630).contains(s)
            let level = inAd ? -14.5 : -20 + Double((s * 7919) % 9) / 2 - 2   // show wobbles ±2
            for h in 0..<10 { hops.append(LoudnessMath.energy(fromLUFS: inAd || h < 6 ? level : -60)) }
        }
        let found = LoudStretchDetector().detectStretches(in: LoudnessProfile(sampleRate: 48_000, hopDuration: 0.1, hopEnergies: hops))
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.isClearCut, true)
    }

    func testIgnoresSlightlyLouderStretches() {
        // 2 LU hotter is within normal variation between speakers; leave it alone.
        let profile = episode(seconds: 1800, loud: [(600..<700, -18)])
        XCTAssertTrue(LoudStretchDetector().detect(in: profile).isEmpty)
    }

    func testIgnoresQuieterStretches() {
        let profile = episode(seconds: 1800, loud: [(600..<700, -28)])
        XCTAssertTrue(LoudStretchDetector().detect(in: profile).isEmpty)
    }

    func testEvenShowHasNoDetections() {
        XCTAssertTrue(LoudStretchDetector().detect(in: episode(seconds: 3600, seed: 7)).isEmpty)
    }

    func testFollowsAShowWhoseLevelDrifts() {
        // The show gets 5 LU louder in its second half (new segment, different mic):
        // that is a change of show level, not an ad.
        let profile = episode(seconds: 3600, loud: [(1800..<3600, -15)])
        XCTAssertTrue(LoudStretchDetector().detect(in: profile).isEmpty)
    }

    func testBridgesThePauseBetweenTwoAds() {
        var loud: [(Range<Int>, Double)] = [(600..<640, -14), (643..<690, -14)]
        loud.append((640..<643, -40))   // near-silence between the two spots
        let found = LoudStretchDetector().detect(in: episode(seconds: 1800, loud: loud))
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.start ?? 0, 600, accuracy: 2)
        XCTAssertEqual(found.first?.end ?? 0, 690, accuracy: 2)
    }

    func testTooShortEpisodeAndSilence() {
        XCTAssertTrue(LoudStretchDetector().detect(in: episode(seconds: 10)).isEmpty)
        let silence = LoudnessProfile(sampleRate: 48_000, hopDuration: 0.1, hopEnergies: Array(repeating: 0, count: 6000))
        XCTAssertTrue(LoudStretchDetector().detect(in: silence).isEmpty)
    }

    func testDetectedBreakIsTurnedDownToTheShow() {
        let profile = episode(seconds: 1800, loud: [(600..<690, -14)])
        let ads = LoudStretchDetector().detect(in: profile)
        let plan = GainPlanner(maxBoostDB: 0).plan(profile: profile, ads: ads, duration: nil, settings: LoudnessSettings())
        let adGain = plan.segments.first { $0.kind == .ad }?.gainDB ?? 0
        XCTAssertEqual(adGain, -6, accuracy: 1.5)
        XCTAssertEqual(plan.segments.first { $0.kind == .content }?.gainDB, 0)
    }

    func testSteadyAdAFewDBLouderIsSkippable() {
        // +5 LU and ad-steady (seen in real VINCE and Timcast IRL breaks).
        let found = LoudStretchDetector().detectStretches(in: episode(seconds: 1800, loud: [(600..<660, -15)]))
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.isClearCut, true)
    }

    func testShortLoudMusicIsLeveledButNotAnAd() {
        // A 14 s music sting, 7 LU hotter: turned down, but neither listed as an ad nor skipped.
        let found = LoudStretchDetector().detectStretches(in: episode(seconds: 1800, loud: [(900..<914, -13)]))
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.isAd, false)
        XCTAssertEqual(found.first?.isClearCut, false)
        XCTAssertTrue(LoudStretchDetector().detect(in: episode(seconds: 1800, loud: [(900..<914, -13)])).isEmpty)
    }

    func testHeatedArgumentIsOnlyALoudPart() {
        let swings = (600..<690).map { s in (s..<(s + 1), s % 4 < 2 ? -13.0 : -23.0) }
        let found = LoudStretchDetector().detectStretches(in: episode(seconds: 1800, loud: swings))
        XCTAssertFalse(found.contains(where: \.isAd))
        XCTAssertFalse(found.contains(where: \.isClearCut))
    }

    func testFindsALoudOutroAtTheVeryEnd() {
        // The last 8 minutes are music 6 LU hotter (seen in a real 3-hour episode). Near the end
        // the reference must still be mostly show, or the outro passes for the show's level.
        let found = LoudStretchDetector().detectStretches(in: episode(seconds: 7200, loud: [(6720..<7200, -14)]))
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.segment.start ?? 0, 6720, accuracy: 3)
    }

    func testVeryLongLoudStretchIsLeveledNotSkipped() {
        let found = LoudStretchDetector().detectStretches(in: episode(seconds: 7200, loud: [(3000..<3480, -12)]))
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.isAd, true)
        XCTAssertEqual(found.first?.isClearCut, false)
    }

    func testHourLongEpisodeIsFast() {
        let profile = episode(seconds: 7200, loud: [(600..<690, -14)])
        let clock = Date()
        _ = LoudStretchDetector().detect(in: profile)
        XCTAssertLessThan(Date().timeIntervalSince(clock), 5)
    }
}
