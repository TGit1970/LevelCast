import Foundation

/// Minimal network seam so tests can inject canned responses (no URLProtocol juggling).
protocol HTTPFetching {
    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: HTTPFetching {
    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request)
    }
}

struct FeedService {
    let fetcher: HTTPFetching

    init(fetcher: HTTPFetching = URLSession.shared) {
        self.fetcher = fetcher
    }

    /// Accepts what people actually paste: `feed://`, `itpc://`, `pcast://`, bare hosts,
    /// and `http://` (upgraded to https because App Transport Security blocks plain HTTP).
    static func normalizeFeedURL(_ input: String) throws -> URL {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(where: { $0.isWhitespace }) else { throw FeedError.invalidURL }

        for prefix in ["feed:https://", "feed:http://"] where s.lowercased().hasPrefix(prefix) {
            s = String(s.dropFirst("feed:".count))
        }
        for prefix in ["feed://", "itpc://", "pcast://", "podcast://"] where s.lowercased().hasPrefix(prefix) {
            s = "https://" + s.dropFirst(prefix.count)
        }
        if !s.contains("://") { s = "https://" + s }
        if s.lowercased().hasPrefix("http://") { s = "https://" + s.dropFirst("http://".count) }

        guard var components = URLComponents(string: s),
              components.scheme?.lowercased() == "https",
              let host = components.host, host.contains(".") else {
            throw FeedError.invalidURL
        }
        components.scheme = "https"
        guard let url = components.url else { throw FeedError.invalidURL }
        return url
    }

    func loadFeed(from url: URL) async throws -> ParsedFeed {
        // Fetch over https even when a directory listed the feed as http (App Transport Security
        // blocks plain-HTTP requests). The original URL stays the show's identity.
        var fetchURL = url
        if url.scheme?.lowercased() == "http",
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = "https"
            fetchURL = components.url ?? url
        }
        // Always ask the server: with the default cache policy URLSession may serve a feed
        // from its HTTP cache for hours, so new episodes didn't show up on refresh.
        var request = URLRequest(url: fetchURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.5", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher.fetch(request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw FeedError.network(error.localizedDescription)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FeedError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FeedError.badStatus(http.statusCode)
        }
        guard !data.isEmpty else { throw FeedError.emptyResponse }

        return try FeedParser.parse(data: data, feedURL: url)
    }

    func loadFeed(from string: String) async throws -> ParsedFeed {
        try await loadFeed(from: Self.normalizeFeedURL(string))
    }
}
