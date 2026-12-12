import Foundation

/// Deterministic pseudo-random generator for reproducible test streams.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Builds synthetic R-R streams: sinus with breathing variation, PACs with a pause,
/// hidden (doubled) beats, trigeminy, and AF-like random intervals.
public struct SyntheticRR: Sendable {
    public private(set) var samples: [RRInterval] = []
    public private(set) var t: Double
    private var rng: SplitMix64
    private var phase = 0.0

    /// Respiratory sinus arrhythmia: fraction of the interval, and breath length in seconds.
    public var breathingAmplitude = 0.03
    public var breathingPeriod = 5.0
    /// Beat-to-beat jitter as a fraction of the interval.
    public var jitter = 0.006

    /// `start` is a Unix time; the default is 2026-12-06 22:00 Pacific, inside the default quiet window.
    public init(start: Double = 1_796_623_200, seed: UInt64 = 42) {
        t = start
        rng = SplitMix64(seed: seed)
    }

    public mutating func beat(_ ms: Double) {
        t += ms / 1000
        samples.append(RRInterval(t: t, ms: ms))
    }

    private mutating func sinusInterval(bpm: Double) -> Double {
        let base = 60_000 / bpm
        phase += base / 1000 / breathingPeriod * 2 * .pi
        let breath = 1 + breathingAmplitude * sin(phase)
        let noise = 1 + Double.random(in: -jitter...jitter, using: &rng)
        return base * breath * noise
    }

    public mutating func sinus(bpm: Double, seconds: Double) {
        let end = t + seconds
        while t < end { beat(sinusInterval(bpm: bpm)) }
    }

    public mutating func sinusBeats(bpm: Double, count: Int) {
        for _ in 0..<count { beat(sinusInterval(bpm: bpm)) }
    }

    /// A premature atrial beat at `coupling` of the sinus interval, then a non-compensatory pause.
    public mutating func pac(bpm: Double, coupling: Double = 0.5, pause: Double = 1.35) {
        let base = 60_000 / bpm
        beat(base * coupling)
        beat(base * pause)
    }

    /// Two premature beats in a row, then a pause.
    public mutating func couplet(bpm: Double, coupling: Double = 0.55) {
        let base = 60_000 / bpm
        beat(base * coupling)
        beat(base * (coupling + 0.05))
        beat(base * 1.35)
    }

    /// An extra beat the strap missed: one interval twice the sinus length.
    public mutating func hiddenBeat(bpm: Double) {
        beat(2 * 60_000 / bpm)
    }

    /// Every third beat premature: [short, long, normal] repeated.
    public mutating func trigeminy(bpm: Double, seconds: Double, coupling: Double = 0.6) {
        let end = t + seconds
        let base = 60_000 / bpm
        while t < end {
            beat(base * coupling)
            beat(base * 1.3)
            beat(sinusInterval(bpm: bpm))
        }
    }

    /// AF-like: independent intervals spread ±`spread` around the mean (CV ≈ spread/√3).
    public mutating func afib(meanBpm: Double, seconds: Double, spread: Double = 0.4) {
        let end = t + seconds
        let mean = 60_000 / meanBpm
        while t < end { beat(mean * (1 + Double.random(in: -spread...spread, using: &rng))) }
    }

    /// No data for a while (strap disconnected).
    public mutating func gap(seconds: Double) { t += seconds }
}
