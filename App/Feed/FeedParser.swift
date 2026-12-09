import Foundation

/// RSS 2.0 + iTunes + Podcasting 2.0 parser built on XMLParser.
///
/// Leniency policy: if the XML breaks part-way through (truncated download, stray bytes)
/// but we already parsed at least one episode, we return what we have instead of failing.
/// Atom feeds are not supported (essentially no podcast host uses them).
final class FeedParser: NSObject, XMLParserDelegate {
    static func parse(data: Data, feedURL: URL) throws -> ParsedFeed {
        try FeedParser(feedURL: feedURL).run(data)
    }

    // MARK: State

    private let feedURL: URL
    private var sawRSSRoot = false
    private var stack: [String] = []
    private var text = ""

    private var channelTitle = ""
    private var channelAuthor = ""
    private var channelSummary = ""
    private var channelImage: URL?

    private struct ItemBuilder {
        var title = ""
        var summary = ""
        var contentEncoded = ""
        var pubDate: Date?
        var guid = ""
        var enclosureURL: URL?
        var enclosureType = ""
        var duration: TimeInterval?
        var image: URL?
        var chaptersURL: URL?
        var episode: Int?
        var season: Int?
        var explicit = false
    }
    private var item: ItemBuilder?
    private var items: [ItemBuilder] = []

    private let dateFormatters: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss Z",
        "EEE, dd MMM yyyy HH:mm:ss zzz",
        "EEE, d MMM yyyy HH:mm:ss Z",
        "dd MMM yyyy HH:mm:ss Z",
        "EEE, dd MMM yyyy HH:mm Z",
        "yyyy-MM-dd'T'HH:mm:ssZ",
        "yyyy-MM-dd'T'HH:mm:ssXXXXX"
    ].map { format in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    private init(feedURL: URL) {
        self.feedURL = feedURL
    }

    // MARK: Driver

    private func run(_ data: Data) throws -> ParsedFeed {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false   // never fetch external entities (XXE)
        let ok = parser.parse()

        if !ok, !sawRSSRoot {
            // Not XML at all (HTML error page, JSON, …) or an Atom feed.
            throw FeedError.notAFeed
        }
        if !ok, items.isEmpty {
            throw FeedError.malformedXML(parser.parserError?.localizedDescription ?? "unknown error")
        }
        guard sawRSSRoot, !channelTitle.isEmpty else { throw FeedError.notAFeed }

        let podcast = Podcast(
            feedURL: feedURL,
            title: channelTitle,
            author: channelAuthor,
            summary: channelSummary,
            artworkURL: channelImage
        )

        var seen = Set<String>()
        let episodes: [Episode] = items.compactMap { b in
            guard let audio = b.enclosureURL else { return nil }
            // Only accept audio (or untyped / video-container) enclosures; skip PDFs, images, etc.
            let type = b.enclosureType.lowercased()
            if !type.isEmpty, !type.hasPrefix("audio"), !type.hasPrefix("video"), type != "application/octet-stream" {
                return nil
            }
            let id = b.guid.isEmpty ? audio.absoluteString : b.guid
            guard seen.insert(id).inserted else { return nil }
            let rawSummary = b.contentEncoded.isEmpty ? b.summary : b.contentEncoded
            return Episode(
                id: id,
                podcastID: podcast.id,
                podcastTitle: podcast.title,
                title: b.title.isEmpty ? "Untitled Episode" : b.title,
                summary: rawSummary.strippingHTML(),
                publishedAt: b.pubDate,
                duration: b.duration,
                audioURL: audio,
                chaptersURL: b.chaptersURL,
                artworkURL: b.image ?? channelImage,
                episodeNumber: b.episode,
                seasonNumber: b.season,
                isExplicit: b.explicit
            )
        }
        guard !episodes.isEmpty else { throw FeedError.noPlayableEpisodes }
        return ParsedFeed(podcast: podcast, episodes: episodes)
    }

    // MARK: XMLParserDelegate

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        stack.append(elementName)
        text = ""

        switch elementName {
        case "rss":
            sawRSSRoot = true
        case "item":
            item = ItemBuilder()
        case "enclosure":
            if item != nil {
                item?.enclosureURL = attributeDict["url"].flatMap(Self.url(from:))
                item?.enclosureType = attributeDict["type"] ?? ""
            }
        case "itunes:image":
            if let href = attributeDict["href"].flatMap(Self.url(from:)) {
                if item != nil { item?.image = href } else { channelImage = href }
            }
        case "podcast:chapters":
            if item != nil { item?.chaptersURL = attributeDict["url"].flatMap(Self.url(from:)) }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(data: CDATABlock, encoding: .utf8) ?? ""
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer { _ = stack.popLast() }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = stack.dropLast().last

        if item != nil {
            switch elementName {
            case "title" where parent == "item": item?.title = value
            case "description" where parent == "item": item?.summary = value
            case "itunes:summary" where parent == "item": if item?.summary.isEmpty == true { item?.summary = value }
            case "content:encoded": item?.contentEncoded = value
            case "pubDate": item?.pubDate = parseDate(value)
            case "guid": item?.guid = value
            case "itunes:duration": item?.duration = Self.parseDuration(value)
            case "itunes:episode": item?.episode = Int(value)
            case "itunes:season": item?.season = Int(value)
            case "itunes:explicit": item?.explicit = ["yes", "true", "explicit"].contains(value.lowercased())
            case "item":
                if let finished = item { items.append(finished) }
                item = nil
            default: break
            }
            return
        }

        switch elementName {
        case "title" where parent == "channel": channelTitle = value
        case "itunes:author" where parent == "channel": channelAuthor = value
        case "description" where parent == "channel": channelSummary = value.strippingHTML()
        case "itunes:summary" where parent == "channel": if channelSummary.isEmpty { channelSummary = value.strippingHTML() }
        case "url" where parent == "image": if channelImage == nil { channelImage = Self.url(from: value) }
        default: break
        }
    }

    // MARK: Helpers

    private func parseDate(_ string: String) -> Date? {
        for f in dateFormatters {
            if let d = f.date(from: string) { return d }
        }
        return nil
    }

    static func url(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme != nil else { return nil }
        return url
    }

    /// "1:02:03", "62:03" or "3723" → seconds.
    static func parseDuration(_ string: String) -> TimeInterval? {
        let parts = string.split(separator: ":", omittingEmptySubsequences: false).map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }
}

extension String {
    /// Cheap HTML → plain text for show notes (no WebKit, safe off the main thread).
    func strippingHTML() -> String {
        var s = self
        s = s.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "</p>", with: "\n\n", options: .caseInsensitive)
        s = s.replacingOccurrences(of: "<li>", with: "• ", options: .caseInsensitive)
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // `&amp;` must be decoded last so "&amp;lt;" becomes "&lt;" and not "<".
        let entities = [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "), ("&amp;", "&")]
        for (entity, character) in entities { s = s.replacingOccurrences(of: entity, with: character) }
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
