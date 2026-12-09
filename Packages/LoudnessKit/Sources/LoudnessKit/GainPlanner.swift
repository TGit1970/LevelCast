import Foundation

public enum TargetMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Ads are brought to the loudness of the show around them. Show audio is untouched.
    case matchShow
    /// Show and ads are both brought to a fixed LUFS level (limited by what the renderer can do).
    case fixedLevel
}

public struct LoudnessSettings: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var targetMode: TargetMode
    /// Used when `targetMode == .fixedLevel`. -16 LUFS is the common podcast delivery level.
    public var fixedTargetLUFS: Double
    /// 0…1. 1 = fully match, 0.5 = close half of the gap ("gentle").
    public var strength: Double
    /// Largest attenuation we will ever apply, in dB.
    public var maxCutDB: Double
    /// Differences smaller than this (LU) are left alone — they're inaudible and not worth a gain change.
    public var toleranceDB: Double
    /// Duration of the gain transition at ad boundaries.
    public var rampDuration: TimeInterval

    public static let fixedTargetRange: ClosedRange<Double> = -24 ... -14

    public init(
        isEnabled: Bool = true,
        targetMode: TargetMode = .matchShow,
        fixedTargetLUFS: Double = -16,
        strength: Double = 1.0,
        maxCutDB: Double = 15,
        toleranceDB: Double = 1.0,
        rampDuration: TimeInterval = 0.5
    ) {
        self.isEnabled = isEnabled
        self.targetMode = targetMode
        self.fixedTargetLUFS = fixedTargetLUFS
        self.strength = strength
        self.maxCutDB = maxCutDB
        self.toleranceDB = toleranceDB
        self.rampDuration = rampDuration
    }

    /// Returns a copy with every field forced into a safe range (used after decoding stored values).
    public func sanitized() -> LoudnessSettings {
        var s = self
        s.fixedTargetLUFS = min(max(s.fixedTargetLUFS, Self.fixedTargetRange.lowerBound), Self.fixedTargetRange.upperBound)
        s.strength = min(max(s.strength, 0), 1)
        s.maxCutDB = min(max(s.maxCutDB, 0), 30)
        s.toleranceDB = min(max(s.toleranceDB, 0), 6)
        s.rampDuration = min(max(s.rampDuration, 0.05), 3)
        return s
    }
}

public enum SegmentKind: Equatable, Sendable {
    case content
    case ad
}

public struct GainSegment: Equatable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let kind: SegmentKind
    /// Measured integrated loudness of this segment, if it was long enough to measure.
    public let measuredLUFS: Double?
    public let gainDB: Double

    public init(start: TimeInterval, end: TimeInterval, kind: SegmentKind, measuredLUFS: Double?, gainDB: Double) {
        self.start = start
        self.end = end
        self.kind = kind
        self.measuredLUFS = measuredLUFS
        self.gainDB = gainDB
    }
}

/// A linear-amplitude volume ramp, as consumed by AVAudioMix.
public struct GainRamp: Equatable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let from: Double
    public let to: Double

    public init(start: TimeInterval, end: TimeInterval, from: Double, to: Double) {
        self.start = start
        self.end = end
        self.from = from
        self.to = to
    }
}

/// Piecewise-linear volume automation for a whole episode.
public struct GainEnvelope: Equatable, Sendable {
    public let initialGain: Double
    /// Sorted, non-overlapping.
    public let ramps: [GainRamp]

    public static let unity = GainEnvelope(initialGain: 1, ramps: [])

    public init(initialGain: Double, ramps: [GainRamp]) {
        self.initialGain = initialGain
        self.ramps = ramps
    }

    public var isUnity: Bool {
        abs(initialGain - 1) < 1e-6 && ramps.isEmpty
    }

    /// Linear gain at time `t`.
    public func gain(at t: TimeInterval) -> Double {
        var g = initialGain
        for r in ramps {
            if t >= r.end {
                g = r.to
            } else if t > r.start {
                return r.from + (r.to - r.from) * (t - r.start) / (r.end - r.start)
            } else {
                break
            }
        }
        return g
    }
}

public struct GainPlan: Equatable, Sendable {
    public let segments: [GainSegment]
    /// Loudness of the show audio (ads excluded).
    public let showLUFS: Double?
    /// The level everything was steered towards.
    public let referenceLUFS: Double?
    public let envelope: GainEnvelope

    public static let empty = GainPlan(segments: [], showLUFS: nil, referenceLUFS: nil, envelope: .unity)

    public init(segments: [GainSegment], showLUFS: Double?, referenceLUFS: Double?, envelope: GainEnvelope) {
        self.segments = segments
        self.showLUFS = showLUFS
        self.referenceLUFS = referenceLUFS
        self.envelope = envelope
    }

    /// Nominal gain (dB, ignoring ramps) at time `t`.
    public func gainDB(at t: TimeInterval) -> Double {
        segments.first { t >= $0.start && t < $0.end }?.gainDB ?? 0
    }

    public func segment(at t: TimeInterval) -> GainSegment? {
        segments.first { t >= $0.start && t < $0.end }
    }
}

/// Pure function: (loudness profile, ad ranges, settings) → gain plan.
///
/// `maxBoostDB` describes the renderer, not the user: AVPlayer's volume (and AVAudioMix)
/// cannot go above unity, so the playback chain passes 0 and ads quieter than the show
/// are left alone. A renderer built on AVAudioEngine could pass a positive value.
public struct GainPlanner {
    public var maxBoostDB: Double

    public init(maxBoostDB: Double = 0) {
        self.maxBoostDB = max(0, maxBoostDB)
    }

    public func plan(
        profile: LoudnessProfile,
        ads: [AdSegment],
        duration: TimeInterval?,
        settings: LoudnessSettings
    ) -> GainPlan {
        guard settings.isEnabled else { return .empty }

        let total = max(duration ?? profile.duration, 0)
        guard total > 0 else { return .empty }

        let adSegments = AdSegment.normalize(ads, duration: total)

        // Split the timeline into alternating content / ad ranges.
        var skeleton: [(range: Range<TimeInterval>, kind: SegmentKind)] = []
        var cursor = 0.0
        for ad in adSegments {
            if ad.start > cursor + 1e-6 { skeleton.append((cursor..<ad.start, .content)) }
            skeleton.append((ad.start..<ad.end, .ad))
            cursor = ad.end
        }
        if total > cursor + 1e-6 { skeleton.append((cursor..<total, .content)) }

        let contentRanges = skeleton.filter { $0.kind == .content }.map { $0.range }
        let showLUFS = profile.integratedLoudness(in: contentRanges.isEmpty ? nil : contentRanges)
            ?? profile.integratedLoudness()
        guard let showLUFS else { return .empty }   // silence: nothing to level

        let cut = settings.maxCutDB
        let boost = maxBoostDB
        let reference: Double
        switch settings.targetMode {
        case .matchShow:
            reference = showLUFS
        case .fixedLevel:
            // Only aim at levels the show itself can actually reach, otherwise ads
            // would be pulled to a level the show can't follow.
            let lower = showLUFS - cut
            let upper = showLUFS + boost
            reference = min(max(settings.fixedTargetLUFS, lower), upper)
        }

        func gainDB(forLoudness loudness: Double?) -> Double {
            guard let loudness else { return 0 }
            let diff = reference - loudness
            if abs(diff) < settings.toleranceDB { return 0 }
            return min(max(diff * settings.strength, -cut), boost)
        }

        let contentGain = gainDB(forLoudness: showLUFS)
        let segments: [GainSegment] = skeleton.map { item in
            switch item.kind {
            case .content:
                return GainSegment(start: item.range.lowerBound, end: item.range.upperBound,
                                   kind: .content, measuredLUFS: showLUFS, gainDB: contentGain)
            case .ad:
                let measured = profile.integratedLoudness(in: [item.range])
                return GainSegment(start: item.range.lowerBound, end: item.range.upperBound,
                                   kind: .ad, measuredLUFS: measured, gainDB: gainDB(forLoudness: measured))
            }
        }

        return GainPlan(
            segments: segments,
            showLUFS: showLUFS,
            referenceLUFS: reference,
            envelope: Self.makeEnvelope(segments: segments, rampDuration: settings.rampDuration)
        )
    }

    static func makeEnvelope(segments: [GainSegment], rampDuration: TimeInterval) -> GainEnvelope {
        guard let first = segments.first else { return .unity }
        var ramps: [GainRamp] = []
        for i in 1..<segments.count {
            let prev = segments[i - 1]
            let next = segments[i]
            let from = LoudnessMath.linear(fromDB: prev.gainDB)
            let to = LoudnessMath.linear(fromDB: next.gainDB)
            guard abs(from - to) > 1e-6 else { continue }
            // Ramp is centred on the boundary and never longer than either neighbour,
            // so consecutive ramps cannot overlap.
            let half = min(rampDuration, prev.end - prev.start, next.end - next.start) / 2
            guard half > 0 else { continue }
            ramps.append(GainRamp(start: next.start - half, end: next.start + half, from: from, to: to))
        }
        return GainEnvelope(initialGain: LoudnessMath.linear(fromDB: first.gainDB), ramps: ramps)
    }
}
