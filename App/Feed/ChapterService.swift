import AVFoundation
import Foundation
import LoudnessKit

protocol ChapterProviding {
    func chapters(for episode: Episode, localFile: URL?) async throws -> [ChapterMark]
}

/// Collects chapter marks for an episode, in this order:
///  1. Podcasting 2.0 `<podcast:chapters>` JSON (title, startTime, optional endTime, optional `ad`/`isAd` flag).
///  2. ID3 CHAP / QuickTime chapter metadata embedded in the audio file.
/// Failures in (1) fall through to (2); an episode with neither simply has no chapters.
struct ChapterService: ChapterProviding {
    let fetcher: HTTPFetching
    var id3Timeout: TimeInterval = 8

    init(fetcher: HTTPFetching = URLSession.shared, id3Timeout: TimeInterval = 8) {
        self.fetcher = fetcher
        self.id3Timeout = id3Timeout
    }

    func chapters(for episode: Episode, localFile: URL?) async throws -> [ChapterMark] {
        if let url = episode.chaptersURL,
           let marks = try? await jsonChapters(from: url), !marks.isEmpty {
            return marks
        }
        try Task.checkCancellation()
        let source = localFile ?? episode.audioURL
        return (try? await Self.embeddedChapters(in: source, timeout: id3Timeout)) ?? []
    }

    // MARK: JSON

    private struct ChaptersDocument: Decodable {
        struct Chapter: Decodable {
            let startTime: Double
            let endTime: Double?
            let title: String?
            let ad: Bool?
            let isAd: Bool?
        }
        let chapters: [Chapter]
    }

    private func jsonChapters(from url: URL) async throws -> [ChapterMark] {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await fetcher.fetch(request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FeedError.badStatus(http.statusCode)
        }
        return try Self.parseChaptersJSON(data)
    }

    static func parseChaptersJSON(_ data: Data) throws -> [ChapterMark] {
        let doc = try JSONDecoder().decode(ChaptersDocument.self, from: data)
        return doc.chapters
            .filter { $0.startTime.isFinite && $0.startTime >= 0 }
            .map { ChapterMark(start: $0.startTime, end: $0.endTime, title: $0.title ?? "", isAd: $0.ad ?? $0.isAd) }
            .sorted { $0.start < $1.start }
    }

    // MARK: Embedded (ID3 / QuickTime)

    static func embeddedChapters(in url: URL, timeout: TimeInterval) async throws -> [ChapterMark] {
        try await withThrowingTaskGroup(of: [ChapterMark].self) { group in
            group.addTask {
                let asset = AVURLAsset(url: url)
                let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)
                var marks: [ChapterMark] = []
                for g in groups {
                    var title = ""
                    for item in g.items where item.identifier == .commonIdentifierTitle {
                        title = (try? await item.load(.stringValue)) ?? ""
                        break
                    }
                    let start = g.timeRange.start.seconds
                    let end = g.timeRange.end.seconds
                    guard start.isFinite else { continue }
                    marks.append(ChapterMark(start: start, end: end.isFinite ? end : nil, title: title))
                }
                return marks.sorted { $0.start < $1.start }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return []   // timed out: treat as "no chapters" rather than blocking the pipeline
            }
            let first = try await group.next() ?? []
            group.cancelAll()
            return first
        }
    }
}
