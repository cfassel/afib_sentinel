import Foundation

/// Every detection threshold, alarm rule and timing. All values are user-tunable.
/// Defaults were checked against the Dec 6, 7 and 9 recordings.
public struct DetectorConfig: Codable, Sendable, Equatable {
    // MARK: Cleaning
    /// Intervals shorter than this are artifacts and are dropped.
    public var minValidRRMs: Double = 300
    /// Intervals longer than this break the beat sequence (logged as a pause).
    public var maxValidRRMs: Double = 3000
    /// A timestamp jump this much longer than the interval itself means data was lost.
    public var maxGapSeconds: Double = 2.5

    // MARK: Baseline
    /// Rolling median of this many accepted normal intervals.
    public var baselineBeats: Int = 20
    /// Normal beats needed before classification starts.
    public var baselineWarmupBeats: Int = 10
    /// A beat within this fraction of baseline counts as normal.
    public var normalTolerance: Double = 0.20
    /// After this many steady rejected beats, the baseline is reseeded (sustained rate change).
    public var rateChangeReseedBeats: Int = 12

    // MARK: Premature beats
    /// A premature beat is at least this much shorter than baseline (15–30% is sensible, default 20%).
    public var prematurity: Double = 0.20
    /// Milder prematurity that still counts when followed by a clear compensatory pause.
    public var compensatoryPrematurity: Double = 0.10
    /// Length of that pause relative to baseline.
    public var compensatoryPauseRatio: Double = 1.15
    /// Consecutive short beats longer than this are treated as a rate change, not a run.
    public var maxRunBeats: Int = 8

    // MARK: Hidden extra beats (doubled interval, probable PVC)
    public var hiddenBeatMinRatio: Double = 1.75
    public var hiddenBeatMaxRatio: Double = 2.3

    /// A 30 s window is noise when at least this share of intervals are artifacts or shorter than `noiseShortRRMs`...
    public var noiseFraction: Double = 0.10
    public var noiseShortRRMs: Double = 350
    /// ...and at least this share are artifacts (under `minValidRRMs`). Fast AFib has plenty of 300–350 ms
    /// beats but no impossible ones: at about 150 bpm on Dec 16 the rule without this called it noise for
    /// minutes at a time (and every other such stretch, Dec 7–19, was AFib too), while loose-strap noise
    /// on Dec 7 and 9 had 15–18% of intervals under 300 ms.
    public var noiseArtifactFraction: Double = 0.05

    /// Report a pause when no beat of any kind occurred for this long.
    public var pauseMs: Double = 2000
    /// No pauses are reported for this long after connecting or after a data gap: the strap's first
    /// R-R values then can span beats it never reported.
    public var pauseSettleSeconds: Double = 60

    // MARK: Alarm rules
    public var earlyWarningEnabled = true
    /// Early warning: this many PACs (PVCs excluded)...
    public var earlyWarningCount = 3
    /// ...within this many seconds.
    public var earlyWarningWindowSeconds: Double = 600
    /// An early beat coming sooner than this share of the interval before it counts `veryEarlyWeight`
    /// times towards the early warning and burst: 48% of the early beats in the 15 minutes before an
    /// onset (Dec 6–20) came under 55%, against 22% of the rest.
    public var veryEarlyCouplingPercent: Double = 55
    public var veryEarlyWeight: Double = 1.5
    /// An early beat the ECG couldn't check is movement, not a beat, when the next one lands on schedule:
    /// the early interval and the next together within this share of two normal intervals (the same 5%
    /// the squeezed-in check allows). Couplets and runs disturb the rhythm by definition and always count.
    public var unconfirmedOnScheduleTolerance: Double = 0.05

    public var burstEnabled = true
    /// Burst: this many premature beats...
    public var burstCount = 4
    /// ...within this many seconds,
    public var burstWindowSeconds: Double = 60
    /// or an irregular run at least this long...
    public var irregularRunSeconds: Double = 5
    /// ...made of at least this many irregular beat-to-beat changes.
    public var irregularRunMinBeats = 6

    public var denseBurstEnabled = true
    /// Dense extra-beat burst: this many extra beats of any kind (PACs, PVCs, hidden beats)...
    public var denseBurstCount = 8
    /// ...within this many seconds.
    public var denseBurstWindowSeconds: Double = 300

    public var afibOnsetAlarmEnabled = true

    // No cooldown: asleep, every trigger sounds the alarm unless you're already up and walking
    // (RhythmDetector.raise). A 10-minute cooldown held the alarm at 2:40 am on Dec 18 as AFib began.

    /// Alarms (other than AFib onset and lost signal) only sound inside this window.
    public var quietWindow = DailyWindow(startMinute: 22 * 60, endMinute: 8 * 60)

    /// Alarm when no data arrives for this long...
    public var signalLossSeconds: Double = 180
    /// ...or, asleep and once beats have come, this long (a dead strap shouldn't fail silently; asleep
    /// gaps of a minute or more never happened on Dec 10–20).
    public var signalLossSecondsAsleep: Double = 60

    // MARK: Position (asleep, with a bedtime calibration)
    // Rolling onto the right side or lying flat came before onsets on Nov 24, Dec 8 and Dec 15.
    public var rightSideAlarmEnabled = true
    /// On the right side this long sounds the position alarm...
    public var rightSideSeconds: Double = 15
    public var flatAlarmEnabled = true
    /// ...and so does lying flat (lower than halfway between the calibrated flat and propped angles) this long.
    public var flatSeconds: Double = 60

    // MARK: Possible AFib
    // Every measure is relative to the rate: at 150 bpm AFib's intervals shrink, and fixed thresholds
    // (RMSSD over 100 ms) called it regular (Dec 16, 10:14 pm).
    /// Beat-to-beat change larger than this fraction of the local interval counts as irregular.
    public var irregularDiffFraction: Double = 0.10
    public var afibWindowSeconds: Double = 30
    public var afibMinBeats = 15
    /// Standard deviation over the mean interval.
    public var afibCV: Double = 0.12
    /// RMSSD over the mean interval (0.10 is 100 ms at 60 bpm, 40 ms at 150).
    public var afibRMSSDFraction: Double = 0.10
    /// Share of irregular beat-to-beat changes in the window (keeps single extra beats out). Fast AFib
    /// dips to 0.41 (Dec 16 and 19, 140–150 bpm); entropy (`afibCOSEnMin`) keeps extra beats out below 0.5.
    public var afibIrregularFraction: Double = 0.4
    /// Entropy of the intervals, COSEn (`Stats.cosen`), above this. AFib on Dec 6–19 scored above it in
    /// almost every 30 s window; sinus, extra beats included, scored −1.7 to −2.5. An episode ends only once
    /// the rhythm is back below it.
    public var afibCOSEnMin: Double = -1.3
    /// Above this share of intervals repeating a 2–4 beat pattern, it's bigeminy/trigeminy, not AF.
    public var afibMaxPatternFraction: Double = 0.6
    /// The window must stay irregular this long to confirm.
    public var afibSustainSeconds: Double = 30
    /// Regular beats in a row that separate one irregular stretch from the next (onset back-dating).
    public var onsetRegularStreak = 8

    // MARK: Conversion
    /// When the ECG can judge at least half the beats of that regular stretch, at least this share
    /// must show a P wave (sinus 96–100% on Dec 13–20, AFib 13–15%).
    public var conversionPWaveFraction: Double = 0.7
    /// Rhythm must hold regular this long to end an episode (noise restarts it).
    public var conversionHoldSeconds: Double = 60
    /// Allowed share of irregular changes during that hold (isolated extra beats).
    public var conversionMaxIrregularFraction: Double = 0.2
    /// An irregular change resets the hold if the last 30 s are still this irregular.
    public var conversionResetIrregularFraction: Double = 0.25
    public var longEpisodeNoticeSeconds: Double = 12 * 3600
    /// The conversion cue: in AFib, the rate this much above 15–40 minutes earlier and the spread of
    /// intervals (ms) at most this share of it, for this many minutes. It came 4–40 minutes before 3 of
    /// 7 conversions on Dec 6–20, and about 8 times in 57 hours of AFib without one within 30 minutes.
    public var conversionCueRiseBpm: Double = 15
    public var conversionCueSpreadRatio: Double = 0.75
    public var conversionCueMinutes: Int = 5
    /// Vagal monitoring, logged only. A dip: asleep, the rate falls more than this share within 1–3
    /// beats (Dec 19, 9:23:51 pm: 61 to 40 bpm in one beat, back in 8, every beat with a P wave).
    public var vagalDipPercent: Double = 25
    /// A rise: the 60-s RMSSD at least this many times the median of the 30 minutes before, two minutes
    /// running (deep sleep raises HRV too, so it's judged against the wearer's own recent level).
    public var vagalRiseRatio: Double = 2.0

    // MARK: Low rate
    public var lowRateBpm: Double = 55
    public var lowRateSeconds: Double = 120
    public var lowRateAlarmEnabled = false

    public init() {}
}

extension DetectorConfig {
    /// Defaults that changed after settings were first saved. The app saves every value, so a saved
    /// value still equal to the old default (never changed by the user) takes the new one.
    static let changedDefaults: [(key: String, old: Double, new: Double)] = [
        ("afibIrregularFraction", 0.5, 0.4),   // Dec 20, 2026: fast AFib (Hardening Plan change 2)
    ]

    /// Decodes saved settings, filling any keys added since they were saved with defaults and
    /// moving untouched old defaults to the new ones.
    public static func decodeMerged(from data: Data) -> DetectorConfig {
        var upgraded = data
        if var stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for c in changedDefaults where (stored[c.key] as? Double) == c.old { stored[c.key] = c.new }
            if let d = try? JSONSerialization.data(withJSONObject: stored) { upgraded = d }
        }
        return decodeWithDefaults(DetectorConfig.self, from: upgraded, defaults: DetectorConfig())
    }
}

/// Decodes `data` over the JSON encoding of `defaults`, so missing keys keep their default values.
public func decodeWithDefaults<T: Codable>(_ type: T.Type, from data: Data, defaults: T) -> T {
    guard
        let defaultData = try? JSONEncoder().encode(defaults),
        var base = try? JSONSerialization.jsonObject(with: defaultData) as? [String: Any],
        let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return defaults }
    base.merge(stored) { _, new in new }
    guard
        let merged = try? JSONSerialization.data(withJSONObject: base),
        let value = try? JSONDecoder().decode(T.self, from: merged)
    else { return defaults }
    return value
}
