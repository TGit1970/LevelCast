import Foundation

/// Where an ad range came from.
public enum AdSource: String, Codable, Equatable, Sendable {
    /// Chapter whose title looks like an ad ("Sponsor", "Ad break", …).
    case chapter
    /// Explicit ad flag in feed/chapter metadata.
    case feedMarker
    /// Listener tapped "This is an ad".
    case manual
    /// Found by `LoudStretchDetector`: steadily louder than the show. Leveled, never skipped.
    case loudness
}

public struct AdSegment: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval
    public var source: AdSource

    public init(start: TimeInterval, end: TimeInterval, source: AdSource) {
        self.start = start
        self.end = end
        self.source = source
    }

    public var id: String { "\(source.rawValue)-\(Int(start * 10))-\(Int(end * 10))" }
    public var duration: TimeInterval { end - start }

    /// Clamp to [0, duration], drop degenerate ranges, sort, and merge overlapping or touching ones.
    /// The merged range keeps the source of the earliest segment.
    public static func normalize(
        _ segments: [AdSegment],
        duration: TimeInterval?,
        minimumLength: TimeInterval = 1.0
    ) -> [AdSegment] {
        let clamped: [AdSegment] = segments.compactMap { seg in
            guard seg.start.isFinite, seg.end.isFinite else { return nil }
            let start = max(0, seg.start)
            let end = duration.map { min(seg.end, $0) } ?? seg.end
            guard end - start >= minimumLength else { return nil }
            return AdSegment(start: start, end: end, source: seg.source)
        }.sorted { $0.start < $1.start }

        var merged: [AdSegment] = []
        for seg in clamped {
            if var last = merged.last, seg.start <= last.end + 0.001 {
                last.end = max(last.end, seg.end)
                merged[merged.count - 1] = last
            } else {
                merged.append(seg)
            }
        }
        return merged
    }
}

/// A chapter from an ID3 CHAP frame, Podcasting 2.0 chapters JSON, or similar.
public struct ChapterMark: Codable, Equatable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval?
    public var title: String
    /// Explicit ad flag from metadata, when the publisher provides one.
    /// `true` = ad, `false` = definitely not an ad (overrides title heuristics), nil = unknown.
    public var isAd: Bool?

    public init(start: TimeInterval, end: TimeInterval? = nil, title: String, isAd: Bool? = nil) {
        self.start = start
        self.end = end
        self.title = title
        self.isAd = isAd
    }
}

/// Turns chapter marks into ad ranges.
///
/// There is no industry-standard ad marker in RSS. What publishers actually ship is
/// (a) chapters whose titles say "Ad"/"Sponsor", or (b) a custom flag in chapter JSON.
/// We honour both. We do NOT guess ads from audio alone: a wrong guess would duck
/// real content, which is worse than leaving an ad alone.
public enum ChapterAdClassifier {
    private static let patterns: [NSRegularExpression] = [
        #"\bads?\b"#,
        #"\bad[- ]?breaks?\b"#,
        #"\badvert(isement|isements|isers?)?\b"#,
        #"\bsponsor(s|ed)?\b"#,
        #"\bsponsored (message|segment)\b"#,
        #"\bpromo\b"#,
        #"\bcommercials?\b"#,
        #"\bbrought to you by\b"#,
        #"\bmessage from (our|the) sponsors?\b"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    public static func looksLikeAd(title: String) -> Bool {
        let range = NSRange(title.startIndex..., in: title)
        return patterns.contains { $0.firstMatch(in: title, options: [], range: range) != nil }
    }

    public static func adSegments(from chapters: [ChapterMark], duration: TimeInterval?) -> [AdSegment] {
        let sorted = chapters.sorted { $0.start < $1.start }
        var result: [AdSegment] = []
        for (i, chapter) in sorted.enumerated() {
            let source: AdSource
            switch chapter.isAd {
            case .some(true): source = .feedMarker
            case .some(false): continue
            case .none:
                guard looksLikeAd(title: chapter.title) else { continue }
                source = .chapter
            }
            let nextStart = i + 1 < sorted.count ? sorted[i + 1].start : nil
            guard let end = chapter.end ?? nextStart ?? duration, end > chapter.start else { continue }
            result.append(AdSegment(start: chapter.start, end: end, source: source))
        }
        return result
    }
}

/// The listener's manual "this is an ad" marks for one episode.
///
/// Two-tap model: "Ad starts now" opens a mark; "Ad ends now" closes it. While a mark is
/// open we assume `provisionalLength` seconds so the leveling starts immediately instead
/// of waiting for the second tap.
public struct ManualAdMarks: Codable, Equatable, Sendable {
    public static let provisionalLength: TimeInterval = 60

    public private(set) var segments: [AdSegment] = []
    public private(set) var openStart: TimeInterval?

    public init() {}

    public var hasOpenMark: Bool { openStart != nil }

    public mutating func beginAd(at time: TimeInterval) {
        openStart = max(0, time)
    }

    /// Closes the open mark. Returns false if there was none, or the range is shorter than 1 s.
    @discardableResult
    public mutating func endAd(at time: TimeInterval) -> Bool {
        guard let start = openStart else { return false }
        openStart = nil
        guard time - start >= 1 else { return false }
        segments.append(AdSegment(start: start, end: time, source: .manual))
        return true
    }

    public mutating func addAd(from start: TimeInterval, to end: TimeInterval) {
        guard end - start >= 1 else { return }
        segments.append(AdSegment(start: max(0, start), end: end, source: .manual))
    }

    public mutating func cancelOpenMark() { openStart = nil }

    public mutating func remove(id: String) {
        segments.removeAll { $0.id == id }
    }

    public mutating func removeAll() {
        segments = []
        openStart = nil
    }

    /// Closed segments plus the provisional range of an open mark.
    public func effectiveSegments(duration: TimeInterval?) -> [AdSegment] {
        var all = segments
        if let start = openStart {
            var end = start + Self.provisionalLength
            if let duration { end = min(end, duration) }
            all.append(AdSegment(start: start, end: end, source: .manual))
        }
        return all
    }
}
