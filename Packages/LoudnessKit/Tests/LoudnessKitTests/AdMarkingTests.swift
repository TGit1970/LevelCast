import XCTest
@testable import LoudnessKit

final class ChapterAdClassifierTests: XCTestCase {
    func testTitleHeuristics() {
        for title in ["Ad", "Ads", "Ad Break", "Sponsor", "Sponsors", "Sponsored message", "Advertisement",
                      "Brought to you by Acme", "A word from our sponsors", "Promo", "Commercial break", "AD BREAK"] {
            XCTAssertTrue(ChapterAdClassifier.looksLikeAd(title: title), title)
        }
        for title in ["Introduction", "Adam Smith's legacy", "Madness", "Interview", "Listener mail", "Reading", "Add to cart"] {
            XCTAssertFalse(ChapterAdClassifier.looksLikeAd(title: title), title)
        }
    }

    func testChaptersBecomeAdSegmentsUsingNextChapterAsEnd() {
        let chapters = [
            ChapterMark(start: 0, title: "Intro"),
            ChapterMark(start: 60, title: "Sponsor: Acme"),
            ChapterMark(start: 120, title: "Interview"),
            ChapterMark(start: 900, title: "Ad break"),
        ]
        let ads = ChapterAdClassifier.adSegments(from: chapters, duration: 960)
        XCTAssertEqual(ads, [
            AdSegment(start: 60, end: 120, source: .chapter),
            AdSegment(start: 900, end: 960, source: .chapter)
        ])
    }

    func testExplicitEndTimeWinsOverNextChapter() {
        let chapters = [ChapterMark(start: 10, end: 40, title: "Sponsor"), ChapterMark(start: 100, title: "Show")]
        let ads = ChapterAdClassifier.adSegments(from: chapters, duration: 200)
        XCTAssertEqual(ads, [AdSegment(start: 10, end: 40, source: .chapter)])
    }

    func testExplicitFlagOverridesTitle() {
        let chapters = [
            ChapterMark(start: 0, title: "Part one", isAd: true),
            ChapterMark(start: 30, title: "Sponsor segment we actually discuss", isAd: false),
            ChapterMark(start: 60, title: "Outro")
        ]
        let ads = ChapterAdClassifier.adSegments(from: chapters, duration: 90)
        XCTAssertEqual(ads, [AdSegment(start: 0, end: 30, source: .feedMarker)])
    }

    func testLastAdChapterWithoutKnownEndIsDropped() {
        let ads = ChapterAdClassifier.adSegments(from: [ChapterMark(start: 50, title: "Ad")], duration: nil)
        XCTAssertTrue(ads.isEmpty)
    }

    func testChaptersAreSortedBeforeProcessing() {
        let chapters = [ChapterMark(start: 100, title: "Show"), ChapterMark(start: 50, title: "Ad")]
        let ads = ChapterAdClassifier.adSegments(from: chapters, duration: 200)
        XCTAssertEqual(ads, [AdSegment(start: 50, end: 100, source: .chapter)])
    }
}

final class AdSegmentTests: XCTestCase {
    func testNormalizeSortsMergesAndClamps() {
        let result = AdSegment.normalize([
            AdSegment(start: 50, end: 70, source: .manual),
            AdSegment(start: -5, end: 10, source: .chapter),
            AdSegment(start: 60, end: 200, source: .chapter),
            AdSegment(start: 20, end: 20.5, source: .manual)   // too short
        ], duration: 100)
        XCTAssertEqual(result, [
            AdSegment(start: 0, end: 10, source: .chapter),
            AdSegment(start: 50, end: 100, source: .manual)
        ])
    }

    func testNormalizeDropsNonFiniteValues() {
        let result = AdSegment.normalize([AdSegment(start: .nan, end: 10, source: .manual)], duration: nil)
        XCTAssertTrue(result.isEmpty)
    }
}

final class ManualAdMarksTests: XCTestCase {
    func testTwoTapFlow() {
        var marks = ManualAdMarks()
        marks.beginAd(at: 100)
        XCTAssertTrue(marks.hasOpenMark)
        XCTAssertTrue(marks.endAd(at: 145))
        XCTAssertFalse(marks.hasOpenMark)
        XCTAssertEqual(marks.segments, [AdSegment(start: 100, end: 145, source: .manual)])
    }

    func testOpenMarkIsProvisionallyIncluded() {
        var marks = ManualAdMarks()
        marks.beginAd(at: 100)
        let provisional = marks.effectiveSegments(duration: 1000)
        XCTAssertEqual(provisional, [AdSegment(start: 100, end: 160, source: .manual)])
        XCTAssertEqual(marks.effectiveSegments(duration: 120), [AdSegment(start: 100, end: 120, source: .manual)])
    }

    func testEndingWithoutStartOrTooShortFails() {
        var marks = ManualAdMarks()
        XCTAssertFalse(marks.endAd(at: 10))
        marks.beginAd(at: 10)
        XCTAssertFalse(marks.endAd(at: 10.5))
        XCTAssertTrue(marks.segments.isEmpty)
        XCTAssertFalse(marks.hasOpenMark)
    }

    func testBackdatingClampsToZero() {
        var marks = ManualAdMarks()
        marks.beginAd(at: -15)
        XCTAssertEqual(marks.openStart, 0)
    }

    func testRemoveAndCodableRoundTrip() throws {
        var marks = ManualAdMarks()
        marks.addAd(from: 10, to: 40)
        marks.addAd(from: 100, to: 130)
        marks.remove(id: marks.segments[0].id)
        XCTAssertEqual(marks.segments.count, 1)
        let data = try JSONEncoder().encode(marks)
        XCTAssertEqual(try JSONDecoder().decode(ManualAdMarks.self, from: data), marks)
    }
}
