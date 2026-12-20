import Foundation

/// How a reported pause was checked.
public enum PauseCheck: String, Sendable, Codable {
    /// The ECG shows no beat for the whole interval.
    case ecgConfirmed = "ecg_confirmed"
    /// Movement artifact (or a too-weak signal) hides the interval, so the ECG can't tell.
    case ecgUnreadable = "ecg_unreadable"
    /// No ECG was streaming; only the strap's R-R value backs it.
    case noECG = "no_ecg"
}

public enum PauseVerdict: Equatable, Sendable {
    case confirmed
    /// The ECG shows beats inside the interval: the strap missed them (or didn't count an extra beat).
    case refuted(ecgBeats: Int)
    case unreadable
    case noECG
}

/// How an extra beat was checked against the ECG.
public enum BeatCheck: String, Sendable, Codable, Hashable {
    /// The ECG shows a beat where the strap put each one.
    case ecgConfirmed = "ecg_confirmed"
    /// Noise or movement in the ECG hides it. An early beat still counts, as unconfirmed (timing alone),
    /// unless the next beat lands on schedule; a doubled interval doesn't.
    case ecgUnreadable = "ecg_unreadable"
    /// No ECG to check against (not streaming, or not yet lined up with the strap).
    case noECG = "no_ecg"
    /// Movement, not a heartbeat: a deflection that left the rhythm untouched, or one during movement
    /// that isn't shaped like a QRS. Not counted.
    case artifact
}

public enum BeatVerdict: Equatable, Sendable {
    case confirmed
    /// Clean ECG with no beat where the strap put the extra one (or, for a doubled interval,
    /// nothing inside it): a strap glitch.
    case refuted
    case unreadable
    case noECG
}

/// The last couple of minutes of ECG, used to check what the strap's R-R stream claims.
///
/// The H10's R-R values come from its own beat detector, which can lose track during movement
/// and for several seconds afterwards, then report one long interval that spans beats it missed
/// (Dec 10 recording: 4,982 ms and 3,857 ms "pauses" over a clean ECG with a beat every second),
/// or split a normal interval in two. The strap's beat times also run a few seconds behind the
/// ECG (the strap reports each R-R interval about 2.7 s after the beat), so every check takes times
/// already shifted onto the ECG clock; `estimateOffset(beats:)` finds that shift.
public struct ECGWindow: Sendable {
    public var keepSeconds: Double
    public private(set) var times: [Double] = []
    public private(set) var microvolts: [Double] = []
    /// ECG minus a moving median (removes breathing and movement drift, keeps the QRS).
    /// Trails `times` by `baselineHalfWidth` samples.
    private var hp: [Double] = []
    private var median: [Double] = []
    private var medianLo = 0
    private var medianHi = -1

    /// Moving-median half-width for removing baseline wander (≈0.2 s at 130 Hz).
    static let baselineHalfWidth = 26
    /// Strap beats and ECG R-peaks, once lined up, agree to within a few tens of ms;
    /// this allows for the R-peak landing at a different point of an odd-shaped beat.
    static let beatTolerance = 0.12
    /// A deflection this size (times the typical R amplitude) counts as a beat; under the lower one, as none.
    static let beatLevel = 0.3
    static let noBeatLevel = 0.12
    /// An unreported beat inside an ordinary interval must be at least this big (23:18:33: 0.8).
    static let betweenBeatLevel = 0.5
    /// ...at least this steep relative to the normal beats (wide extra beats rise slower: 0.30–1.07
    /// on Dec 10–11; the slowest movement swing 0.11)...
    static let betweenBeatSharpness = 0.25
    /// ...and the trace must come back to its level (extra beats 0.03–0.11; movement swings 0.30–1.02).
    static let betweenBeatMaxStep = 0.2
    /// Something this big that no strap beat explains is noise or a missed beat.
    static let strayLevel = 0.4
    /// Median |ECG| between beats above this (times the R amplitude) is too noisy to judge.
    static let maxNoiseFloor = 0.05

    public init(keepSeconds: Double = 150) { self.keepSeconds = keepSeconds }

    public var lastSampleTime: Double? { times.last }
    /// The newest time that can be analysed (the filter needs ~0.2 s of samples after it).
    var analysedUntil: Double? { hp.isEmpty ? nil : times[hp.count - 1] }

    public mutating func append(times t: [Double], microvolts uv: [Int32]) {
        guard t.count == uv.count, let newest = t.last else { return }
        if let last = times.last, t[0] <= last {
            // Out-of-order or repeated frame: keep only what's newer.
            for (ti, vi) in zip(t, uv) where ti > (times.last ?? -.infinity) {
                times.append(ti); microvolts.append(Double(vi))
            }
        } else {
            times += t
            microvolts += uv.map(Double.init)
        }
        filterNewSamples()
        // Trim in batches rather than on every frame, never past the filter's window.
        if let first = times.first, newest - first > keepSeconds + 10 {
            let cut = min(lowerBound(newest - keepSeconds), medianLo, hp.count)
            times.removeFirst(cut)
            microvolts.removeFirst(cut)
            hp.removeFirst(cut)
            medianLo -= cut
            medianHi -= cut
        }
    }

    public mutating func removeAll() {
        times.removeAll()
        microvolts.removeAll()
        hp.removeAll()
        median.removeAll()
        medianLo = 0
        medianHi = -1
    }

    /// Computes the high-passed value for every sample whose median window is now complete,
    /// keeping the window's values sorted as it slides.
    private mutating func filterNewSamples() {
        let w = Self.baselineHalfWidth
        while hp.count + w < times.count {
            let k = hp.count
            while medianHi < k + w {
                medianHi += 1
                let v = microvolts[medianHi]
                median.insert(v, at: Self.insertionIndex(median, v))
            }
            while medianLo < max(0, k - w) {
                let v = microvolts[medianLo]
                let i = Self.insertionIndex(median, v)
                if i < median.count, median[i] == v { median.remove(at: i) }
                medianLo += 1
            }
            hp.append(microvolts[k] - median[median.count / 2])
        }
    }

    private static func insertionIndex(_ a: [Double], _ v: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if a[mid] < v { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: - Lining the strap up with the ECG

    /// Strap beat time minus ECG time for the same beat, found by matching the strap's R-R
    /// intervals against the intervals between ECG R-peaks. Matching intervals (not just times)
    /// keeps a steady rhythm from lining up one beat off. Returns the candidates found, best first.
    public func offsetCandidates(beats: [RRInterval], range: ClosedRange<Double> = -5...15) -> [(offset: Double, matched: Int)] {
        guard beats.count >= 12, let first = beats.first, let last = beats.last, let end = analysedUntil else { return [] }
        let a = first.t - first.ms / 1000 - range.upperBound - 0.5
        let b = min(end, last.t - range.lowerBound + 0.5)
        guard b - a > 10, let amp = rAmplitude(before: b, seconds: 60),
              let peaks = analyse(from: a, to: b, rAmplitude: amp)?.peaks, peaks.count >= 8 else { return [] }

        var candidates: [Double] = []
        for anchor in [beats[beats.count / 4], beats[beats.count / 2], beats[3 * beats.count / 4]] {
            for p in peaks where range.contains(anchor.t - p) { candidates.append(anchor.t - p) }
        }
        candidates.sort()
        var merged: [Double] = []
        for c in candidates where merged.last.map({ c - $0 > 0.04 }) ?? true { merged.append(c) }

        func nearest(_ x: Double) -> Int {
            var lo = 0, hi = peaks.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if peaks[mid] < x { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0, lo == peaks.count || x - peaks[lo - 1] < peaks[lo] - x { return lo - 1 }
            return lo
        }
        var scored: [(offset: Double, matched: Int)] = []
        for d in merged {
            var residuals: [Double] = []
            for s in beats {
                let j = nearest(s.t - d)
                guard j > 0, abs(peaks[j] - (s.t - d)) <= 0.08,
                      abs((peaks[j] - peaks[j - 1]) * 1000 - s.ms) <= 30 else { continue }
                residuals.append(s.t - peaks[j])
            }
            if !residuals.isEmpty { scored.append((Stats.median(residuals), residuals.count)) }
        }
        scored.sort { $0.matched > $1.matched }
        // Keep one entry per distinct offset.
        var out: [(offset: Double, matched: Int)] = []
        for c in scored where !out.contains(where: { abs($0.offset - c.offset) < 0.25 }) { out.append(c) }
        return out
    }

    // MARK: - Checking a pause

    /// Checks a strap interval of `durationMs` ending at `t1` (already on the ECG clock).
    public func checkPause(endingAt t1: Double, durationMs: Double) -> PauseVerdict {
        let t0 = t1 - durationMs / 1000
        guard let c = context(from: t0 - 1.5, to: t1 + 1.5) else { return .noECG }
        let tol = Self.beatTolerance
        guard let a = analyse(from: t0 - 1.5, to: t1 + 1.5, rAmplitude: c.amp) else { return .noECG }
        // Clear R-peaks inside disprove the pause even if movement spoiled another part of it,
        // as long as each sits on a quiet stretch well away from the artifact.
        let inside = a.peaks.filter { p in
            p > t0 + 0.3 && p < t1 - 0.3 && !a.artifact.contains { abs($0 - p) < 0.6 }
                && c.noiseFloor(from: p - 0.6, to: p + 0.6, excluding: [p]) <= Self.maxNoiseFloor
        }
        if !inside.isEmpty { return .refuted(ecgBeats: inside.count) }
        if c.artifact || c.noiseFloor(excluding: [t0, t1]) > Self.maxNoiseFloor { return .unreadable }
        let startBeat = c.deflection(at: t0, tolerance: tol) >= Self.beatLevel
        let endBeat = c.deflection(at: t1, tolerance: tol) >= Self.beatLevel
        // Anything beat-sized inside means the strap's interval can't be trusted.
        let stray = c.strays(from: t0 + 0.3, to: t1 - 0.3, explainedBy: [])
        if !startBeat || !endBeat || !stray.isEmpty { return .unreadable }
        return .confirmed
    }

    /// Movement or handling the strap swamps the ECG between `a` and `b` (ECG clock): spikes far
    /// bigger than a heartbeat, or a noisy trace between `beats`. False when there's no ECG to judge.
    /// Doesn't ask whether each strap beat is on the ECG: in real AFib the two can be out of step
    /// for a while, though the trace itself is clean.
    public func isSwamped(from a: Double, to b: Double, beats: [Double]) -> Bool {
        guard let c = context(from: a - 0.3, to: b + 0.3) else { return false }
        return c.artifact || c.noiseFloor(excluding: beats) > Self.maxNoiseFloor
    }

    // MARK: - Checking an extra beat

    /// An early beat at `early` between strap beats at `previous` and `next` (ECG clock).
    public func checkEarlyBeat(previous: Double, early: Double, next: Double) -> BeatVerdict {
        guard let c = context(from: previous - 0.6, to: next + 0.6) else { return .noECG }
        if c.artifact || c.noiseFloor(excluding: [previous, early, next]) > Self.maxNoiseFloor { return .unreadable }
        let tol = Self.beatTolerance
        guard c.deflection(at: previous, tolerance: tol) >= Self.beatLevel,
              c.deflection(at: next, tolerance: tol) >= Self.beatLevel,
              c.strays(from: previous - 0.4, to: next + 0.4, explainedBy: [previous, early, next]).isEmpty
        else { return .unreadable }
        let e = c.deflection(at: early, tolerance: tol)
        if e >= Self.beatLevel { return .confirmed }
        return e < Self.noBeatLevel ? .refuted : .unreadable
    }

    /// A doubled interval from `start` to `end` (ECG clock) that should hide an extra beat.
    public func checkHiddenBeat(start: Double, end: Double) -> BeatVerdict {
        guard let c = context(from: start - 0.6, to: end + 0.6) else { return .noECG }
        let tol = Self.beatTolerance
        let insideFrom = start + 0.2, insideTo = end - 0.2
        let extra = c.largestDeflection(from: insideFrom, to: insideTo)
        let known = [start, end] + (extra.map { [$0.t] } ?? [])
        if c.artifact || c.noiseFloor(excluding: known) > Self.maxNoiseFloor { return .unreadable }
        guard c.deflection(at: start, tolerance: tol) >= Self.beatLevel,
              c.deflection(at: end, tolerance: tol) >= Self.beatLevel,
              c.strays(from: start - 0.4, to: end + 0.4, explainedBy: known).isEmpty
        else { return .unreadable }
        guard let x = extra else { return .refuted }
        // The first beat's T wave is inside the interval too; size it from the closing beat's T wave.
        let tWave = c.largestDeflection(from: end + 0.15, to: end + 0.5)?.size ?? 0
        if x.size >= max(Self.beatLevel, tWave + 0.15) { return .confirmed }
        return x.size <= max(Self.noBeatLevel, 1.3 * tWave + 0.05) ? .refuted : .unreadable
    }

    /// A beat the strap never reported inside an interval of ordinary length, from `start` to `end`
    /// (ECG clock): an extra beat squeezed between two normal ones with no pause after it, so the
    /// strap's interval barely changes (night of Dec 10–11, 23:18:33: a wide beat 562 ms after one
    /// beat and 608 ms before the next; the strap reported 1065, 1163, 1020 ms around it).
    /// Runs on every interval, so it's stricter than the doubled-interval check: the spike must be
    /// at least half an R wave and well above the T wave, steep, the biggest thing near it, and the
    /// trace must return to its level afterwards (movement swings fail those).
    /// Returns where the extra beat is (ECG clock) when confirmed.
    public func checkBeatBetween(start: Double, end: Double) -> (verdict: BeatVerdict, at: Double?) {
        let m = measureBetween(start: start, end: end)
        guard let x = m.candidate else { return (m.verdict, nil) }
        let ok = x.size >= max(Self.betweenBeatLevel, x.tWave + 0.25)
            && x.sharpness >= Self.betweenBeatSharpness && x.step <= Self.betweenBeatMaxStep && x.isLocalPeak
        return ok ? (.confirmed, x.t) : (.refuted, nil)
    }

    /// The biggest spike between two strap beats, measured for `checkBeatBetween`.
    struct BetweenBeat {
        var t: Double
        /// Times the R amplitude.
        var size: Double
        /// The closing beat's T wave, times the R amplitude (the first beat's T wave is inside too).
        var tWave: Double
        /// Steepest slope, relative to the less steep of the two strap beats.
        var sharpness: Double
        /// Unfiltered level after minus before (0.3–0.55 s each side), times the R amplitude:
        /// a beat comes back to where it started, a movement swing doesn't.
        var step: Double
        /// Nothing bigger within 0.15 s (it isn't the edge of a larger swing or beat).
        var isLocalPeak: Bool
    }

    func measureBetween(start: Double, end: Double) -> (verdict: BeatVerdict, candidate: BetweenBeat?) {
        guard end - start >= 0.7, let c = context(from: start - 0.6, to: end + 0.6) else { return (.noECG, nil) }
        let tol = Self.beatTolerance
        // Past the first beat's QRS, and short of the next beat's P wave (Dec 10 02:40:13: a wide
        // extra beat peaking 0.31 s before the next normal beat).
        let extra = c.largestDeflection(from: start + 0.25, to: end - 0.2)
        let known = [start, end] + (extra.map { [$0.t] } ?? [])
        if c.artifact || c.noiseFloor(excluding: known) > Self.maxNoiseFloor { return (.unreadable, nil) }
        guard c.deflection(at: start, tolerance: tol) >= Self.beatLevel,
              c.deflection(at: end, tolerance: tol) >= Self.beatLevel,
              c.strays(from: start - 0.4, to: end + 0.4, explainedBy: known).isEmpty
        else { return (.unreadable, nil) }
        guard let x = extra else { return (.refuted, nil) }
        let tWave = c.largestDeflection(from: end + 0.15, to: end + 0.5)?.size ?? 0
        let normalSlope = min(c.steepness(near: c.peak(near: start, tolerance: tol)),
                              c.steepness(near: c.peak(near: end, tolerance: tol)))
        let before = c.level(from: x.t - 0.55, to: x.t - 0.3) ?? 0
        let after = c.level(from: x.t + 0.3, to: x.t + 0.55) ?? 0
        let localPeak = (c.largestDeflection(from: x.t - 0.15, to: x.t + 0.15)?.size ?? 0) <= x.size
        return (.refuted, BetweenBeat(
            t: x.t, size: x.size, tWave: tWave,
            sharpness: normalSlope > 0 ? c.steepness(near: x.t) / normalSlope : 0,
            step: abs(after - before), isLocalPeak: localPeak))
    }

    // MARK: - Beats the strap missed (Pan–Tompkins)

    public enum MissedBeatSearch: Equatable, Sendable {
        /// The ECG doesn't reach the end of the span yet (it arrives in frames, the strap's beat later).
        case notYet
        /// Movement, noise or a gap: the ECG can't say.
        case unreadable
        /// Clean ECG. `beats` (possibly none) lie strictly inside; `start` and `end` are the bounding
        /// R peaks as the ECG places them. All on the ECG clock.
        case found(start: Double, beats: [Double], end: Double)
    }

    /// A QRS this strong (times the bounding beats' energy) counts. The strap-missed extra beats on
    /// Dec 6 and Dec 18 scored 0.35–1.0; T waves 0.004–0.04 in 99% of beats on four nights, P waves less.
    static let missedBeatEnergy = 0.15
    /// Down to this, it counts if it also stands well above the T wave: a small, wide, inverted extra
    /// beat rises slowly (Dec 12, 15:51:00: 0.08).
    static let missedBeatLowEnergy = 0.05
    /// Earliest a missed beat can follow the last one, and latest before the next (s).
    static let missedBeatMinCoupling = 0.3
    static let missedBeatMinBeforeNext = 0.25

    /// QRS complexes inside the strap interval from `start` to `end` (ECG clock) that the strap never
    /// reported: the Pan–Tompkins search-back between two known beats. The QRS energy (3-sample
    /// smoothing, five-point derivative, squared, integrated over 150 ms) picks out a QRS whether
    /// upright or inverted, narrow or wide; the threshold is 15% of the two bounding beats' energy, or
    /// 5% for a spike at least 0.15 R-heights taller than the closing beat's T wave. Each must also be
    /// at least `beatLevel` tall, and nothing else beat-sized may be unexplained.
    public func missedQRS(from start: Double, to end: Double) -> MissedBeatSearch {
        let a = start - 0.6, b = end + 0.6
        guard let last = times.last, last >= end - 5, let first = times.first, first <= a else { return .unreadable }
        guard let analysed = analysedUntil, analysed >= b else { return .notYet }
        guard let c = context(from: a, to: b), !c.artifact else { return .unreadable }
        let tol = Self.beatTolerance
        guard c.deflection(at: start, tolerance: tol) >= Self.beatLevel,
              c.deflection(at: end, tolerance: tol) >= Self.beatLevel else { return .unreadable }
        let r0 = c.peak(near: start, tolerance: tol), r1 = c.peak(near: end, tolerance: tol)

        // Pan–Tompkins energy over the span.
        let h = c.h
        var smooth = h
        for k in 1..<(h.count - 1) { smooth[k] = (h[k - 1] + h[k] + h[k + 1]) / 3 }
        var energy = [Double](repeating: 0, count: h.count)
        var window = 0.0
        let n = 20   // 150 ms at 130 Hz
        var squared = [Double](repeating: 0, count: h.count)
        for k in 4..<h.count {
            let d = (2 * smooth[k] + smooth[k - 1] - smooth[k - 3] - 2 * smooth[k - 4]) / 8
            squared[k] = d * d
        }
        for k in 0..<h.count {
            window += squared[k]
            if k >= n { window -= squared[k - n] }
            energy[k] = window / Double(n)
        }
        func peakEnergy(after r: Double) -> Double {
            c.t.indices.filter { c.t[$0] >= r - 0.02 && c.t[$0] <= r + 0.2 }.map { energy[$0] }.max() ?? 0
        }
        let ref = min(peakEnergy(after: r0), peakEnergy(after: r1))
        guard ref > 0 else { return .unreadable }
        let tWave = c.largestDeflection(from: r1 + 0.15, to: r1 + 0.5)?.size ?? 0

        // Energy peaks (the highest within 0.2 s) strong enough, each traced back to its R peak.
        var candidates: [(t: Double, energy: Double)] = []
        for k in c.t.indices where energy[k] >= Self.missedBeatLowEnergy * ref {
            let near = c.t.indices.filter { abs(c.t[$0] - c.t[k]) <= 0.2 }
            guard near.allSatisfy({ energy[$0] <= energy[k] }) else { continue }
            let back = c.t.indices.filter { c.t[$0] >= c.t[k] - 0.17 && c.t[$0] <= c.t[k] }
            guard let r = back.max(by: { c.v[$0] < c.v[$1] }) else { continue }
            let rt = c.t[r]
            guard rt >= r0 + Self.missedBeatMinCoupling, rt <= r1 - Self.missedBeatMinBeforeNext,
                  c.v[r] >= Self.beatLevel, candidates.last.map({ rt - $0.t > 0.25 }) ?? true else { continue }
            guard energy[k] >= Self.missedBeatEnergy * ref || c.v[r] >= tWave + 0.15 else { continue }
            candidates.append((rt, energy[k]))
        }
        // A weak one close to a strong beat is that beat's onset or a P wave, not a beat of its own
        // (Dec 12, 21:49:07: a notch 0.37 s before a big inverted extra beat).
        let strong = [r0, r1] + candidates.filter { $0.energy >= Self.missedBeatEnergy * ref }.map(\.t)
        let beats = candidates.filter { cand in
            cand.energy >= Self.missedBeatEnergy * ref || strong.allSatisfy { abs($0 - cand.t) >= 0.6 }
        }.map(\.t)
        let known = [r0, r1] + beats
        if c.noiseFloor(excluding: known) > Self.maxNoiseFloor { return .unreadable }
        guard c.strays(from: start - 0.4, to: end + 0.4, explainedBy: known).isEmpty else { return .unreadable }
        return .found(start: r0, beats: beats, end: r1)
    }

    // MARK: - Beat shape

    public enum Shape: Sendable, Equatable { case normal, different, unknown }

    /// Compares the beat at `x` with the beats at `normals` (all on the ECG clock): the same shape
    /// and size as their median, clearly different, or can't tell.
    public func shape(at x: Double, comparedWith normals: [Double]) -> Shape {
        guard let m = shapeMetrics(at: x, comparedWith: normals) else { return .unknown }
        if m.correlation >= Self.sameShapeCorrelation, Self.sameSize.contains(m.size) { return .normal }
        if m.correlation < Self.differentShapeCorrelation || m.size < 0.85 || m.size > 1.35 { return .different }
        return .unknown
    }

    /// Correlation with the normal beats' median shape, and size relative to it (peak to trough).
    func shapeMetrics(at x: Double, comparedWith normals: [Double]) -> (correlation: Double, size: Double)? {
        let segments = normals.compactMap(segment(at:))
        guard segments.count >= 3, let beat = segment(at: x) else { return nil }
        let template = (0..<beat.count).map { k in Stats.median(segments.map { $0[k] }) }
        func span(_ v: [Double]) -> Double { (v.max() ?? 0) - (v.min() ?? 0) }
        guard span(template) > 0 else { return nil }
        return (Stats.correlation(beat, template), span(beat) / span(template))
    }

    /// Dec 10: the odd early beats scored correlation ≤ 0.91 and size ≤ 0.82 against the normal
    /// beats; the normal-looking beats after them ≥ 0.96 and 0.97–1.14.
    static let sameShapeCorrelation = 0.95
    static let sameSize = 0.88...1.25
    static let differentShapeCorrelation = 0.93

    /// The filtered ECG around a beat, lined up on its largest deflection (−80 to +120 ms).
    private func segment(at x: Double) -> [Double]? {
        let i = lowerBound(x - Self.beatTolerance), j = min(hp.count, lowerBound(x + Self.beatTolerance))
        guard j > i else { return nil }
        var peak = i
        for k in i..<j where abs(hp[k]) > abs(hp[peak]) { peak = k }
        let a = peak - 10, b = peak + 16
        guard a >= 0, b <= hp.count else { return nil }
        return Array(hp[a..<b])
    }

    // MARK: - Signal around a check

    /// The filtered ECG over a span, scaled by the typical R amplitude.
    struct Context {
        var t: [Double]
        /// |filtered ECG| / R amplitude.
        var v: [Double]
        /// Filtered ECG / R amplitude, with its sign.
        var h: [Double] = []
        /// Unfiltered ECG / R amplitude (shows slow baseline shifts the filter removes).
        var raw: [Double] = []
        var amp: Double
        var artifact: Bool

        /// The steepest sample-to-sample change within `w` seconds of `x`: a QRS rises and falls fast,
        /// a movement swing slowly.
        func steepness(near x: Double, within w: Double = 0.06) -> Double {
            var m = 0.0
            for k in t.indices.dropFirst() where abs(t[k] - x) <= w { m = max(m, abs(h[k] - h[k - 1])) }
            return m
        }

        /// Median unfiltered level from `a` to `b`.
        func level(from a: Double, to b: Double) -> Double? {
            let vals = t.indices.filter { t[$0] >= a && t[$0] <= b }.map { raw[$0] }
            return vals.isEmpty ? nil : Stats.median(vals)
        }

        /// Where the biggest deflection within `tolerance` of `x` is, to a fraction of a sample.
        func peak(near x: Double, tolerance: Double) -> Double {
            guard let k = peakIndex(near: x, tolerance: tolerance) else { return x }
            return ECGWindow.refine(k, t: t, v: v)
        }

        func peakIndex(near x: Double, tolerance: Double) -> Int? {
            var best: Int?
            for k in t.indices where abs(t[k] - x) <= tolerance && v[k] > (best.map { v[$0] } ?? -1) { best = k }
            return best
        }

        func deflection(at x: Double, tolerance: Double) -> Double {
            var m = 0.0
            for k in t.indices where abs(t[k] - x) <= tolerance { m = max(m, v[k]) }
            return m
        }

        func largestDeflection(from a: Double, to b: Double) -> (t: Double, size: Double)? {
            var best: (t: Double, size: Double)?
            for k in t.indices where t[k] >= a && t[k] <= b && v[k] > (best?.size ?? -1) { best = (t[k], v[k]) }
            return best
        }

        /// Beat-sized deflections more than 0.2 s from every explained beat.
        func strays(from a: Double, to b: Double, explainedBy beats: [Double]) -> [Double] {
            var out: [Double] = []
            for k in t.indices where t[k] >= a && t[k] <= b && v[k] >= ECGWindow.strayLevel {
                guard beats.allSatisfy({ abs($0 - t[k]) > 0.2 }) else { continue }
                if let last = out.last, t[k] - last < 0.2 { continue }
                out.append(t[k])
            }
            return out
        }

        /// Median |ECG| away from beats: near zero on a clean trace, raised by muscle and movement noise.
        func noiseFloor(from a: Double = -.infinity, to b: Double = .infinity, excluding beats: [Double]) -> Double {
            let quiet = t.indices.filter { k in
                t[k] >= a && t[k] <= b && beats.allSatisfy { abs($0 - t[k]) > 0.2 }
            }.map { v[$0] }
            return quiet.count >= 20 ? Stats.median(quiet) : 1
        }
    }

    /// Nil when the ECG doesn't cover the span without gaps, or has no amplitude reference yet.
    func context(from a: Double, to b: Double) -> Context? {
        guard let first = times.first, first <= a, let end = analysedUntil, end >= b,
              let amp = rAmplitude(before: a, seconds: 60) ?? rAmplitude(before: b, seconds: 60) else { return nil }
        let i = lowerBound(a), j = lowerBound(b.nextUp)
        guard j - i >= 20 else { return nil }
        for k in (i + 1)..<j where times[k] - times[k - 1] > 0.3 { return nil }
        let limit = max(4000, 3.5 * amp)
        var v: [Double] = [], h: [Double] = [], raw: [Double] = []
        v.reserveCapacity(j - i)
        h.reserveCapacity(j - i)
        raw.reserveCapacity(j - i)
        var artifact = false
        for k in i..<j {
            if abs(hp[k]) > limit { artifact = true }
            v.append(abs(hp[k]) / amp)
            h.append(hp[k] / amp)
            raw.append(microvolts[k] / amp)
        }
        return Context(t: Array(times[i..<j]), v: v, h: h, raw: raw, amp: amp, artifact: artifact)
    }

    /// A peak's time to a fraction of a sample: the top of the parabola through it and its two
    /// neighbours (at 130 Hz the samples are 7.7 ms apart).
    static func refine(_ k: Int, t: [Double], v: [Double]) -> Double {
        guard k > 0, k + 1 < v.count else { return t[k] }
        let (a, b, c) = (v[k - 1], v[k], v[k + 1])
        let denom = a - 2 * b + c
        guard denom < 0 else { return t[k] }
        let shift = max(-0.5, min(0.5, 0.5 * (a - c) / denom))
        return t[k] + shift * (shift >= 0 ? t[k + 1] - t[k] : t[k] - t[k - 1])
    }

    // MARK: - P waves

    /// The stretch 120–300 ms before the R peak near `r` (ECG clock), smoothed over 3 samples and with
    /// its mean taken out, at shifts of −2 to +2 samples (±15 ms); and the R amplitude (µV) it's scaled
    /// by. Nil when the ECG doesn't cover it cleanly.
    func preBeatSegments(near r: Double) -> (segments: [[Double]], amplitude: Double)? {
        guard let c = context(from: r - 0.5, to: r + 0.2), !c.artifact,
              let k = c.peakIndex(near: r, tolerance: Self.beatTolerance),
              c.v[k] >= Self.beatLevel,
              c.noiseFloor(from: r - 0.5, to: r - 0.05, excluding: [c.t[k]]) <= Self.maxNoiseFloor else { return nil }
        let first = 39, last = 16, lag = 2   // 300 and 120 ms at 130 Hz
        guard k - first - lag - 1 >= 0, k - last + lag + 1 < c.h.count else { return nil }
        func smooth(_ i: Int) -> Double { (c.h[i - 1] + c.h[i] + c.h[i + 1]) / 3 }
        let segments: [[Double]] = (-lag...lag).map { shift in
            let s = ((k - first + shift)...(k - last + shift)).map(smooth)
            let m = s.reduce(0, +) / Double(s.count)
            return s.map { $0 - m }
        }
        return (segments, c.amp)
    }

    // MARK: - R-peaks and artifact

    struct Analysis {
        var peaks: [Double]
        var artifact: [Double]
        var largestSampleGap: Double
    }

    /// R-peaks and artifact samples between `a` and `b`, judged against a typical R amplitude.
    func analyse(from a: Double, to b: Double, rAmplitude amp: Double) -> Analysis? {
        let i = lowerBound(a), j = min(hp.count, lowerBound(b.nextUp))
        guard j - i >= 20 else { return nil }
        let artifactLimit = max(4000, 3.5 * amp)
        let threshold = max(250, 0.45 * amp)
        var gap = 0.0
        var artifact: [Double] = []
        for k in i..<j {
            if k > i { gap = max(gap, times[k] - times[k - 1]) }
            if abs(hp[k]) > artifactLimit { artifact.append(times[k]) }
        }
        var peaks: [Double] = []
        var lastPeak = -Double.infinity
        var ai = 0
        for k in (i + 1)..<(j - 1) {
            let v = hp[k]
            guard v > threshold, v <= artifactLimit, v >= hp[k - 1], v >= hp[k + 1],
                  times[k] - lastPeak > 0.25 else { continue }
            // Skip anything within 0.3 s of artifact.
            while ai < artifact.count, artifact[ai] < times[k] - 0.3 { ai += 1 }
            if ai < artifact.count, artifact[ai] <= times[k] + 0.3 { continue }
            peaks.append(Self.refine(k, t: times, v: hp))
            lastPeak = times[k]
        }
        return Analysis(peaks: peaks, artifact: artifact, largestSampleGap: gap)
    }

    /// Typical R amplitude: median of the per-second maxima of the filtered ECG.
    /// Movement artifact is a minority of a minute, so it barely moves this.
    func rAmplitude(before t: Double, seconds: Double) -> Double? {
        let i = lowerBound(t - seconds), j = min(hp.count, lowerBound(t.nextUp))
        guard j - i >= 130 else { return nil }
        var maxima: [Double] = []
        var second = Int(times[i].rounded(.down))
        var m = -Double.infinity
        for k in i..<j {
            let s = Int(times[k].rounded(.down))
            if s != second {
                maxima.append(m)
                second = s
                m = -.infinity
            }
            m = max(m, hp[k])
        }
        maxima.append(m)
        let med = Stats.median(maxima)
        return med > 0 ? med : nil
    }

    private func lowerBound(_ t: Double) -> Int {
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// Reads an ECG CSV with `t_utc_ms` and `uv` columns (Sentinel's ecg/*.csv and inner tape's).
public enum ECGImport {
    public static func parse(_ text: String) -> (times: [Double], microvolts: [Int32]) {
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard let headerLine = lines.next() else { return ([], []) }
        let header = headerLine.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let ti = header.firstIndex(of: "t_utc_ms"), let vi = header.firstIndex(of: "uv") else { return ([], []) }
        var t: [Double] = [], v: [Int32] = []
        while let line = lines.next() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count > max(ti, vi), let ms = Double(cols[ti]), let uv = Double(cols[vi]) else { continue }
            t.append(ms / 1000)
            v.append(Int32(uv.rounded()))
        }
        return (t, v)
    }

    /// True if the CSV header looks like ECG rather than R-R.
    public static func looksLikeECG(_ text: Substring) -> Bool {
        let header = text.prefix { !$0.isNewline }
        return header.contains("uv") && !header.contains("rr_ms")
    }
}

extension RhythmDetector {
    /// Feeds R-R beats, ECG and accelerometer through the detector in time order, as they would have arrived live.
    public mutating func replay(beats: [RRInterval], ecgTimes: [Double] = [], ecgMicrovolts: [Int32] = [],
                                accTimes: [Double] = [], accSamples: [PolarPMD.ACCSample] = [],
                                chunk: Int = 73) -> [DetectorEvent] {
        var out: [DetectorEvent] = []
        var e = 0, a = 0
        for b in beats {
            // ECG up to this beat (plus the usual ~0.5 s of BLE batching) is on hand when it's processed.
            while e < ecgTimes.count, ecgTimes[e] <= b.t + 0.5 {
                let end = min(ecgTimes.count, e + chunk)
                out += processECG(times: Array(ecgTimes[e..<end]), microvolts: Array(ecgMicrovolts[e..<end]))
                e = end
            }
            // So is the accelerometer, which arrives in frames of about a second.
            if a < accTimes.count, accTimes[a] <= b.t {
                var end = a
                while end < accTimes.count, accTimes[end] <= b.t { end += 1 }
                out += processACC(times: Array(accTimes[a..<end]), samples: Array(accSamples[a..<end]))
                a = end
            }
            out += process(b)
        }
        while e < ecgTimes.count {
            let end = min(ecgTimes.count, e + chunk)
            out += processECG(times: Array(ecgTimes[e..<end]), microvolts: Array(ecgMicrovolts[e..<end]))
            e = end
        }
        if let last = beats.last?.t { out += tick(now: max(last, ecgTimes.last ?? last) + 30) }
        out += flushHeldLogs()
        return out
    }
}
