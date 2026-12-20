import Foundation

/// One minute's vagal measures, from clean beats only: extra beats, the interval after each, noise and
/// AFib are left out, and gaps aren't filled.
public struct VagalMinute: Sendable, Hashable, Codable {
    /// RMSSD over the 60 s ending at the minute (ms): the live measure of the vagal brake.
    public var rmssdMs: Double
    /// High-frequency (0.15–0.40 Hz, breathing-linked) power over the last 5 minutes (ms²), nil with
    /// too little clean data.
    public var hfMs2: Double?
    public var meanBpm: Double
    /// The median of the last 30 minutes' RMSSD (nil until there are 10).
    public var baselineRmssdMs: Double?
    /// Successive differences behind `rmssdMs`.
    public var pairs: Int

    public init(rmssdMs: Double, hfMs2: Double?, meanBpm: Double, baselineRmssdMs: Double?, pairs: Int) {
        self.rmssdMs = rmssdMs
        self.hfMs2 = hfMs2
        self.meanBpm = meanBpm
        self.baselineRmssdMs = baselineRmssdMs
        self.pairs = pairs
    }
}

extension Stats {
    /// Successive differences (ms) between clean intervals that follow each other directly. An interval
    /// follows the one before when it starts where that one ended (within 50 ms); a left-out beat breaks
    /// the chain rather than being bridged.
    public static func adjacentDifferences(_ beats: [(t: Double, ms: Double)]) -> [Double] {
        var out: [Double] = []
        for (a, b) in zip(beats, beats.dropFirst()) where abs((b.t - b.ms / 1000) - a.t) < 0.05 {
            out.append(b.ms - a.ms)
        }
        return out
    }

    /// RMSSD from successive differences.
    public static func rmssd(differences d: [Double]) -> Double? {
        d.isEmpty ? nil : (d.reduce(0) { $0 + $1 * $1 } / Double(d.count)).squareRoot()
    }

    /// Power (ms²) of unevenly spaced interval values in a frequency band, from a Lomb–Scargle
    /// periodogram of the linearly detrended series (no resampling, so gaps stay gaps). Scaled so the
    /// spectrum integrates to the variance: a sine of amplitude A ms gives A²/2.
    public static func bandPower(times: [Double], values: [Double], band: ClosedRange<Double> = 0.15...0.40) -> Double? {
        let n = times.count
        guard n >= 16, let t0 = times.first, let t1 = times.last, t1 > t0 else { return nil }
        let span = t1 - t0
        // A peak is about 1/span wide: sample it several times so the sum doesn't step over it.
        let step = min(0.005, 1 / (4 * span))
        // Linear detrend.
        let mt = times.reduce(0, +) / Double(n), mv = values.reduce(0, +) / Double(n)
        var sxy = 0.0, sxx = 0.0
        for (t, v) in zip(times, values) { sxy += (t - mt) * (v - mv); sxx += (t - mt) * (t - mt) }
        let slope = sxx > 0 ? sxy / sxx : 0
        let x = zip(times, values).map { $1 - mv - slope * ($0 - mt) }
        // Each beat's cos and sin of ω·t, stepped from one frequency to the next by rotation (no trig in
        // the loop).
        let w0 = 2 * Double.pi * band.lowerBound, dw = 2 * Double.pi * step
        var c = times.map { cos(w0 * $0) }, sn = times.map { sin(w0 * $0) }
        let dc = times.map { cos(dw * $0) }, ds = times.map { sin(dw * $0) }
        var total = 0.0
        var f = band.lowerBound
        while f <= band.upperBound + 1e-9 {
            // τ makes the sine and cosine terms independent: tan 2ωτ = Σ sin 2ωt / Σ cos 2ωt.
            var s2 = 0.0, c2 = 0.0
            for i in 0..<n {
                s2 += 2 * sn[i] * c[i]
                c2 += c[i] * c[i] - sn[i] * sn[i]
            }
            let half = atan2(s2, c2) / 2
            let ct = cos(half), st = sin(half)
            var xc = 0.0, xs = 0.0, cc = 0.0, ss = 0.0
            for i in 0..<n {
                // cos and sin of ω(t − τ).
                let a = c[i] * ct + sn[i] * st, b = sn[i] * ct - c[i] * st
                xc += x[i] * a; xs += x[i] * b; cc += a * a; ss += b * b
            }
            let p = 0.5 * ((cc > 0 ? xc * xc / cc : 0) + (ss > 0 ? xs * xs / ss : 0))
            // One-sided spectrum: 2·span/n per unit of periodogram, so a sine's peak integrates to A²/2.
            total += p * 2 * span / Double(n) * step
            for i in 0..<n {
                let nc = c[i] * dc[i] - sn[i] * ds[i]
                sn[i] = sn[i] * dc[i] + c[i] * ds[i]
                c[i] = nc
            }
            f += step
        }
        return total
    }
}
