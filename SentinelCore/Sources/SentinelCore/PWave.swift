import Foundation

/// Whether a beat had a P wave, by the ECG.
public enum PWave: String, Sendable {
    case present
    case absent
    /// No clean ECG, no template yet, or the previous beat's T wave reaches into the window.
    case unknown
}

/// Checks each beat for a P wave against a template: the average of the last 20 beats in steady
/// rhythm outside AFib, taken 120–300 ms before the R peak. A beat has one when it correlates with the
/// template at 0.6 or more (best of ±15 ms shifts) and is at least half its size. On Dec 13–20, sinus
/// stretches scored 96–100%, AFib 13–15% (of the beats it could judge). This user's P wave peaks 220–250
/// ms before the R peak, so above about 95 bpm the previous T wave overlaps it and the answer is unknown.
struct PWaveTracker: Sendable {
    static let bankSize = 20
    static let warmup = 8
    static let minCorrelation = 0.6
    static let sizes = 0.5...3.0
    /// A template flatter than this (times the R amplitude) shows no P wave to judge by.
    static let minTemplateSpan = 0.015

    private var bank: [[Double]] = []
    private(set) var template: [Double]?
    /// The template's height in µV (for finding the strap position with the biggest P wave).
    private(set) var templateMicrovolts: Double?
    /// Each beat's result for the last two hours.
    private var results: [(t: Double, p: PWave)] = []
    /// The pre-beat stretches of the last few minutes' beats the ECG could judge.
    private var recentSegments: [(t: Double, segments: [[Double]])] = []
    /// An average of a stretch's own beats flatter than this has no P wave in it: AFib averaged
    /// 0.004–0.015 (random fibrillation cancels out), sinus after a conversion 0.049–0.063.
    static let minConsistentSpan = 0.025

    func check(_ segments: [[Double]]) -> PWave {
        guard let tmpl = template else { return .unknown }
        let tt = tmpl.reduce(0) { $0 + $1 * $1 }
        guard tt > 0 else { return .unknown }
        var best = (r: -1.0, size: 0.0)
        for s in segments where s.count == tmpl.count {
            let st = zip(s, tmpl).reduce(0) { $0 + $1.0 * $1.1 }
            let ss = s.reduce(0) { $0 + $1 * $1 }
            guard ss > 0 else { continue }
            let r = st / (ss * tt).squareRoot()
            if r > best.r { best = (r, st / tt) }
        }
        return best.r >= Self.minCorrelation && Self.sizes.contains(best.size) ? .present : .absent
    }

    /// The last 20 beats in steady rhythm outside AFib, whatever their result.
    private var steady: [(segments: [[Double]], p: PWave)] = []

    /// A beat in steady rhythm outside AFib. One with a P wave (or any, while there's no template yet)
    /// joins the template. When 15 of the last 20 don't match it but share a clear P wave among
    /// themselves, the wearer has moved and the P wave changed shape: they become the template (Dec 18,
    /// 02:26:50: a roll further onto the side, 35 s of beats read as without one).
    mutating func steadyBeat(_ segments: [[Double]], p: PWave, amplitude: Double) {
        let mid = segments.count / 2
        if p != .absent { learn(segments[mid], amplitude: amplitude) }
        steady.append((segments, p))
        if steady.count > Self.bankSize { steady.removeFirst(steady.count - Self.bankSize) }
        guard steady.count == Self.bankSize, steady.filter({ $0.p == .absent }).count >= 15 else { return }
        let centre = steady.map { $0.segments[mid] }
        let n = Double(centre.count)
        let avg = (0..<centre[0].count).map { k in centre.reduce(0) { $0 + $1[k] } / n }
        guard (avg.max() ?? 0) - (avg.min() ?? 0) >= Self.minConsistentSpan else { return }
        var probe = self
        probe.template = avg
        guard steady.filter({ probe.check($0.segments) == .present }).count >= 14 else { return }
        bank = []
        for s in centre { learn(s, amplitude: amplitude) }
        steady = []
    }

    mutating func learn(_ segment: [Double], amplitude: Double) {
        bank.append(segment)
        if bank.count > Self.bankSize { bank.removeFirst(bank.count - Self.bankSize) }
        guard bank.count >= Self.warmup else { return }
        let n = Double(bank.count)
        let avg = (0..<segment.count).map { k in bank.reduce(0) { $0 + $1[k] } / n }
        let span = (avg.max() ?? 0) - (avg.min() ?? 0)
        template = span >= Self.minTemplateSpan ? avg : nil
        templateMicrovolts = span * amplitude
    }

    mutating func record(t: Double, _ p: PWave, segments: [[Double]]? = nil) {
        results.append((t, p))
        if let first = results.first, t - first.t > 9000 { results.removeAll { $0.t < t - 7200 } }
        if let segments { recentSegments.append((t, segments)) }
        if let first = recentSegments.first, t - first.t > 300 { recentSegments.removeAll { $0.t < t - 240 } }
    }

    /// Share of the beats from `a` to `b` whose P wave matches the average of those same beats, and
    /// how many were judged. Unlike the template, this needs nothing from before: after hours of AFib
    /// the template is from the evening and the wearer may lie differently (Dec 13, 10:12 am: 70% by the
    /// template, 100% this way). Nil under 10 beats.
    func consistentShare(from a: Double, to b: Double) -> (share: Double, judged: Int)? {
        let beats = recentSegments.filter { $0.t >= a && $0.t <= b }
        guard beats.count >= 10, let mid = beats.first?.segments.count, mid > 0 else { return nil }
        let centre = beats.map { $0.segments[mid / 2] }
        let n = Double(centre.count)
        let avg = (0..<centre[0].count).map { k in centre.reduce(0) { $0 + $1[k] } / n }
        guard (avg.max() ?? 0) - (avg.min() ?? 0) >= Self.minConsistentSpan else { return (0, beats.count) }
        var probe = self
        probe.template = avg
        let matching = beats.filter { probe.check($0.segments) == .present }.count
        return (Double(matching) / n, beats.count)
    }

    func summary(from a: Double, to b: Double) -> (present: Int, absent: Int, unknown: Int) {
        var out = (present: 0, absent: 0, unknown: 0)
        for r in results where r.t >= a && r.t <= b {
            switch r.p {
            case .present: out.present += 1
            case .absent: out.absent += 1
            case .unknown: out.unknown += 1
            }
        }
        return out
    }
}
