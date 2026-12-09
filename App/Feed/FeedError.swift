import Foundation

/// Everything that can go wrong between "user typed a URL" and "we have episodes".
enum FeedError: LocalizedError, Equatable {
    case invalidURL
    case network(String)
    case badStatus(Int)
    case emptyResponse
    case notAFeed
    case malformedXML(String)
    case noPlayableEpisodes

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "That doesn't look like a valid feed URL."
        case .network(let message):
            return "Couldn't reach the server. \(message)"
        case .badStatus(let code):
            return "The server responded with an error (\(code))."
        case .emptyResponse:
            return "The server returned an empty response."
        case .notAFeed:
            return "That address isn't a podcast RSS feed."
        case .malformedXML:
            return "The feed couldn't be read because it is damaged or incomplete."
        case .noPlayableEpisodes:
            return "This feed has no playable audio episodes."
        }
    }

    /// Worth showing a "Try Again" button for.
    var isRetryable: Bool {
        switch self {
        case .network, .emptyResponse: return true
        case .badStatus(let code): return code >= 500 || code == 429
        default: return false
        }
    }
}
