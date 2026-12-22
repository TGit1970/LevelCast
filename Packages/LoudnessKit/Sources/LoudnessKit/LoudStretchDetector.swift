import Foundation

/// Finds stretches of an episode that are clearly and steadily louder than the show around them —
/// in practice, dynamically inserted ads, which publishers rarely mark.
///
/// This works from loudness alone, so it cannot tell an ad from a loud bit of show. It asks for a
/// sustained difference before calling something an ad (a shout or a laugh is short; an ad mixed
/// hot stays hot for its whole length), and only skippable ("clear-cut") ones may be jumped over.
/// Shorter or livelier loud parts (music beds, stings, intros) are reported too, as loud parts
/// that are only turned down to the show's level.
public struct LoudStretchDetector: Equatable, Sendable {
    /// Short-term loudness is measured over this many seconds (centred), once per second.
    public var windowSeconds: Int
    /// The show's local level is the median short-term loudness over ± this many seconds.
    public var referenceRadius: Int
    /// How far above the local show level a second must be to count as loud (LU).
    public var thresholdLU: Double
    /// Loud runs shorter than this are ignored (seconds).
    public var minimumLength: TimeInterval
    /// Quieter gaps up to this long inside a loud run are bridged (pauses between two ads).
    public var maximumGap: TimeInterval
    /// Edges are moved to the sharpest loudness change within ± this many seconds.
    public var edgeSearch: Int
    /// A stretch this much louder than the show (LU) is kept however it sounds.
    public var strongLiftLU: Double
    /// Otherwise it must be as steady as produced ads are (heavily compressed): the spread
    /// (standard deviation, LU) of its per-second loudness may not exceed this. Lively
    /// conversation swings much more, which is what separates a loud bit of show from an ad.
    public var maximumSpreadLU: Double
    /// Skippable ("clear-cut") when at least `strongLiftLU` louder with spread ≤ this …
    public var clearCutSpreadLU: Double = 2.5
    /// … or at least this much louder with spread ≤ `tightSpreadLU` (produced spots are flat).
    public var moderateLiftLU: Double = 4.5
    public var tightSpreadLU: Double = 2.0
    /// After edges are snapped, a stretch must still be this long (seconds).
    public var snappedMinimumLength: TimeInterval = 15
    /// Loud parts that don't qualify as ads are reported (for leveling) from this length (seconds).
    public var loudPartMinimumLength: TimeInterval = 10
    /// Ad breaks are a few minutes at most; anything longer is only leveled, never skipped,
    /// however ad-like it sounds (a loud closing song or segment would otherwise vanish).
    public var maximumSkippableLength: TimeInterval = 300

    public init(windowSeconds: Int = 8,
                referenceRadius: Int = 600,
                thresholdLU: Double = 3,
                minimumLength: TimeInterval = 20,
                maximumGap: TimeInterval = 4,
                edgeSearch: Int = 6,
                strongLiftLU: Double = 6,
                maximumSpreadLU: Double = 2) {
        self.strongLiftLU = strongLiftLU
        self.maximumSpreadLU = maximumSpreadLU
        self.windowSeconds = windowSeconds
        self.referenceRadius = referenceRadius
        self.thresholdLU = thresholdLU
        self.minimumLength = minimumLength
        self.maximumGap = maximumGap
        self.edgeSearch = edgeSearch
    }

    /// A detected stretch and how sure the detector is that it's an ad.
    public struct Stretch: Equatable, Sendable {
        public let segment: AdSegment
        /// How much louder than the show around it (LU).
        public let liftLU: Double
        /// Spread of its per-second loudness (LU); nil if it couldn't be judged.
        public let spreadLU: Double?
        /// Both far louder than the show *and* ad-steady: safe enough to skip, not just level.
        public let isClearCut: Bool
        /// Long and steady (or far louder) enough to be an ad. When false this is just a loud part
        /// of the episode (music, a sting, a lively bit): turned down, never listed as an ad or skipped.
        public let isAd: Bool

        public init(segment: AdSegment, liftLU: Double, spreadLU: Double?, isClearCut: Bool, isAd: Bool = true) {
            self.segment = segment
            self.liftLU = liftLU
            self.spreadLU = spreadLU
            self.isClearCut = isClearCut
            self.isAd = isAd
        }
    }

    /// Ads only (loud parts that aren't ads are left out).
    public func detect(in profile: LoudnessProfile) -> [AdSegment] {
        detectStretches(in: profile).filter(\.isAd).map(\.segment)
    }

    public func detectStretches(in profile: LoudnessProfile) -> [Stretch] {
        let hopsPerSecond = max(1, Int((1 / profile.hopDuration).rounded()))
        let seconds = profile.hopEnergies.count / hopsPerSecond
        let shortestRun = min(minimumLength, loudPartMinimumLength)
        guard seconds >= Int(shortestRun) + windowSeconds else { return [] }

        // 1. Mean K-weighted energy of each second.
        var secondEnergy = [Double](repeating: 0, count: seconds)
        for s in 0..<seconds {
            var sum = 0.0
            for h in (s * hopsPerSecond)..<((s + 1) * hopsPerSecond) { sum += profile.hopEnergies[h] }
            secondEnergy[s] = sum / Double(hopsPerSecond)
        }

        // 2. Short-term loudness per second: gated, so pauses between sentences don't drag it down.
        let blocksPerSecond = hopsPerSecond
        let half = windowSeconds / 2
        var shortTerm = [Double?](repeating: nil, count: seconds)
        var blocks: [Double] = []
        for s in 0..<seconds {
            let firstBlock = max(0, (s - half) * blocksPerSecond)
            let lastBlock = min(profile.blockCount, (s + half + 1) * blocksPerSecond)
            guard lastBlock > firstBlock else { continue }
            blocks.removeAll(keepingCapacity: true)
            for b in firstBlock..<lastBlock { blocks.append(profile.blockEnergy(at: b)) }
            shortTerm[s] = LoudnessMath.gatedLoudness(blockEnergies: blocks)
        }

        // 3. The show's local level: a running median, which ignores a few minutes of ads.
        //    Sampled every 5 s and held, to keep this cheap on hour-long episodes. The window keeps
        //    its full width near the start and end (it slides inwards), so a loud intro or outro
        //    can't make up most of it and pass for the show's level.
        guard shortTerm.contains(where: { $0 != nil }) else { return [] }
        var reference = [Double?](repeating: nil, count: seconds)
        var lastValue: Double?
        for s in 0..<seconds {
            if s % 5 == 0 {
                let lo = max(0, min(s - referenceRadius, seconds - 1 - 2 * referenceRadius))
                let hi = min(seconds - 1, lo + 2 * referenceRadius)
                lastValue = Self.median(shortTerm[lo...hi].compactMap { $0 }) ?? lastValue
            }
            reference[s] = lastValue
        }

        // 4. Seconds that are clearly louder than the show around them.
        var loud = [Bool](repeating: false, count: seconds)
        for s in 0..<seconds {
            if let l = shortTerm[s], let r = reference[s], l - r >= thresholdLU { loud[s] = true }
        }

        // 5. Runs of loud seconds, bridging short gaps, long enough to matter.
        var runs: [(Int, Int)] = []
        var s = 0
        while s < seconds {
            guard loud[s] else { s += 1; continue }
            var end = s + 1
            var probe = end
            while probe < seconds {
                if loud[probe] { end = probe + 1; probe += 1 }
                else if Double(probe - end + 1) <= maximumGap { probe += 1 }
                else { break }
            }
            if Double(end - s) >= shortestRun { runs.append((s, end)) }
            s = end
        }

        // 6. Snap each edge to the sharpest loudness step nearby (the short-term window blurs them).
        // 7. Ads are stretches that are long enough and either far louder than the show or
        //    ad-steady. Anything else that is still clearly loud is a loud part (leveled only).
        return runs.compactMap { run in
            let start = snapEdge(near: run.0, rising: true, energies: secondEnergy)
            let end = max(snapEdge(near: run.1, rising: false, energies: secondEnergy), start + 1)
            let longEnough = Double(run.1 - run.0) >= minimumLength && Double(end - start) >= snappedMinimumLength
            guard longEnough || Double(end - start) >= loudPartMinimumLength * 0.8 else { return nil }
            guard let ref = reference[min(seconds - 1, (start + end) / 2)] else { return nil }
            let blocks = (start * blocksPerSecond)..<min(profile.blockCount, end * blocksPerSecond)
            guard let level = LoudnessMath.gatedLoudness(blockEnergies: blocks.map(profile.blockEnergy(at:))) else { return nil }
            let lift = level - ref
            guard lift >= thresholdLU else { return nil }
            // Judge steadiness on the inside: the edge seconds are part show, part ad.
            let inner = (end - start > 4) ? (start + 1)..<(end - 1) : start..<end
            let spread = Self.spread(of: secondEnergy[inner], floor: level - 12)
            let steady = spread.map { $0 <= maximumSpreadLU } ?? false
            let isAd = longEnough && (lift >= strongLiftLU || steady)
            // Clear-cut (skippable): far louder and reasonably steady, or clearly louder and steady.
            let clearCut = isAd && Double(end - start) <= maximumSkippableLength && (spread.map { s in
                (lift >= strongLiftLU && s <= clearCutSpreadLU) || (lift >= moderateLiftLU && s <= tightSpreadLU)
            } ?? false)
            return Stretch(segment: AdSegment(start: Double(start), end: Double(end), source: .loudness),
                           liftLU: lift, spreadLU: spread, isClearCut: clearCut, isAd: isAd)
        }
    }

    /// Standard deviation (LU) of per-second loudness, ignoring seconds quieter than `floor`
    /// (pauses between sentences). Nil if too few seconds are left to judge.
    static func spread(of energies: ArraySlice<Double>, floor: Double) -> Double? {
        let levels = energies.compactMap { e -> Double? in
            guard e > 0 else { return nil }
            let l = LoudnessMath.lufs(fromEnergy: e)
            return l >= floor ? l : nil
        }
        guard levels.count >= 5 else { return nil }
        let mean = levels.reduce(0, +) / Double(levels.count)
        let variance = levels.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(levels.count)
        return variance.squareRoot()
    }

    /// Second boundary within ±`edgeSearch` of `guess` with the largest loudness rise (or fall)
    /// between the 2 s before and the 2 s after it.
    private func snapEdge(near guess: Int, rising: Bool, energies: [Double]) -> Int {
        let n = energies.count
        func level(_ range: Range<Int>) -> Double? {
            let r = max(0, range.lowerBound)..<min(n, range.upperBound)
            guard !r.isEmpty else { return nil }
            let mean = energies[r].reduce(0, +) / Double(r.count)
            return mean > 0 ? LoudnessMath.lufs(fromEnergy: mean) : nil
        }
        var best = guess
        var bestStep = 0.0
        for edge in max(0, guess - edgeSearch)...min(n, guess + edgeSearch) {
            guard let before = level((edge - 2)..<edge), let after = level(edge..<(edge + 2)) else { continue }
            let step = rising ? after - before : before - after
            if step > bestStep { bestStep = step; best = edge }
        }
        return best
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
