import XCTest
@testable import LoudnessKit

final class GainPlannerTests: XCTestCase {
    /// 30 s show at -24 dBFS, 10 s "ad" at -16 dBFS (8 LU louder), then 20 s show.
    private func makeProfile(adLevel: Double = -16) -> LoudnessProfile {
        let samples = TestSignals.sine(dBFS: -24, seconds: 30)
            + TestSignals.sine(dBFS: adLevel, seconds: 10)
            + TestSignals.sine(dBFS: -24, seconds: 20)
        return TestSignals.profile(of: samples)
    }

    private let ad = AdSegment(start: 30, end: 40, source: .manual)

    func testLoudAdIsAttenuatedToShowLevel() throws {
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [ad], duration: 60, settings: LoudnessSettings())
        XCTAssertEqual(plan.segments.count, 3)
        XCTAssertEqual(plan.segments[0].gainDB, 0, accuracy: 0.001)
        XCTAssertEqual(plan.segments[1].kind, .ad)
        XCTAssertEqual(plan.segments[1].gainDB, -8, accuracy: 0.2)
        XCTAssertEqual(plan.segments[2].gainDB, 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(plan.showLUFS), -24, accuracy: 0.15)
    }

    func testQuietAdIsNotBoostedWhenRendererCannotBoost() {
        let plan = GainPlanner(maxBoostDB: 0).plan(profile: makeProfile(adLevel: -30), ads: [ad], duration: 60, settings: LoudnessSettings())
        XCTAssertEqual(plan.segments[1].gainDB, 0, accuracy: 0.001)
    }

    func testQuietAdIsBoostedWhenRendererSupportsIt() {
        let plan = GainPlanner(maxBoostDB: 12).plan(profile: makeProfile(adLevel: -30), ads: [ad], duration: 60, settings: LoudnessSettings())
        XCTAssertEqual(plan.segments[1].gainDB, 6, accuracy: 0.2)
    }

    func testMaxCutClampsAttenuation() {
        var settings = LoudnessSettings()
        settings.maxCutDB = 4
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [ad], duration: 60, settings: settings)
        XCTAssertEqual(plan.segments[1].gainDB, -4, accuracy: 0.001)
    }

    func testToleranceLeavesSmallDifferencesAlone() {
        // Ad only ~0.5 LU louder than the show.
        let plan = GainPlanner().plan(profile: makeProfile(adLevel: -23.5), ads: [ad], duration: 60, settings: LoudnessSettings())
        XCTAssertEqual(plan.segments[1].gainDB, 0, accuracy: 0.001)
        XCTAssertTrue(plan.envelope.isUnity)
    }

    func testStrengthScalesTheCorrection() {
        var settings = LoudnessSettings()
        settings.strength = 0.5
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [ad], duration: 60, settings: settings)
        XCTAssertEqual(plan.segments[1].gainDB, -4, accuracy: 0.15)
    }

    func testDisabledSettingsProduceEmptyPlan() {
        var settings = LoudnessSettings()
        settings.isEnabled = false
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [ad], duration: 60, settings: settings)
        XCTAssertEqual(plan, .empty)
        XCTAssertTrue(plan.envelope.isUnity)
    }

    func testNoAdsMeansUnityEnvelopeInMatchShowMode() {
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [], duration: 60, settings: LoudnessSettings())
        XCTAssertEqual(plan.segments.count, 1)
        XCTAssertTrue(plan.envelope.isUnity)
    }

    func testFixedLevelLowersALoudShowAndItsAds() throws {
        var settings = LoudnessSettings()
        settings.targetMode = .fixedLevel
        settings.fixedTargetLUFS = -20
        let hotShow = TestSignals.sine(dBFS: -14, seconds: 30)
            + TestSignals.sine(dBFS: -8, seconds: 10)
            + TestSignals.sine(dBFS: -14, seconds: 20)
        let plan = GainPlanner().plan(profile: TestSignals.profile(of: hotShow), ads: [ad], duration: 60, settings: settings)
        // Show is ~-14 LUFS → -6 dB to reach -20; ad is ~-8 LUFS → -12 dB.
        XCTAssertEqual(plan.segments[0].gainDB, -6, accuracy: 0.2)
        XCTAssertEqual(plan.segments[1].gainDB, -12, accuracy: 0.2)
        XCTAssertEqual(try XCTUnwrap(plan.referenceLUFS), -20, accuracy: 0.001)
    }

    func testFixedLevelAboveShowCollapsesToShowWhenNoBoost() throws {
        var settings = LoudnessSettings()
        settings.targetMode = .fixedLevel
        settings.fixedTargetLUFS = -14   // louder than the -24 show; renderer can't boost
        let plan = GainPlanner(maxBoostDB: 0).plan(profile: makeProfile(), ads: [ad], duration: 60, settings: settings)
        XCTAssertEqual(plan.segments[0].gainDB, 0, accuracy: 0.001)
        // Ad still ends up at the show's level rather than at the unreachable target.
        XCTAssertEqual(plan.segments[1].gainDB, -8, accuracy: 0.2)
    }

    func testUnmeasurableAdGetsNoGain() {
        // 0.3 s "ad" is too short for a 400 ms block; it is also under the 1 s minimum and dropped.
        let tiny = AdSegment(start: 10, end: 10.3, source: .manual)
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [tiny], duration: 60, settings: LoudnessSettings())
        XCTAssertTrue(plan.envelope.isUnity)
    }

    func testOverlappingAdsAreMerged() {
        let a = AdSegment(start: 30, end: 36, source: .chapter)
        let b = AdSegment(start: 35, end: 40, source: .manual)
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [b, a], duration: 60, settings: LoudnessSettings())
        XCTAssertEqual(plan.segments.filter { $0.kind == .ad }.count, 1)
        XCTAssertEqual(plan.segments[1].start, 30, accuracy: 0.001)
        XCTAssertEqual(plan.segments[1].end, 40, accuracy: 0.001)
    }

    func testAdAtVeryStartAndEnd() {
        let first = AdSegment(start: 0, end: 5, source: .manual)
        let last = AdSegment(start: 55, end: 60, source: .manual)
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [first, last], duration: 60, settings: LoudnessSettings())
        XCTAssertEqual(plan.segments.first?.kind, .ad)
        XCTAssertEqual(plan.segments.last?.kind, .ad)
        XCTAssertEqual(plan.segments.map { $0.end }.last ?? 0, 60, accuracy: 0.001)
    }

    // MARK: Envelope

    func testEnvelopeRampsAroundBoundaries() throws {
        let plan = GainPlanner().plan(profile: makeProfile(), ads: [ad], duration: 60, settings: LoudnessSettings())
        let env = plan.envelope
        XCTAssertEqual(env.ramps.count, 2)
        XCTAssertEqual(env.gain(at: 10), 1, accuracy: 1e-9)
        XCTAssertEqual(env.gain(at: 35), LoudnessMath.linear(fromDB: plan.segments[1].gainDB), accuracy: 1e-9)
        XCTAssertEqual(env.gain(at: 55), 1, accuracy: 1e-9)

        // Mid-ramp is between the two levels and monotonic.
        let r = env.ramps[0]
        XCTAssertEqual(r.end - r.start, 0.5, accuracy: 1e-9)
        let mid = env.gain(at: (r.start + r.end) / 2)
        XCTAssertEqual(mid, (r.from + r.to) / 2, accuracy: 1e-9)
    }

    func testEnvelopeRampsNeverOverlapForShortSegments() {
        let segments = [
            GainSegment(start: 0, end: 10, kind: .content, measuredLUFS: -20, gainDB: 0),
            GainSegment(start: 10, end: 10.2, kind: .ad, measuredLUFS: -14, gainDB: -6),
            GainSegment(start: 10.2, end: 20, kind: .content, measuredLUFS: -20, gainDB: 0)
        ]
        let env = GainPlanner.makeEnvelope(segments: segments, rampDuration: 0.5)
        XCTAssertEqual(env.ramps.count, 2)
        XCTAssertLessThanOrEqual(env.ramps[0].end, env.ramps[1].start + 1e-9)
    }

    func testSettingsSanitizingClampsValues() {
        var s = LoudnessSettings(strength: 5, maxCutDB: 200, toleranceDB: -1, rampDuration: 99)
        s.fixedTargetLUFS = 10
        let clean = s.sanitized()
        XCTAssertEqual(clean.strength, 1)
        XCTAssertEqual(clean.maxCutDB, 30)
        XCTAssertEqual(clean.toleranceDB, 0)
        XCTAssertEqual(clean.rampDuration, 3)
        XCTAssertEqual(clean.fixedTargetLUFS, -14)
    }
}
