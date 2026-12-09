import XCTest
@testable import LevelCast

final class FeedParserTests: XCTestCase {
    private let sample = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
         xmlns:content="http://purl.org/rss/1.0/modules/content/"
         xmlns:podcast="https://podcastindex.org/namespace/1.0">
      <channel>
        <title>The Test Show</title>
        <description><![CDATA[<p>A show about <b>testing</b>.</p>]]></description>
        <itunes:author>Test Author</itunes:author>
        <itunes:image href="https://example.com/cover.jpg"/>
        <image><url>https://example.com/ignored.jpg</url><title>Not the show title</title></image>
        <item>
          <title>Episode One</title>
          <description>Short &amp; sweet</description>
          <content:encoded><![CDATA[<p>Full <i>notes</i> here.</p><br/>Second line]]></content:encoded>
          <pubDate>Mon, 02 Jan 2023 08:30:00 +0000</pubDate>
          <guid isPermaLink="false">guid-1</guid>
          <enclosure url="https://cdn.example.com/1.mp3" length="123" type="audio/mpeg"/>
          <itunes:duration>1:02:03</itunes:duration>
          <itunes:episode>1</itunes:episode>
          <itunes:season>2</itunes:season>
          <itunes:explicit>yes</itunes:explicit>
          <itunes:image href="https://example.com/ep1.jpg"/>
          <podcast:chapters url="https://example.com/1.chapters.json" type="application/json+chapters"/>
        </item>
        <item>
          <title>Episode Two (no guid)</title>
          <pubDate>Tue, 03 Jan 2023 08:30:00 GMT</pubDate>
          <enclosure url="https://cdn.example.com/2.mp3" type="audio/mpeg"/>
          <itunes:duration>1800</itunes:duration>
        </item>
        <item>
          <title>Show notes PDF</title>
          <guid>pdf</guid>
          <enclosure url="https://example.com/notes.pdf" type="application/pdf"/>
        </item>
        <item>
          <title>Duplicate of one</title>
          <guid>guid-1</guid>
          <enclosure url="https://cdn.example.com/dup.mp3" type="audio/mpeg"/>
        </item>
      </channel>
    </rss>
    """

    private func parse(_ string: String) throws -> ParsedFeed {
        try FeedParser.parse(data: Data(string.utf8), feedURL: Fixtures.feedURL)
    }

    func testParsesChannelMetadata() throws {
        let feed = try parse(sample)
        XCTAssertEqual(feed.podcast.title, "The Test Show", "image/title must not override the channel title")
        XCTAssertEqual(feed.podcast.author, "Test Author")
        XCTAssertEqual(feed.podcast.summary, "A show about testing.")
        XCTAssertEqual(feed.podcast.artworkURL?.absoluteString, "https://example.com/cover.jpg")
        XCTAssertEqual(feed.podcast.feedURL, Fixtures.feedURL)
    }

    func testParsesEpisodeFields() throws {
        let ep = try XCTUnwrap(parse(sample).episodes.first)
        XCTAssertEqual(ep.id, "guid-1")
        XCTAssertEqual(ep.title, "Episode One")
        XCTAssertEqual(ep.audioURL.absoluteString, "https://cdn.example.com/1.mp3")
        XCTAssertEqual(ep.duration, 3723)
        XCTAssertEqual(ep.episodeNumber, 1)
        XCTAssertEqual(ep.seasonNumber, 2)
        XCTAssertTrue(ep.isExplicit)
        XCTAssertEqual(ep.artworkURL?.absoluteString, "https://example.com/ep1.jpg")
        XCTAssertEqual(ep.chaptersURL?.absoluteString, "https://example.com/1.chapters.json")
        XCTAssertEqual(ep.summary, "Full notes here.\n\nSecond line", "content:encoded wins over description; HTML stripped")
        XCTAssertNotNil(ep.publishedAt)
    }

    func testFallbacksForMissingFields() throws {
        let feed = try parse(sample)
        let second = try XCTUnwrap(feed.episodes.first { $0.title.hasPrefix("Episode Two") })
        XCTAssertEqual(second.id, "https://cdn.example.com/2.mp3", "guid falls back to the enclosure URL")
        XCTAssertEqual(second.duration, 1800)
        XCTAssertEqual(second.artworkURL?.absoluteString, "https://example.com/cover.jpg", "falls back to show artwork")
        XCTAssertNotNil(second.publishedAt, "GMT-style zone parses")
    }

    func testSkipsNonAudioEnclosuresAndDuplicates() throws {
        let feed = try parse(sample)
        XCTAssertEqual(feed.episodes.count, 2)
        XCTAssertFalse(feed.episodes.contains { $0.title == "Show notes PDF" })
        XCTAssertFalse(feed.episodes.contains { $0.title.hasPrefix("Duplicate") })
    }

    func testTruncatedFeedKeepsEpisodesParsedSoFar() throws {
        let cut = String(sample[..<sample.range(of: "<title>Show notes PDF")!.lowerBound])
        let feed = try parse(cut)
        XCTAssertEqual(feed.episodes.count, 2)
    }

    func testHTMLPageIsNotAFeed() {
        XCTAssertThrowsError(try parse("<html><body><h1>404</h1><p>Not found</body>")) {
            XCTAssertEqual($0 as? FeedError, .notAFeed)
        }
    }

    func testJSONIsNotAFeed() {
        XCTAssertThrowsError(try parse("{\"hello\": \"world\"}")) {
            XCTAssertEqual($0 as? FeedError, .notAFeed)
        }
    }

    func testFeedWithoutEpisodesThrows() {
        let xml = "<rss version=\"2.0\"><channel><title>Empty</title></channel></rss>"
        XCTAssertThrowsError(try parse(xml)) {
            XCTAssertEqual($0 as? FeedError, .noPlayableEpisodes)
        }
    }

    func testBrokenXMLBeforeAnyEpisodeIsReportedAsMalformed() {
        let xml = "<rss version=\"2.0\"><channel><title>Broken</title><item><title>x</title></channel>"
        XCTAssertThrowsError(try parse(xml)) {
            guard case .malformedXML = $0 as? FeedError else { return XCTFail("got \($0)") }
        }
    }

    func testDurationParsing() {
        XCTAssertEqual(FeedParser.parseDuration("90"), 90)
        XCTAssertEqual(FeedParser.parseDuration("1:30"), 90)
        XCTAssertEqual(FeedParser.parseDuration("01:00:00"), 3600)
        XCTAssertEqual(FeedParser.parseDuration("12.5"), 12.5)
        XCTAssertNil(FeedParser.parseDuration(""))
        XCTAssertNil(FeedParser.parseDuration("abc"))
        XCTAssertNil(FeedParser.parseDuration("-5"))
        XCTAssertNil(FeedParser.parseDuration("1:2:3:4"))
    }

    func testHTMLStripping() {
        XCTAssertEqual("<p>One</p><p>Two &amp; three</p>".strippingHTML(), "One\n\nTwo & three")
        XCTAssertEqual("Plain".strippingHTML(), "Plain")
    }
}

final class FeedServiceTests: XCTestCase {
    private let validFeed = """
    <rss version="2.0"><channel><title>Show</title>
    <item><title>E1</title><guid>1</guid><enclosure url="https://x.example/1.mp3" type="audio/mpeg"/></item>
    </channel></rss>
    """

    func testURLNormalization() throws {
        let cases: [(String, String)] = [
            ("https://example.com/feed.xml", "https://example.com/feed.xml"),
            ("  https://example.com/feed.xml \n", "https://example.com/feed.xml"),
            ("http://example.com/feed.xml", "https://example.com/feed.xml"),
            ("feed://example.com/feed.xml", "https://example.com/feed.xml"),
            ("feed:https://example.com/feed.xml", "https://example.com/feed.xml"),
            ("itpc://example.com/rss", "https://example.com/rss"),
            ("pcast://example.com/rss", "https://example.com/rss"),
            ("example.com/feed", "https://example.com/feed")
        ]
        for (input, expected) in cases {
            XCTAssertEqual(try FeedService.normalizeFeedURL(input).absoluteString, expected, input)
        }
    }

    func testInvalidURLsAreRejected() {
        for input in ["", "   ", "not a url", "ftp://example.com/feed", "https://", "localhost", "https://nodot"] {
            XCTAssertThrowsError(try FeedService.normalizeFeedURL(input), input) {
                XCTAssertEqual($0 as? FeedError, .invalidURL, input)
            }
        }
    }

    func testLoadFeedSuccess() async throws {
        let service = FeedService(fetcher: StubFetcher.ok(Data(validFeed.utf8)))
        let feed = try await service.loadFeed(from: Fixtures.feedURL)
        XCTAssertEqual(feed.podcast.title, "Show")
        XCTAssertEqual(feed.episodes.count, 1)
    }

    func testHTTPErrorStatusesMapToBadStatus() async {
        let service = FeedService(fetcher: StubFetcher { req in (Data("nope".utf8), StubFetcher.response(req.url!, status: 404)) })
        do {
            _ = try await service.loadFeed(from: Fixtures.feedURL)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? FeedError, .badStatus(404))
            XCTAssertFalse((error as? FeedError)?.isRetryable ?? true, "404 is not worth retrying")
        }
    }

    func testServerErrorsAreRetryable() {
        XCTAssertTrue(FeedError.badStatus(503).isRetryable)
        XCTAssertTrue(FeedError.badStatus(429).isRetryable)
        XCTAssertTrue(FeedError.network("x").isRetryable)
        XCTAssertFalse(FeedError.notAFeed.isRetryable)
    }

    func testOfflineMapsToNetworkError() async {
        let service = FeedService(fetcher: StubFetcher.failing(URLError(.notConnectedToInternet)))
        do {
            _ = try await service.loadFeed(from: Fixtures.feedURL)
            XCTFail("expected failure")
        } catch {
            guard case .network = error as? FeedError else { return XCTFail("got \(error)") }
        }
    }

    func testCancellationIsPropagatedNotReportedAsNetworkError() async {
        let service = FeedService(fetcher: StubFetcher.failing(URLError(.cancelled)))
        do {
            _ = try await service.loadFeed(from: Fixtures.feedURL)
            XCTFail("expected failure")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testEmptyBodyIsReported() async {
        let service = FeedService(fetcher: StubFetcher.ok(Data()))
        do {
            _ = try await service.loadFeed(from: Fixtures.feedURL)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? FeedError, .emptyResponse)
        }
    }

    func testNonFeedBodyIsReported() async {
        let service = FeedService(fetcher: StubFetcher.ok(Data("<html><body>hi</body></html>".utf8)))
        do {
            _ = try await service.loadFeed(from: Fixtures.feedURL)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? FeedError, .notAFeed)
        }
    }

    func testLoadFromUserTypedString() async throws {
        var requested: URL?
        let service = FeedService(fetcher: StubFetcher { req in
            requested = req.url
            return (Data(self.validFeed.utf8), StubFetcher.response(req.url!))
        })
        _ = try await service.loadFeed(from: "feed://example.com/rss")
        XCTAssertEqual(requested?.absoluteString, "https://example.com/rss")
    }

    func testEveryErrorHasUserFacingText() {
        let errors: [FeedError] = [.invalidURL, .network("x"), .badStatus(500), .emptyResponse, .notAFeed, .malformedXML("x"), .noPlayableEpisodes]
        for e in errors { XCTAssertFalse(e.errorDescription?.isEmpty ?? true, "\(e)") }
    }
}

final class CatalogServiceTests: XCTestCase {
    func testSearchDecodesAndSkipsIncompleteResults() async throws {
        let json = """
        {"resultCount":3,"results":[
          {"collectionId":1,"collectionName":"Alpha","artistName":"A","feedUrl":"https://a.example/feed","artworkUrl600":"https://a.example/a.jpg","primaryGenreName":"News"},
          {"collectionId":2,"collectionName":"No Feed","artistName":"B"},
          {"artistName":"missing id and name"}
        ]}
        """
        let service = CatalogService(fetcher: StubFetcher.ok(Data(json.utf8)))
        let shows = try await service.search(term: "alpha")
        XCTAssertEqual(shows.count, 2)
        XCTAssertEqual(shows[0].podcast?.feedURL.absoluteString, "https://a.example/feed")
        XCTAssertNil(shows[1].podcast, "shows without a feed can't be followed")
    }

    func testEmptySearchTermMakesNoRequest() async throws {
        let service = CatalogService(fetcher: StubFetcher { _ in XCTFail("no request expected"); throw URLError(.badURL) })
        let shows = try await service.search(term: "   ")
        XCTAssertTrue(shows.isEmpty)
    }

    func testTopShowsKeepChartOrder() async throws {
        let chart = #"{"feed":{"results":[{"id":"30"},{"id":"10"},{"id":"20"}]}}"#
        let lookup = """
        {"results":[
         {"collectionId":10,"collectionName":"Ten","feedUrl":"https://t.example/10"},
         {"collectionId":20,"collectionName":"Twenty","feedUrl":"https://t.example/20"},
         {"collectionId":30,"collectionName":"Thirty","feedUrl":"https://t.example/30"}]}
        """
        let service = CatalogService(fetcher: StubFetcher { req in
            let body = req.url!.host == "rss.applemarketingtools.com" ? chart : lookup
            return (Data(body.utf8), StubFetcher.response(req.url!))
        })
        let shows = try await service.topShows(limit: 3)
        XCTAssertEqual(shows.map(\.id), [30, 10, 20])
    }

    func testNetworkAndStatusFailures() async {
        let offline = CatalogService(fetcher: StubFetcher.failing(URLError(.timedOut)))
        do { _ = try await offline.search(term: "x"); XCTFail() } catch {
            guard case .network = error as? FeedError else { return XCTFail("got \(error)") }
        }

        let serverError = CatalogService(fetcher: StubFetcher { req in (Data(), StubFetcher.response(req.url!, status: 503)) })
        do { _ = try await serverError.search(term: "x"); XCTFail() } catch {
            XCTAssertEqual(error as? FeedError, .badStatus(503))
        }

        let garbage = CatalogService(fetcher: StubFetcher.ok(Data("not json".utf8)))
        do { _ = try await garbage.search(term: "x"); XCTFail() } catch {
            XCTAssertNotNil(error as? FeedError)
        }
    }
}

final class ChapterServiceTests: XCTestCase {
    func testParsesPodcastingTwoPointZeroChaptersAndAdFlags() throws {
        let json = """
        {"version":"1.2.0","chapters":[
          {"startTime":300,"title":"Sponsor","endTime":330},
          {"startTime":0,"title":"Intro"},
          {"startTime":330,"title":"Break","ad":true},
          {"startTime":400,"title":"Sponsor talk","isAd":false}
        ]}
        """
        let marks = try ChapterService.parseChaptersJSON(Data(json.utf8))
        XCTAssertEqual(marks.map(\.start), [0, 300, 330, 400], "sorted by start")
        XCTAssertEqual(marks[1].end, 330)
        XCTAssertEqual(marks[2].isAd, true)
        XCTAssertEqual(marks[3].isAd, false)
    }

    func testInvalidChapterJSONThrows() {
        XCTAssertThrowsError(try ChapterService.parseChaptersJSON(Data("nope".utf8)))
    }

    func testChapterJSONFallsBackToNoChaptersOnNetworkFailure() async throws {
        var episode = Fixtures.episode(1)
        episode.chaptersURL = URL(string: "https://example.com/c.json")
        // Local file that doesn't exist: ID3 lookup fails quietly as well.
        let service = ChapterService(fetcher: StubFetcher.failing(URLError(.notConnectedToInternet)), id3Timeout: 1)
        let marks = try await service.chapters(for: episode, localFile: URL(fileURLWithPath: "/nonexistent.mp3"))
        XCTAssertTrue(marks.isEmpty)
    }
}
