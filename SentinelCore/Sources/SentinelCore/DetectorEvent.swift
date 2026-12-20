import Foundation

public enum EctopicKind: String, Codable, Sendable {
    /// Premature beat visible in the R-R stream. Counted as a PAC until ECG classification exists.
    case pac = "PAC"
    /// An extra beat the strap's R-R feed missed: found in the ECG and shaped unlike the normal beats,
    /// or, without a usable ECG, guessed from a doubled interval. Treated as a probable PVC (it stays
    /// out of the early warning, which counts PACs).
    case hiddenBeat = "hidden-PVC"
}

public enum EctopicShape: String, Codable, Sendable {
    case premature        // short interval, then a longer one
    case compensatory     // mildly early, followed by a clear compensatory pause
    case couplet          // two premature beats in a row
    case run              // three or more premature beats in a row
    /// What looks like a couplet in the R-R stream, but the ECG shows only the first beat is an
    /// extra one (shaped unlike the normal beats); the second came early yet looks normal. Counted once.
    case earlyThenNormal = "early_then_normal"
    /// Without a usable ECG: a ~2x interval taken to hide an extra beat.
    case doubled
    /// A beat the strap never reported, found in the ECG between two strap beats: shaped unlike the
    /// normal beats, inside an interval of ordinary length or a long one the ECG split at it.
    case betweenBeats = "between_beats"
}

/// How sure a counted extra beat is.
public enum BeatConfidence: String, Codable, Sendable, Hashable {
    /// The ECG was readable and shows the beat.
    case confirmed
    /// The R-R timing says early, but the ECG couldn't check it (unreadable, usually movement, or not
    /// streaming). Timing alone is enough to act on, so it counts.
    case unconfirmed
}

public struct EctopicBeat: Codable, Sendable, Hashable {
    /// Estimated time of the extra beat.
    public var t: Double
    public var kind: EctopicKind
    public var shape: EctopicShape
    /// The interval that ended with (or contained) the extra beat.
    public var rrMs: Double
    public var prevMs: Double
    public var nextMs: Double
    public var baselineMs: Double
    /// Position in a couplet/run (1-based) and its length; 1/1 for isolated beats.
    public var runIndex: Int
    public var runLength: Int
    /// How the ECG backed it up.
    public var check: BeatCheck = .noECG
    /// Set when it counts towards the counts and alarms: confirmed by the ECG, or unconfirmed (timing
    /// only). nil: logged only (a doubled interval the ECG couldn't check, like a beat the strap dropped).
    public var confidence: BeatConfidence?
    /// Found only in the ECG: ms from the previous beat to this one.
    public var couplingMs: Double?
    /// Found only in the ECG: its shape against the recent normal beats ("normal", "different", "unknown").
    public var ecgShape: String?
    /// Found only in the ECG: strap time minus ECG time used to line them up (s).
    public var ecgOffset: Double?
    /// The strap never reported it: the ECG showed it inside a long strap interval, which was split there.
    public var strapMissed = false
    /// The strap's accelerometer showed movement within a second of it.
    public var moving = false

    /// rr / baseline.
    public var prematurity: Double { rrMs / baselineMs }
    /// The interval ending at it as a percentage of the one before.
    public var couplingPercent: Double { prevMs > 0 ? 100 * rrMs / prevMs : 100 }
    /// Counted towards the 5- and 60-minute counts and the alarms.
    public var counted: Bool { confidence != nil }
}

/// A beat behind an alarm, for showing why it went off.
public struct AlarmBeat: Codable, Sendable, Hashable {
    public var t: Double
    public var kind: EctopicKind
    /// Its interval as a percentage of the one before.
    public var couplingPercent: Double?
    public var confidence: BeatConfidence?

    public init(t: Double, kind: EctopicKind, couplingPercent: Double?, confidence: BeatConfidence? = nil) {
        self.t = t
        self.kind = kind
        self.couplingPercent = couplingPercent
        self.confidence = confidence
    }
}

public enum AlarmKind: String, Codable, Sendable, CaseIterable {
    case earlyWarning
    case denseBurst
    case burst
    case afibOnset
    case lowRate
    case signalLost
    /// Asleep on the right side, or lying flat. Stops once you roll off.
    case position

    /// A more urgent trigger while an alarm sounds takes it over (its title and sound).
    public var severity: Int {
        switch self {
        case .lowRate, .position: 0
        case .earlyWarning, .denseBurst: 1
        case .burst: 2
        case .afibOnset: 3
        case .signalLost: 4
        }
    }

    public var title: String {
        switch self {
        case .earlyWarning: "Extra beats"
        case .denseBurst: "Dense extra beats"
        case .burst: "Burst of early beats"
        case .afibOnset: "Possible AFib"
        case .lowRate: "Low heart rate"
        case .signalLost: "No signal from strap"
        case .position: "Change position"
        }
    }
}

public struct AlarmTrigger: Codable, Sendable, Hashable {
    public var t: Double
    public var kind: AlarmKind
    public var reason: String
    public var heartRateBpm: Double?
    /// The last 60 seconds of R-R intervals.
    public var recentRR: [RRInterval]
    /// What the strap's accelerometer showed the wearer doing (nil in logs from before it was judged).
    public var activity: Activity?
    /// The rule that fired, in words.
    public var rule: String?
    /// The beats behind it (extra beats for the beat rules).
    public var beats: [AlarmBeat]?
}

public enum SuppressionReason: String, Codable, Sendable {
    case outsideQuietWindow
    /// Asleep, but already up and walking (the strap's accelerometer): the app vibrates once instead.
    case walking
    /// Movement swamped the ECG, so the strap's beat times can't be trusted (handling the strap).
    case ecgUnreadable
}

public struct AFibEpisode: Codable, Sendable, Hashable {
    public var start: Double
    public var confirmedAt: Double
    public var end: Double?
    public var meanBpm: Double?
    public var maxBpm: Double?
    /// Mean rate over the last 10 minutes minus the mean 15–40 minutes before the end.
    public var rateRiseBeforeEndBpm: Double?
    /// The recording began during this episode, so its true start is earlier.
    public var inProgressAtRecordingStart: Bool
    /// Share of beats with a P wave in the regular stretch that ended it (when the ECG could judge them).
    public var pWaveShareAtEnd: Double?

    public func duration(now: Double) -> Double { (end ?? now) - start }
}

public enum DetectorEvent: Sendable, Hashable {
    case ectopic(EctopicBeat)
    /// The strap's R-R pattern looked like an extra beat, but the clean ECG shows none: a strap glitch.
    case ectopicRuledOut(EctopicBeat)
    case artifact(t: Double, rrMs: Double)
    /// A beat-free interval of at least `pauseMs`, and how it was checked.
    case pause(t: Double, durationMs: Double, check: PauseCheck)
    /// The strap reported one long interval but the ECG shows beats inside it: the strap missed
    /// them (typically while recovering from movement). Not a pause.
    case missedBeats(t: Double, strapMs: Double, ecgBeats: Int)
    case irregularRun(start: Double, end: Double, changes: Int)
    case alarm(AlarmTrigger)
    case alarmSuppressed(AlarmTrigger, SuppressionReason)
    /// A trigger while an alarm is already sounding: it keeps that alarm going rather than starting over.
    case alarmExtended(AlarmTrigger)
    case afibOnset(AFibEpisode)
    case afibLongEpisode(AFibEpisode)
    case afibEnd(AFibEpisode)
    case lowRate(t: Double, since: Double, bpm: Double)
    case signalLost(t: Double, lastBeat: Double)
    case signalRestored(t: Double, gapSeconds: Double)
    case rateChange(t: Double, baselineMs: Double)
    /// Stretch of unusable signal; detection was paused.
    case noise(start: Double, end: Double)
    /// A new posture, held 5 still seconds; `t` is when it began.
    case posture(t: Double, reading: PostureReading)
    /// Off the right side and no longer flat: the position alarm can stop.
    case positionCleared(t: Double)
    /// In AFib the rate is climbing and the intervals tightening: conversion has often followed.
    case conversionCue(t: Double, riseBpm: Double, spreadRatio: Double)
    /// Outside AFib, a rate surge followed within a minute by a sharp drop. Logged only, for tuning.
    case surgeRebound(t: Double, baselineBpm: Double, peakBpm: Double, lowBpm: Double)
    /// Each minute's vagal measures (60-s RMSSD, high-frequency power), outside AFib and noise. Logged only.
    case vagalMinute(t: Double, VagalMinute)
    /// Asleep, the rate dropped more than 25% within 1–3 beats outside AFib, with no extra beat behind it.
    /// Logged only.
    case vagalDip(t: Double, fromBpm: Double, toBpm: Double)
    /// The 60-s RMSSD well above its own rolling baseline for 2 minutes running. Logged only.
    case vagalRise(t: Double, rmssdMs: Double, baselineMs: Double)

    public var t: Double {
        switch self {
        case .ectopic(let b), .ectopicRuledOut(let b): b.t
        case .artifact(let t, _), .pause(let t, _, _), .missedBeats(let t, _, _): t
        case .irregularRun(let start, _, _), .noise(let start, _): start
        case .alarm(let a), .alarmSuppressed(let a, _), .alarmExtended(let a): a.t
        case .afibOnset(let e), .afibLongEpisode(let e): e.confirmedAt
        case .afibEnd(let e): e.end ?? e.confirmedAt
        case .lowRate(let t, _, _), .signalLost(let t, _), .signalRestored(let t, _), .rateChange(let t, _): t
        case .posture(let t, _), .positionCleared(let t), .conversionCue(let t, _, _), .surgeRebound(let t, _, _, _): t
        case .vagalMinute(let t, _), .vagalDip(let t, _, _), .vagalRise(let t, _, _): t
        }
    }
}

/// Flat form of an event for CSV logs and exports.
public struct EventRecord: Codable, Sendable, Hashable {
    public var t: Double
    public var type: String
    public var subtype: String
    public var heartRateBpm: Double?
    public var detail: String

    public init(t: Double, type: String, subtype: String = "", heartRateBpm: Double? = nil, detail: String = "") {
        self.t = t
        self.type = type
        self.subtype = subtype
        self.heartRateBpm = heartRateBpm
        self.detail = detail
    }
}

extension DetectorEvent {
    public var record: EventRecord {
        func f(_ x: Double) -> String { String(format: "%.0f", x) }
        func beatDetail(_ b: EctopicBeat) -> String {
            "shape=\(b.shape.rawValue) rr=\(f(b.rrMs)) prev=\(f(b.prevMs)) next=\(f(b.nextMs)) baseline=\(f(b.baselineMs)) run=\(b.runIndex)/\(b.runLength)"
                + " coupling_pct=\(f(b.couplingPercent))"
                + (b.couplingMs.map { " coupling=\(f($0))" } ?? "") + (b.ecgShape.map { " ecg_shape=\($0)" } ?? "")
                + (b.ecgOffset.map { String(format: " ecg_offset=%.2f", $0) } ?? "")
                + (b.strapMissed ? " strap_missed=true" : "") + (b.moving ? " moving=true" : "")
        }
        switch self {
        case .ectopic(let b):
            return EventRecord(t: b.t, type: "extra_beat", subtype: b.kind.rawValue,
                               detail: beatDetail(b) + " check=\(b.check.rawValue)" + (b.confidence.map { " confidence=\($0.rawValue)" } ?? ""))
        case .ectopicRuledOut(let b):
            return EventRecord(t: b.t, type: "extra_beat_ruled_out", subtype: b.kind.rawValue,
                               detail: beatDetail(b) + (b.check == .artifact ? " check=artifact" : " check=ecg_refuted"))
        case .artifact(let t, let rr):
            return EventRecord(t: t, type: "artifact", detail: "rr=\(f(rr))")
        case .pause(let t, let ms, let check):
            return EventRecord(t: t, type: "pause", detail: "duration_ms=\(f(ms)) check=\(check.rawValue)")
        case .missedBeats(let t, let ms, let n):
            return EventRecord(t: t, type: "missed_beats", detail: "strap_rr_ms=\(f(ms)) ecg_beats=\(n)")
        case .irregularRun(let start, let end, let n):
            return EventRecord(t: start, type: "irregular_run", detail: String(format: "duration_s=%.1f changes=%d", end - start, n))
        case .alarm(let a):
            return EventRecord(t: a.t, type: "alarm", subtype: a.kind.rawValue, heartRateBpm: a.heartRateBpm, detail: a.reason)
        case .alarmSuppressed(let a, let why):
            return EventRecord(t: a.t, type: "alarm_suppressed", subtype: a.kind.rawValue, heartRateBpm: a.heartRateBpm, detail: "\(why.rawValue): \(a.reason)")
        case .alarmExtended(let a):
            return EventRecord(t: a.t, type: "alarm_extended", subtype: a.kind.rawValue, heartRateBpm: a.heartRateBpm, detail: a.reason)
        case .afibOnset(let e):
            return EventRecord(t: e.start, type: "afib_onset", detail: String(format: "confirmed_at=%.3f in_progress_at_start=%@", e.confirmedAt, e.inProgressAtRecordingStart ? "true" : "false"))
        case .afibLongEpisode(let e):
            return EventRecord(t: e.start + 12 * 3600, type: "afib_12h", detail: String(format: "start=%.3f reaches_24h=%.3f", e.start, e.start + 24 * 3600))
        case .afibEnd(let e):
            var d = String(format: "start=%.3f duration_s=%.0f", e.start, e.duration(now: e.end ?? e.start))
            if let m = e.meanBpm { d += String(format: " mean_bpm=%.0f", m) }
            if let m = e.maxBpm { d += String(format: " max_bpm=%.0f", m) }
            if let r = e.rateRiseBeforeEndBpm { d += String(format: " rate_rise_bpm=%.0f", r) }
            if let p = e.pWaveShareAtEnd { d += String(format: " p_waves=%.0f%%", p * 100) }
            return EventRecord(t: e.end ?? e.confirmedAt, type: "afib_end", heartRateBpm: e.meanBpm, detail: d)
        case .lowRate(let t, let since, let bpm):
            return EventRecord(t: t, type: "low_rate", heartRateBpm: bpm, detail: String(format: "since=%.3f", since))
        case .signalLost(let t, let last):
            return EventRecord(t: t, type: "signal_lost", detail: String(format: "last_beat=%.3f", last))
        case .signalRestored(let t, let gap):
            return EventRecord(t: t, type: "signal_restored", detail: String(format: "gap_s=%.0f", gap))
        case .rateChange(let t, let b):
            return EventRecord(t: t, type: "baseline_reset", detail: "baseline_ms=\(f(b))")
        case .noise(let start, let end):
            return EventRecord(t: start, type: "noise", detail: String(format: "duration_s=%.0f", end - start))
        case .posture(let t, let r):
            var d = String(format: "incline=%.0f roll=%.0f", r.incline, r.roll)
            if let flat = r.flat { d += flat ? " flat=true" : " flat=false" }
            if !r.calibrated { d += " calibrated=false" }
            return EventRecord(t: t, type: "posture", subtype: r.posture.rawValue, detail: d)
        case .positionCleared(let t):
            return EventRecord(t: t, type: "position_ok")
        case .conversionCue(let t, let rise, let ratio):
            return EventRecord(t: t, type: "conversion_cue", detail: String(format: "rate_rise_bpm=%.0f spread_ratio=%.2f", rise, ratio))
        case .surgeRebound(let t, let base, let peak, let low):
            return EventRecord(t: t, type: "surge_rebound", detail: String(format: "baseline_bpm=%.0f peak_bpm=%.0f low_bpm=%.0f", base, peak, low))
        case .vagalMinute(let t, let m):
            return EventRecord(t: t, type: "hrv", detail: String(format: "rmssd_ms=%.1f mean_bpm=%.1f pairs=%d", m.rmssdMs, m.meanBpm, m.pairs)
                                + (m.hfMs2.map { String(format: " hf_ms2=%.0f", $0) } ?? "")
                                + (m.baselineRmssdMs.map { String(format: " baseline_rmssd_ms=%.1f", $0) } ?? ""))
        case .vagalDip(let t, let from, let to):
            return EventRecord(t: t, type: "vagal_dip",
                               detail: String(format: "from_bpm=%.0f to_bpm=%.0f drop_pct=%.0f", from, to, 100 * (1 - to / from)))
        case .vagalRise(let t, let r, let base):
            return EventRecord(t: t, type: "vagal_rise", detail: String(format: "rmssd_ms=%.1f baseline_rmssd_ms=%.1f ratio=%.2f", r, base, r / base))
        }
    }
}
