import XCTest
@testable import LoudnessKit

final class AdSkipperTests: XCTestCase {
    private let ad = AdSegment(start: 60, end: 120, source: .chapter)

    /// Plays from `from` to `to` in 0.25 s ticks; returns the first ad the skipper asks to skip.
    private func play(_ skipper: inout AdSkipper, from: TimeInterval, to: TimeInterval,
                      ads: [AdSegment], step: TimeInterval = 0.25) -> AdSegment? {
        var t = from
        while t <= to {
            if let skip = skipper.update(position: t, isPlaying: true, ads: ads) { return skip }
            t += step
        }
        return nil
    }

    func testSkipsWhenPlaybackRunsIntoAnAd() {
        var skipper = AdSkipper()
        XCTAssertEqual(play(&skipper, from: 55, to: 70, ads: [ad]), ad)
    }

    func testSkipsJustBeforeTheAdStartsAndLandsPastItsEnd() {
        var skipper = AdSkipper()
        XCTAssertNil(skipper.update(position: 59.25, isPlaying: true, ads: [ad]))
        XCTAssertEqual(skipper.update(position: 59.75, isPlaying: true, ads: [ad]), ad)  // 0.25 s early
        XCTAssertGreaterThan(skipper.skipTarget(for: ad), ad.end + 0.5)
    }

    func testSkipsAtThreeTimesSpeed() {
        var skipper = AdSkipper()
        XCTAssertEqual(play(&skipper, from: 50, to: 70, ads: [ad], step: 0.75), ad)
    }

    func testSkipsAPreRollFromTheStart() {
        var skipper = AdSkipper()
        let preRoll = AdSegment(start: 0, end: 30, source: .feedMarker)
        XCTAssertEqual(play(&skipper, from: 0, to: 5, ads: [preRoll]), preRoll)
    }

    func testDoesNotSkipWhenTheListenerSeeksIntoAnAd() {
        var skipper = AdSkipper()
        XCTAssertNil(skipper.update(position: 10, isPlaying: true, ads: [ad]))
        XCTAssertNil(skipper.update(position: 75, isPlaying: true, ads: [ad]))   // scrubbed in
        XCTAssertNil(play(&skipper, from: 75.25, to: 90, ads: [ad]))            // keeps playing
    }

    func testDoesNotSkipWhenResumingInsideAnAd() {
        var skipper = AdSkipper()
        XCTAssertNil(play(&skipper, from: 80, to: 90, ads: [ad]))
    }

    func testSeekingToJustBeforeAnAdStillSkipsIt() {
        var skipper = AdSkipper()
        XCTAssertNil(skipper.update(position: 10, isPlaying: true, ads: [ad]))
        XCTAssertNil(skipper.update(position: 58, isPlaying: true, ads: [ad]))   // seek to before the ad
        XCTAssertEqual(play(&skipper, from: 58.25, to: 65, ads: [ad]), ad)
    }

    func testSkipsEachAdOnlyOnce() {
        var skipper = AdSkipper()
        XCTAssertEqual(play(&skipper, from: 55, to: 65, ads: [ad]), ad)
        // Listener taps Undo: back to the ad's start, then plays through it.
        XCTAssertNil(skipper.update(position: 60, isPlaying: true, ads: [ad]))
        XCTAssertNil(play(&skipper, from: 60.25, to: 125, ads: [ad]))
    }

    func testAllowedAdIsNotSkipped() {
        var skipper = AdSkipper()
        skipper.allow(ad)
        XCTAssertNil(play(&skipper, from: 55, to: 70, ads: [ad]))
    }

    func testNothingHappensWhilePaused() {
        var skipper = AdSkipper()
        XCTAssertNil(skipper.update(position: 59, isPlaying: false, ads: [ad]))
        XCTAssertNil(skipper.update(position: 61, isPlaying: false, ads: [ad]))
    }

    func testIgnoresVeryShortAds() {
        var skipper = AdSkipper()
        let blip = AdSegment(start: 60, end: 63, source: .chapter)
        XCTAssertNil(play(&skipper, from: 55, to: 65, ads: [blip]))
    }

    func testSkipsLaterAdsToo() {
        var skipper = AdSkipper()
        let second = AdSegment(start: 300, end: 360, source: .manual)
        XCTAssertEqual(play(&skipper, from: 55, to: 65, ads: [ad, second]), ad)
        _ = skipper.update(position: 120, isPlaying: true, ads: [ad, second])     // the skip's seek
        XCTAssertEqual(play(&skipper, from: 120.25, to: 305, ads: [ad, second]), second)
    }

    func testResetForgetsHandledAds() {
        var skipper = AdSkipper()
        XCTAssertEqual(play(&skipper, from: 55, to: 65, ads: [ad]), ad)
        skipper.reset()
        XCTAssertEqual(play(&skipper, from: 55, to: 65, ads: [ad]), ad)
    }
}
