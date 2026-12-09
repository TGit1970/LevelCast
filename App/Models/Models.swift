import Foundation

struct Podcast: Codable, Identifiable, Equatable, Hashable {
    let feedURL: URL
    var title: String
    var author: String
    var summary: String
    var artworkURL: URL?

    var id: String { feedURL.absoluteString }
}

struct Episode: Codable, Identifiable, Equatable, Hashable {
    /// Feed `<guid>`, falling back to the enclosure URL.
    let id: String
    let podcastID: String
    var podcastTitle: String
    var title: String
    var summary: String
    var publishedAt: Date?
    var duration: TimeInterval?
    let audioURL: URL
    /// Podcasting 2.0 `<podcast:chapters url="…">`.
    var chaptersURL: URL?
    var artworkURL: URL?
    var episodeNumber: Int?
    var seasonNumber: Int?
    var isExplicit: Bool = false
}

struct ParsedFeed: Equatable {
    var podcast: Podcast
    var episodes: [Episode]
}

struct EpisodeProgress: Codable, Equatable {
    var position: TimeInterval = 0
    var isPlayed = false
    var lastPlayedAt: Date?
}
