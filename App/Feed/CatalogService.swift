import Foundation

/// A show in Apple's public podcast directory (iTunes Search API — no key required).
struct CatalogShow: Identifiable, Equatable, Hashable {
    let id: Int
    let title: String
    let author: String
    let artworkURL: URL?
    let feedURL: URL?
    let genre: String?

    var podcast: Podcast? {
        guard let feedURL else { return nil }
        return Podcast(feedURL: feedURL, title: title, author: author, summary: "", artworkURL: artworkURL)
    }
}

struct CatalogService {
    let fetcher: HTTPFetching
    var country: String = Locale.current.region?.identifier.lowercased() ?? "us"

    init(fetcher: HTTPFetching = URLSession.shared) {
        self.fetcher = fetcher
    }

    // MARK: Wire formats

    private struct LookupResponse: Decodable {
        struct Item: Decodable {
            let collectionId: Int?
            let collectionName: String?
            let artistName: String?
            let feedUrl: String?
            let artworkUrl600: String?
            let artworkUrl100: String?
            let primaryGenreName: String?
        }
        let results: [Item]
    }

    private struct ChartResponse: Decodable {
        struct Feed: Decodable {
            struct Item: Decodable { let id: String }
            let results: [Item]
        }
        let feed: Feed
    }

    // MARK: API

    func search(term: String, limit: Int = 25) async throws -> [CatalogShow] {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var c = URLComponents(string: "https://itunes.apple.com/search")!
        c.queryItems = [
            .init(name: "media", value: "podcast"),
            .init(name: "entity", value: "podcast"),
            .init(name: "term", value: trimmed),
            .init(name: "limit", value: String(limit)),
            .init(name: "country", value: country)
        ]
        return try await lookupShows(url: c.url!)
    }

    /// Apple's top-charts feed only lists IDs, so we resolve them to feed URLs with a second call.
    func topShows(limit: Int = 25) async throws -> [CatalogShow] {
        let chartURL = URL(string: "https://rss.applemarketingtools.com/api/v2/\(country)/podcasts/top/\(limit)/podcasts.json")!
        let data = try await get(chartURL)
        let ids: [String]
        do {
            ids = try JSONDecoder().decode(ChartResponse.self, from: data).feed.results.map(\.id)
        } catch {
            throw FeedError.malformedXML("Unexpected chart response")
        }
        guard !ids.isEmpty else { return [] }

        var c = URLComponents(string: "https://itunes.apple.com/lookup")!
        c.queryItems = [.init(name: "id", value: ids.joined(separator: ",")), .init(name: "entity", value: "podcast")]
        let shows = try await lookupShows(url: c.url!)
        // Preserve chart order.
        var order: [Int: Int] = [:]
        for (index, id) in ids.enumerated() {
            if let intID = Int(id) { order[intID] = index }
        }
        return shows.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
    }

    // MARK: Internals

    private func lookupShows(url: URL) async throws -> [CatalogShow] {
        let data = try await get(url)
        let decoded: LookupResponse
        do {
            decoded = try JSONDecoder().decode(LookupResponse.self, from: data)
        } catch {
            throw FeedError.malformedXML("Unexpected catalog response")
        }
        return decoded.results.compactMap { item in
            guard let id = item.collectionId, let name = item.collectionName else { return nil }
            return CatalogShow(
                id: id,
                title: name,
                author: item.artistName ?? "",
                artworkURL: (item.artworkUrl600 ?? item.artworkUrl100).flatMap(URL.init(string:)),
                feedURL: item.feedUrl.flatMap { FeedParser.url(from: $0) },
                genre: item.primaryGenreName
            )
        }
    }

    private func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await fetcher.fetch(request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw FeedError.badStatus(http.statusCode)
            }
            return data
        } catch let error as FeedError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FeedError.network(error.localizedDescription)
        }
    }
}
