import Foundation

/// Live state for the night screen.
public struct DetectorSnapshot: Sendable, Equatable {
    public var lastBeat: Double?
    public var heartRateBpm: Double?
    public var baselineMs: Double?
    public var pacsLast5Min = 0
    public var pacsLast60Min = 0
    public var extraBeatsLast5Min = 0
    public var extraBeatsLast60Min = 0
    /// Of the last hour's extra beats, those counted on timing alone (the ECG couldn't check them).
    public var unconfirmedLast60Min = 0
    public var episode: AFibEpisode?
    public var windowCV: Double?
    public var windowRMSSD: Double?
    public var signalLost = false
    /// Recent data is mostly noise (loose strap, movement): detection is paused.
    public var noisy = false
    /// What the strap's accelerometer shows, held 5 still seconds.
    public var posture: PostureReading?
    /// Share of the last minute's beats with a P wave, of those the ECG could judge (nil when too few).
    public var pWaveShare: Double?
    /// Height of the P-wave template in µV (nil until there is one).
    public var pWaveMicrovolts: Double?
    /// When this AFib episode's conversion cue came (nil if it hasn't).
    public var conversionCueAt: Double?
    /// RMSSD of the last 60 s of clean beats (ms): the vagal brake. Nil during possible AFib (or while
    /// the rhythm is irregular enough that it may be starting), noise, or with too few clean beats.
    public var rmssd60Ms: Double?

    public init() {}
}

/// Streaming rhythm detector. Feed it R-R intervals in time order with `process(_:)`;
/// call `tick(now:)` periodically so a silent strap still raises the no-signal alarm.
///
/// Beats are classified with one beat of lookahead (a premature beat is recognised by the
/// longer interval that follows it), so classification and its alarms trail the beat by
/// about one second.
public struct RhythmDetector: Sendable {
    public var config: DetectorConfig
    public let timeZone: TimeZone
    /// Asleep, an alarm sounds unless the wearer is already up and walking. Awake, every alarm goes
    /// to the app, which only vibrates.
    public var asleep = true
    /// How long a sounding alarm is taken to last when nothing reports it stopped. Nil: until
    /// `acknowledgeAlarm(at:)` (the app, asleep). 0 (the default): it stops the moment it fires,
    /// so every trigger is an alarm of its own (tests). Replays use about how long walking it off takes.
    public var assumedAlarmSeconds: Double? = 0

    private enum BeatClass { case unknown, normal, premature, pendingRun, postEctopic, hidden, other }

    // Beat classification
    private var baseline: RollingMedian
    private var prev: RRInterval?
    private var prevClass: BeatClass = .unknown
    private var cur: RRInterval?
    private var curAfterArtifact = false
    private var afterArtifact = false
    private var runBuffer: [RRInterval] = []
    private var runPrevMs: Double = 0
    private var rejectBuffer: [Double] = []

    // Rhythm (AFib / irregular runs)
    private var lastValid: RRInterval?
    private var window: TimeWindow
    private var regularStreak: Int
    private var candidateOnset: Double?
    private var irregularSince: Double?
    private var episode: AFibEpisode?
    private var candidateEnd: Double?
    private var endRegular = 0
    private var endIrregular = 0
    private var episodeMinutes: [Int: MinuteBin] = [:]
    private var longNoticeSent = false

    private var runStart: Double?
    private var runChanges = 0
    private var runRegularGap = 0
    private var runLast: Double = 0
    /// Long enough to log when it ends, whether or not its alarm was held.
    private var runLong = false
    private var runAlarmed = false

    // Counting and alarms
    /// The last hour's early beats (with their weight towards the alarm) and extra beats of any kind.
    typealias PACRecord = (t: Double, weight: Double, coupling: Double, confidence: BeatConfidence?)
    private var pacs: [PACRecord] = []
    private var extras: [(t: Double, kind: EctopicKind, coupling: Double, confidence: BeatConfidence?)] = []
    /// The last 15 minutes of valid intervals, whether each came in clean rhythm (not noisy, not in AFib),
    /// and the times of extra beats: for HRV.
    private var nnLog: [(t: Double, ms: Double, clean: Bool, inAF: Bool)] = []
    private var irregularBeats: [Double] = []

    // Vagal monitoring (logged only)
    /// Each minute's 60-s RMSSD over the last 30 minutes, for the rolling baseline.
    private var rmssdMinutes: [(minute: Int, ms: Double)] = []
    private var lastVagalMinute: Int?
    /// Beats up to this time have been checked for a dip.
    private var dipCheckedThrough = -Double.infinity
    private var lastDipAt = -Double.infinity
    /// Back near the usual rate since the last dip, and that dip's usual interval.
    private var dipRecovered = true
    private var dipRefMs = 0.0
    private var riseStreak = 0
    private var lastRiseAt = -Double.infinity
    /// Vagal events wait until any AFib around them has been confirmed (it's dated back to its first
    /// irregular beat, up to ~90 s earlier), so none is logged from inside an episode.
    private var heldVagal: [DetectorEvent] = []
    private var recentEpisodeSpans: [ClosedRange<Double>] = []
    static let vagalHoldSeconds = 180.0
    /// A rate surge waiting for its rebound (logged only).
    private var surge: (t: Double, baseMs: Double, peakBpm: Double)?
    private var lastSurgeLogged = -Double.infinity
    /// The conversion cue: minutes in a row it held, whether it was given, minutes in a row it didn't hold.
    private var cueStreak = 0
    private var cueGiven = false
    private var cueOffStreak = 0
    private var lastCueMinute: Int?
    private var cueAt: Double?
    /// The heart alarm now sounding: when it started and how urgent it is.
    private var sounding: (since: Double, severity: Int)?
    /// Posture and walking, from the strap's accelerometer.
    private var motion = MotionTracker()
    private var posture = PostureWatch()
    private enum PositionProblem { case rightSide, flat }
    /// The position alarm raised and not yet cleared by rolling off.
    private var positionAlarm: PositionProblem?
    /// Which way the strap sits and what the wearer's sides and propped angle look like (bedtime
    /// calibration). Without one, postures are logged but no position alarm sounds.
    public var postureCalibration: PostureCalibration?
    private var recent = TimeWindow(span: 60)
    private var lowRateSince: Double?
    private var lowRateLogged = false
    private var lastSuppressionLogged: [AlarmKind: Double] = [:]

    // Signal quality
    private var artifactTimes: [Double] = []
    private var noisy = false
    private var noiseStart: Double?

    // ECG, when streaming: pauses and extra beats are checked against it
    private var ecg = ECGWindow(keepSeconds: 150)
    /// Strap beat time minus ECG time for the same beat (the strap reports beats late), for the latest
    /// beats: ones stamped before the beat clock last eased back map by `offset(at:)`.
    public private(set) var ecgOffset: Double?
    /// The app's beat clock eases the strap timeline back (steps shorter than their R-R values) when it
    /// runs ahead of the Bluetooth receive time, and every easing shifts the strap against the ECG by the
    /// same amount (Dec 20, 11:57–11:58: 0.92 s over a minute, while early beats came; the shift was
    /// re-measured only ~40 beats later, so their ECG checks looked in the wrong place on a clean trace).
    /// Strap times from which the timeline had been eased back by `total` s in all, oldest first.
    private var easing: [(t: Double, total: Double)] = []
    /// The total before the oldest kept entry.
    private var easingBase = 0.0
    /// The last strap time taken in, for spotting easing.
    private var lastIntake: Double?
    private var offsetCandidate: Double?
    private var alignBeats: [RRInterval] = []
    private var beatsSinceAlign = 0
    private var pendingPauses: [(t: Double, ms: Double)] = []
    /// A long strap interval waiting for the ECG over it to arrive.
    private var held: RRInterval?
    /// Each beat's P wave, and the template it's checked against.
    private var pWaves = PWaveTracker()
    /// Beats only the ECG showed (strap clock), from splitting long strap intervals, and those of them
    /// already counted as extra beats.
    private var ecgFound: [Double] = []
    private var ecgCounted: [Double] = []
    /// Those of them shaped unlike the normal beats (probable PVCs).
    private var ecgFoundWide: [Double] = []
    private var pauseSettleUntil = -Double.infinity
    private var lastNoisyAt = -Double.infinity
    /// Pauses are held this long before being reported, so later noise or ECG can veto them.
    static let pauseHoldSeconds = 30.0

    // Signal
    public private(set) var firstBeat: Double?
    public private(set) var lastBeat: Double?
    private var armedAt: Double?
    private var signalLost = false

    private struct MinuteBin: Sendable { var sumMs = 0.0; var sumSq = 0.0; var beats = 0 }

    public init(config: DetectorConfig = DetectorConfig(), timeZone: TimeZone = .current) {
        self.config = config
        self.timeZone = timeZone
        self.baseline = RollingMedian(capacity: config.baselineBeats)
        self.window = TimeWindow(span: config.afibWindowSeconds)
        self.regularStreak = config.onsetRegularStreak
    }

    public var currentEpisode: AFibEpisode? { episode }

    /// Starts the no-signal clock even before the first beat arrives.
    public mutating func arm(at t: Double) { armedAt = t }

    /// The strap (re)connected: its first R-R values can't be trusted for pauses.
    public mutating func noteConnected(at t: Double) {
        pauseSettleUntil = max(pauseSettleUntil, t + config.pauseSettleSeconds)
        // The app restarts its beat clock on connecting, so the strap-to-ECG shift changes.
        resetAlignment()
    }

    /// ECG samples (seconds, µV) from the strap. Used to confirm or rule out pauses and extra beats.
    public mutating func processECG(times: [Double], microvolts: [Int32]) -> [DetectorEvent] {
        ecg.append(times: times, microvolts: microvolts)
        return []
    }

    /// The sounding alarm was stopped (walked off or tapped): the next trigger starts a new one.
    public mutating func acknowledgeAlarm(at t: Double) { sounding = nil }

    /// Accelerometer samples (seconds, milli-g) from the strap: whether the wearer is up and walking,
    /// their posture, and the position alarm.
    public mutating func processACC(times: [Double], samples: [PolarPMD.ACCSample]) -> [DetectorEvent] {
        motion.append(times: times, samples: samples)
        guard let t = times.last else { return [] }
        var ev: [DetectorEvent] = []
        let wasFlat = posture.current?.flat == true
        let reading = motion.stillGravity(at: t).map { PostureMath.reading($0, calibration: postureCalibration, wasFlat: wasFlat) }
        if let changed = posture.update(t: t, reading: reading) { ev.append(.posture(t: posture.since, reading: changed)) }
        ev += checkPosition(at: t)
        return ev
    }

    /// Asleep, with a calibration the strap still matches: on the right side for `rightSideSeconds`, or
    /// flat for `flatSeconds`, sounds the position alarm. It clears once you're off the right side and
    /// no longer flat (or awake).
    private mutating func checkPosition(at t: Double) -> [DetectorEvent] {
        guard let cur = posture.current else { return [] }
        // The posture holds while you move; the last 12 s say whether you're up.
        let activity = motion.activity(at: t)
        let watching = asleep && cur.calibrated && activity != .walking && activity != .upright
        let onRight = watching && config.rightSideAlarmEnabled && cur.posture == .right
        let flat = watching && config.flatAlarmEnabled && PostureWatch.isFlat(cur)
        var due: (PositionProblem, String)?
        let rightFor = posture.confirmedAt - posture.since
        if onRight, t - posture.confirmedAt < 2, rightFor >= config.rightSideSeconds {
            due = (.rightSide, String(format: "On your right side for %.0f s", rightFor))
        } else if flat, let since = posture.flatSince, t - posture.flatConfirmedAt < 2,
                  posture.flatConfirmedAt - since >= config.flatSeconds {
            due = (.flat, "Lying flat for \(Int((posture.flatConfirmedAt - since) / 60)) min")
        }
        if let raised = positionAlarm {
            guard onRight || flat else {
                positionAlarm = nil
                if sounding?.severity == AlarmKind.position.severity { sounding = nil }
                return [.positionCleared(t: t)]
            }
            // Off the right side but still flat (or the other way round): the alarm says so.
            guard let (problem, reason) = due, problem != raised else { return [] }
            positionAlarm = problem
            return raise(.position, at: t, reason: reason)
        }
        guard let (problem, reason) = due else { return [] }
        let ev = raise(.position, at: t, reason: reason)
        // Only once it actually sounds: one held behind a heart alarm comes back when that one stops.
        if ev.contains(where: { if case .alarm = $0 { true } else { false } }) { positionAlarm = problem }
        return ev
    }

    /// What the accelerometer shows the wearer doing over the 12 s up to `t`.
    public func activity(at t: Double) -> Activity { motion.activity(at: t) }

    // MARK: - Input

    /// One strap R-R interval. A long one (1.5 times the usual or more) is first searched in the ECG
    /// for beats the strap never reported and split at them (Dec 18, 00:30: the strap's 1,961 ms is a
    /// beat 508 ms in and 1,441 ms after); without a clean ECG it goes in as reported.
    public mutating func process(_ s: RRInterval) -> [DetectorEvent] {
        trackEasing(s)
        var ev: [DetectorEvent] = []
        if let h = held {
            held = nil
            ev += reconcile(h, waitIfNotYet: false)
        }
        ev += reconcile(s, waitIfNotYet: true)
        return ev + vagalChecks()
    }

    private mutating func reconcile(_ s: RRInterval, waitIfNotYet: Bool) -> [DetectorEvent] {
        guard let end = ecgTime(s.t), !noisy, let last = lastBeat, s.t > last else { return processBeat(s) }
        let usual = baseline.median ?? (recent.active.isEmpty ? nil : Stats.median(recent.active.map(\.ms)))
        guard let ref = usual, s.ms >= 1.5 * ref, s.ms <= 8000 else { return processBeat(s) }
        switch ecg.missedQRS(from: end - s.ms / 1000, to: end) {
        case .notYet where waitIfNotYet:
            held = s
            return []
        case .found(let r0, let beats, let r1) where !beats.isEmpty && r1 > r0:
            // Split where the ECG puts the beats, scaled so the parts add up to the strap's interval.
            // Logged when the strap's interval looked like a pause; extra beats are logged as such.
            let begin = s.t - s.ms / 1000
            var ev: [DetectorEvent] = s.ms >= config.pauseMs ? [.missedBeats(t: s.t, strapMs: s.ms, ecgBeats: beats.count)] : []
            let before = recent.active.last?.ms ?? ref
            var times = beats.map { begin + ($0 - r0) / (r1 - r0) * s.ms / 1000 }
            ecgFound += times
            ecgFoundWide += times.filter { ecgShape(at: $0) == .different }
            ecgFound.removeAll { $0 < s.t - 300 }
            ecgCounted.removeAll { $0 < s.t - 300 }
            ecgFoundWide.removeAll { $0 < s.t - 300 }
            times.append(s.t)
            var prev = begin
            var parts: [RRInterval] = []
            for t in times {
                parts.append(RRInterval(t: t, ms: (t - prev) * 1000))
                prev = t
            }
            for p in parts { ev += processBeat(p) }
            // Shaped unlike the normal beats, a beat the strap missed is an extra beat whatever its
            // timing (Dec 15, 23:14:27: a wide beat 870 ms after the last, at almost the normal rate).
            // Normal-shaped ones are judged by timing like any other (classify).
            if episode == nil, !noisy {
                for (i, p) in parts.dropLast().enumerated() where ecgFoundWide.contains(p.t) && !ecgCounted.contains(p.t) {
                    var beat = EctopicBeat(t: p.t, kind: .hiddenBeat, shape: .betweenBeats, rrMs: p.ms,
                                           prevMs: i == 0 ? before : parts[i - 1].ms, nextMs: parts[i + 1].ms,
                                           baselineMs: baseline.median ?? ref, runIndex: 1, runLength: 1)
                    beat.ecgShape = "different"
                    ev += registerEctopic(beat, at: s.t, verdict: .confirmed)
                }
            }
            return ev
        default:
            return processBeat(s)
        }
    }

    private func foundInECG(_ t: Double) -> Bool { ecgFound.contains { abs($0 - t) < 0.002 } }

    /// An extra beat found squeezed between two strap beats counts only if their interval is at least
    /// this much longer than the ones either side.
    static let squeezedInDelay = 1.05
    static let squeezedInDelayMoving = 1.10
    /// Total acceleration wobbling at least this much around a beat (mg) means the wearer is moving.
    static let movingWobble = 8.0

    /// The strap's accelerometer shows movement within a second of the beat at strap time `t` (the
    /// accelerometer runs on the ECG's clock).
    private func moving(at t: Double) -> Bool {
        guard let at = ecgTime(t), let w = motion.wobble(around: at) else { return false }
        return w >= Self.movingWobble
    }

    private mutating func processBeat(_ s: RRInterval) -> [DetectorEvent] {
        var ev: [DetectorEvent] = []
        if let last = lastBeat {
            guard s.t > last else { return [] }
            ev += resolvePauses(now: s.t)
            let gap = s.t - last
            let lossAfter = signalLossSeconds
            if gap >= lossAfter, !signalLost {
                ev += raiseSignalLost(at: last + lossAfter, lastBeat: last)
            }
            if signalLost {
                ev.append(.signalRestored(t: s.t, gapSeconds: gap))
                signalLost = false
            }
            if gap - s.ms / 1000 > config.maxGapSeconds {
                // Data went missing (BLE delay, dropout): the next intervals may span unreported beats.
                discontinuity()
                pauseSettleUntil = max(pauseSettleUntil, s.t + config.pauseSettleSeconds)
                // The beat clock jumped, so the strap-to-ECG shift has to be found again.
                resetAlignment()
            }
        }
        if firstBeat == nil {
            firstBeat = s.t
            pauseSettleUntil = max(pauseSettleUntil, s.t + config.pauseSettleSeconds)
        }
        lastBeat = s.t

        if s.ms < config.minValidRRMs {
            afterArtifact = true
            artifactTimes.append(s.t)
            ev.append(.artifact(t: s.t, rrMs: s.ms))
            ev += updateNoise(at: s.t).events
            return ev
        }
        if s.ms > config.maxValidRRMs {
            ev += pauseCandidate(t: s.t, ms: s.ms)
            discontinuity()
            return ev
        }

        checkPWave(s)
        nnLog.append((s.t, s.ms, !noisy && episode == nil, episode != nil))
        if let first = nnLog.first, s.t - first.t > 1200 { nnLog.removeAll { $0.t < s.t - 900 } }
        if episode == nil, !noisy { ev += trackSurge(s) }
        recent.append(s)
        window.append(s)
        let quality = updateNoise(at: s.t)
        ev += quality.events
        if quality.becameClean {
            // Start the rhythm window fresh so leftover noise can't look like AF.
            window.removeAll()
            window.append(s)
            lastValid = nil
        }
        // The strap-to-ECG shift is learned from the strap's own beats.
        if !noisy, !foundInECG(s.t) { updateAlignment(with: s) }
        ev += trackRhythm(s)
        if noisy {
            clearLookahead()
        } else if episode == nil {
            ev += classifyStep(s)
        }
        return ev
    }

    /// A window is noisy when too many intervals are artifacts or implausibly short:
    /// real AF windows in the Dec 6–9 recordings almost never were, loose-strap noise always was.
    private mutating func updateNoise(at t: Double) -> (events: [DetectorEvent], becameClean: Bool) {
        artifactTimes.removeAll { $0 < t - config.afibWindowSeconds }
        window.trim(now: t)
        let valid = window.active
        let short = valid.reduce(0) { $0 + ($1.ms < config.noiseShortRRMs ? 1 : 0) }
        let total = valid.count + artifactTimes.count
        let nowNoisy = total >= 5 && Double(short + artifactTimes.count) / Double(total) >= config.noiseFraction
            && Double(artifactTimes.count) / Double(total) >= config.noiseArtifactFraction
        if nowNoisy { lastNoisyAt = t }
        if nowNoisy, !noisy {
            noisy = true
            noiseStart = t
        } else if !nowNoisy, noisy {
            noisy = false
            // The strap's beat detector needs a while to recover after noise.
            pauseSettleUntil = max(pauseSettleUntil, t + config.pauseSettleSeconds)
            defer { noiseStart = nil }
            if let start = noiseStart, t - start >= 10 { return ([.noise(start: start, end: t)], true) }
            return ([], true)
        }
        return ([], false)
    }

    /// Call every few seconds while recording; raises the no-signal alarm when data stops.
    public mutating func tick(now: Double) -> [DetectorEvent] {
        var ev: [DetectorEvent] = []
        // No next beat came to release a held interval: go on without waiting for the ECG.
        if let h = held, now - h.t > 3 {
            held = nil
            ev += reconcile(h, waitIfNotYet: false)
        }
        ev += resolvePauses(now: now)
        guard !signalLost, let last = lastBeat ?? armedAt, now - last >= signalLossSeconds else { return ev }
        ev += raiseSignalLost(at: now, lastBeat: last)
        return ev
    }

    // MARK: - Pauses

    /// A long strap interval. Pauses come only from R-R values (never packet timing). They're
    /// ignored for 60 s after connecting, a data gap or noise, held 30 s in case noise follows,
    /// and, when ECG is streaming, reported only if the ECG agrees.
    private mutating func pauseCandidate(t: Double, ms: Double) -> [DetectorEvent] {
        guard t >= pauseSettleUntil, !noisy else { return [] }
        pendingPauses.append((t, ms))
        return []
    }

    // MARK: - Lining the strap up with the ECG

    /// A beat stamped closer to the one before than its own R-R value: the beat clock eased the timeline
    /// back by the difference, so the strap-to-ECG shift moves with it.
    private mutating func trackEasing(_ s: RRInterval) {
        defer { lastIntake = max(lastIntake ?? s.t, s.t) }
        guard let last = lastIntake, s.t > last else { return }
        let step = s.t - last - s.ms / 1000
        // The clock shortens a step by at most 10%; anything bigger isn't easing.
        guard step < -0.003, step > -0.3 * s.ms / 1000 else { return }
        easing.append((s.t, easedNow + step))
        ecgOffset? += step
        offsetCandidate? += step
        while let first = easing.first, first.t < s.t - 3 * 3600 {
            easingBase = first.total
            easing.removeFirst()
        }
    }

    /// How far the timeline had been eased back, in all, when the beat at strap time `t` was stamped.
    private func eased(at t: Double) -> Double {
        for e in easing.reversed() where e.t <= t { return e.total }
        return easingBase
    }

    private var easedNow: Double { easing.last?.total ?? easingBase }

    /// Strap minus ECG time for the beat stamped at strap time `t`.
    private func offset(at t: Double) -> Double? { ecgOffset.map { $0 - easedNow + eased(at: t) } }

    /// The ECG time of the beat stamped at strap time `t` (nil until the strap is lined up with the ECG).
    private func ecgTime(_ t: Double) -> Double? { offset(at: t).map { t - $0 } }

    private mutating func resetAlignment() {
        ecgOffset = nil
        offsetCandidate = nil
        alignBeats = []
        beatsSinceAlign = 0
    }

    /// Re-measures the strap-to-ECG shift every 20 beats from the last 40.
    private mutating func updateAlignment(with s: RRInterval) {
        alignBeats.append(s)
        if alignBeats.count > 40 { alignBeats.removeFirst(alignBeats.count - 40) }
        beatsSinceAlign += 1
        guard beatsSinceAlign >= 20, alignBeats.count >= 20, ecg.lastSampleTime != nil else { return }
        beatsSinceAlign = 0
        // All on the latest beats' footing, so one shift fits them however the clock eased meanwhile.
        let latest = easedNow
        let found = ecg.offsetCandidates(beats: alignBeats.map { RRInterval(t: $0.t - eased(at: $0.t) + latest, ms: $0.ms) })
        guard let best = found.first, Double(best.matched) >= 0.6 * Double(alignBeats.count) else { return }
        // Steady rhythm can match one beat off nearly as well: stay with the current shift if it still fits.
        if let current = ecgOffset, let near = found.first(where: { abs($0.offset - current) < 0.15 }),
           Double(near.matched) >= 0.8 * Double(best.matched) {
            ecgOffset = near.offset
            offsetCandidate = nil
            return
        }
        let runnerUp = found.dropFirst().first?.matched ?? 0
        guard Double(runnerUp) <= 0.8 * Double(best.matched) else { return }
        if ecgOffset == nil {
            ecgOffset = best.offset
        } else if let pending = offsetCandidate, abs(pending - best.offset) < 0.15 {
            ecgOffset = best.offset
            offsetCandidate = nil
        } else {
            offsetCandidate = best.offset
        }
    }

    /// A two-beat "couplet" where the ECG shows the first beat shaped unlike the recent normal beats
    /// and the second just like them: one extra beat, after which a normal beat came early
    /// (Dec 10: 12 of 15 couplets, each a small odd beat then a normal one ~0.65 s later).
    private func ecgShowsOneExtraBeat(first: RRInterval, second: RRInterval) -> Bool {
        guard let a = ecgTime(first.t), let b = ecgTime(second.t) else { return false }
        let normals = alignBeats.filter { $0.t < first.t - 0.2 }.suffix(8).compactMap { ecgTime($0.t) }
        guard normals.count >= 4 else { return false }
        return ecg.shape(at: a, comparedWith: normals) == .different
            && ecg.shape(at: b, comparedWith: normals) == .normal
    }

    /// An extra beat the ECG shows inside the strap interval `c`, which the strap never reported.
    /// Returns its time on the strap's clock and its shape against the recent normal beats.
    private func ecgBeatBetween(_ c: RRInterval) -> (t: Double, shape: ECGWindow.Shape, offset: Double)? {
        guard let off = offset(at: c.t) else { return nil }
        let end = c.t - off
        let found = ecg.checkBeatBetween(start: end - c.ms / 1000, end: end)
        guard found.verdict == .confirmed, let at = found.at else { return nil }
        let normals = alignBeats.filter { $0.t < c.t - c.ms / 1000 - 0.2 }.suffix(8).compactMap { ecgTime($0.t) }
        return (at + off, normals.count >= 4 ? ecg.shape(at: at, comparedWith: normals) : .unknown, off)
    }

    /// No data this long raises the lost-signal alarm: shorter asleep once beats have come.
    private var signalLossSeconds: Double {
        asleep && firstBeat != nil ? config.signalLossSecondsAsleep : config.signalLossSeconds
    }

    // MARK: - P waves

    /// Checks beat `s` for a P wave and, in steady rhythm outside AFib, adds it to the template.
    private mutating func checkPWave(_ s: RRInterval) {
        guard let at = ecgTime(s.t), !noisy else { return pWaves.record(t: s.t, .unknown) }
        // At fast rates the previous beat's T wave (QT about 0.4 √RR) reaches 300 ms before this R peak.
        let rr = s.ms / 1000
        guard rr >= 0.3 + max(0.3, 0.4 * rr.squareRoot()), let found = ecg.preBeatSegments(near: at) else {
            return pWaves.record(t: s.t, .unknown)
        }
        let p = pWaves.check(found.segments)
        pWaves.record(t: s.t, p, segments: found.segments)
        guard episode == nil, !foundInECG(s.t), let base = baseline.median,
              let previous = recent.active.last?.ms,
              abs(s.ms - base) < 0.15 * base, abs(s.ms - previous) < 0.15 * base else { return }
        pWaves.steadyBeat(found.segments, p: p, amplitude: found.amplitude)
    }

    /// Share of beats with a P wave from `a` to `b`, of those the ECG could judge, by the template or
    /// by matching each other (whichever finds more); nil under 10 of them.
    private func pWaveShare(from a: Double, to b: Double) -> Double? {
        let s = pWaves.summary(from: a, to: b)
        let judged = s.present + s.absent
        let byTemplate = judged >= 10 ? Double(s.present) / Double(judged) : nil
        let consistent = pWaves.consistentShare(from: a, to: b)?.share
        switch (byTemplate, consistent) {
        case let (t?, c?): return max(t, c)
        case let (t?, nil): return t
        case let (nil, c?): return c
        default: return nil
        }
    }

    /// An episode ends only in sinus rhythm: if the ECG could judge at least half the beats of the
    /// regular stretch, enough of them must have a P wave. Otherwise the rhythm alone decides.
    private func pWavesAllowEnd(from a: Double, to b: Double) -> Bool {
        let s = pWaves.summary(from: a, to: b)
        let judged = s.present + s.absent
        guard judged >= 10, 2 * judged >= judged + s.unknown, let share = pWaveShare(from: a, to: b) else { return true }
        return share >= config.conversionPWaveFraction
    }

    /// P waves from `a` to `b`: how many beats had one, didn't, or couldn't be judged.
    public func pWaveSummary(from a: Double, to b: Double) -> (present: Int, absent: Int, unknown: Int) {
        pWaves.summary(from: a, to: b)
    }

    /// The beat at strap time `t` against the recent normal beats, in the ECG.
    private func ecgShape(at t: Double) -> ECGWindow.Shape {
        guard let at = ecgTime(t) else { return .unknown }
        let normals = alignBeats.filter { $0.t < t - 1 }.suffix(8).compactMap { ecgTime($0.t) }
        return normals.count >= 4 ? ecg.shape(at: at, comparedWith: normals) : .unknown
    }

    /// Checks an extra beat against the ECG, using the strap's own beat times shifted onto the ECG clock.
    private func ecgVerdict(for beat: EctopicBeat) -> BeatVerdict {
        guard ecgOffset != nil else { return .noECG }
        // Neighbours placed by the R-R values, which the easing never changes.
        switch beat.kind {
        case .pac:
            guard let early = ecgTime(beat.t) else { return .noECG }
            return ecg.checkEarlyBeat(previous: early - beat.rrMs / 1000, early: early, next: early + beat.nextMs / 1000)
        case .hiddenBeat:
            guard let end = ecgTime(beat.t + beat.rrMs / 2000) else { return .noECG }
            return ecg.checkHiddenBeat(start: end - beat.rrMs / 1000, end: end)
        }
    }

    private mutating func resolvePauses(now: Double) -> [DetectorEvent] {
        guard !pendingPauses.isEmpty else { return [] }
        var ev: [DetectorEvent] = []
        var pending = pendingPauses
        defer { pendingPauses = pending }
        pending.removeAll { p in
            guard now - p.t >= Self.pauseHoldSeconds else { return false }
            // Noise straight after: the strap was struggling, so this interval isn't trustworthy either.
            if lastNoisyAt >= p.t { return true }
            var verdict = PauseVerdict.noECG
            if let end = ecgTime(p.t) { verdict = ecg.checkPause(endingAt: end, durationMs: p.ms) }
            switch verdict {
            case .confirmed: ev.append(.pause(t: p.t, durationMs: p.ms, check: .ecgConfirmed))
            case .unreadable: ev.append(.pause(t: p.t, durationMs: p.ms, check: .ecgUnreadable))
            case .noECG: ev.append(.pause(t: p.t, durationMs: p.ms, check: .noECG))
            case .refuted(let n): ev.append(.missedBeats(t: p.t, strapMs: p.ms, ecgBeats: n))
            }
            return true
        }
        return ev
    }

    public func snapshot(now: Double) -> DetectorSnapshot {
        var snap = DetectorSnapshot()
        snap.lastBeat = lastBeat
        let beats = recent.active.filter { $0.t >= now - 10 }
        if !beats.isEmpty { snap.heartRateBpm = 60_000 / Stats.mean(beats.map(\.ms)) }
        snap.baselineMs = baseline.median
        snap.pacsLast5Min = pacs.filter { $0.t >= now - 300 }.count
        snap.pacsLast60Min = pacs.filter { $0.t >= now - 3600 }.count
        snap.extraBeatsLast5Min = extras.filter { $0.t >= now - 300 }.count
        snap.extraBeatsLast60Min = extras.filter { $0.t >= now - 3600 }.count
        snap.unconfirmedLast60Min = extras.filter { $0.t >= now - 3600 && $0.confidence == .unconfirmed }.count
        if episode == nil, irregularSince == nil, !noisy, let last = lastBeat, now - last < 10 {
            snap.rmssd60Ms = rmssd60(endingAt: last - 3)?.ms
        }
        snap.episode = episode
        let w = window.active.map(\.ms)
        if w.count >= 2 {
            snap.windowCV = Stats.cv(w)
            snap.windowRMSSD = Stats.rmssd(w)
        }
        snap.signalLost = signalLost
        snap.noisy = noisy
        snap.posture = posture.current
        snap.pWaveShare = pWaveShare(from: now - 60, to: now)
        snap.pWaveMicrovolts = pWaves.templateMicrovolts
        snap.conversionCueAt = episode == nil ? nil : cueAt
        return snap
    }

    // MARK: - Rhythm tracking

    private mutating func trackRhythm(_ s: RRInterval) -> [DetectorEvent] {
        if noisy {
            irregularSince = nil
            resetIrregularRun()
            lastValid = nil
            // Noise isn't regular rhythm: the count towards "back in normal rhythm" starts over. It used
            // to run on through noise, which ended Dec 16's AFib at 10:14 pm and 5:59 am.
            candidateEnd = nil
            return []
        }
        guard let p = lastValid else {
            lastValid = s
            return []
        }
        lastValid = s
        let irregular = abs(s.ms - p.ms) / ((s.ms + p.ms) / 2) > config.irregularDiffFraction
        let m = windowMetrics()
        var ev: [DetectorEvent] = []

        if var e = episode {
            addToEpisode(s)
            ev += checkConversionCue(at: s.t)
            if irregular {
                if m.irregularFraction > config.conversionResetIrregularFraction {
                    candidateEnd = nil
                } else if candidateEnd != nil {
                    endIrregular += 1
                }
            } else {
                if candidateEnd == nil {
                    candidateEnd = p.t
                    endRegular = 0
                    endIrregular = 0
                }
                endRegular += 1
            }
            if let ce = candidateEnd, s.t - ce >= config.conversionHoldSeconds,
               Double(endIrregular) / Double(max(1, endRegular + endIrregular)) <= config.conversionMaxIrregularFraction,
               windowCOSEn().map({ $0 <= config.afibCOSEnMin }) ?? true,
               pWavesAllowEnd(from: ce, to: s.t) {
                ev.append(.afibEnd(finishEpisode(at: ce, pWaveShare: pWaveShare(from: ce, to: s.t))))
                return ev
            }
            if !longNoticeSent, s.t - e.start >= config.longEpisodeNoticeSeconds {
                longNoticeSent = true
                e = episode ?? e
                ev.append(.afibLongEpisode(e))
            }
            return ev
        }

        // Onset back-dating: first irregular change after a regular stretch.
        if irregular {
            if regularStreak >= config.onsetRegularStreak || candidateOnset == nil { candidateOnset = p.t }
            regularStreak = 0
        } else {
            regularStreak += 1
        }

        let looksLikeAF = m.beats >= config.afibMinBeats && m.cv > config.afibCV
            && m.rmssd > config.afibRMSSDFraction * m.meanMs && m.irregularFraction >= config.afibIrregularFraction
            && repeatingPatternFraction() < config.afibMaxPatternFraction
            && (windowCOSEn() ?? -.infinity) > config.afibCOSEnMin
        if looksLikeAF {
            if irregularSince == nil { irregularSince = s.t }
            if let since = irregularSince, s.t - since >= config.afibSustainSeconds {
                ev += confirmEpisode(at: s.t)
                return ev
            }
        } else {
            irregularSince = nil
        }

        // A wide beat the strap missed (a probable PVC) and its pause aren't an irregular run, just as
        // PVCs stay out of the early warning: before the ECG split them they were one long interval.
        let aroundPVC = ecgFoundWide.contains(s.t) || ecgFoundWide.contains(p.t)
        ev += trackIrregularRun(irregular: irregular && !aroundPVC, s: s, p: p)
        ev += trackLowRate(s: s, meanMs: m.meanMs)
        return ev
    }

    private struct WindowMetrics { var beats = 0; var meanMs = 0.0; var cv = 0.0; var rmssd = 0.0; var irregularFraction = 0.0 }

    private func windowMetrics() -> WindowMetrics {
        let w = window.active
        guard w.count >= 2 else { return WindowMetrics(beats: w.count, meanMs: w.first?.ms ?? 0) }
        var sum = 0.0, sumSq = 0.0, ssd = 0.0
        var irregular = 0
        var prev: Double?
        for s in w {
            sum += s.ms
            sumSq += s.ms * s.ms
            if let p = prev {
                ssd += (s.ms - p) * (s.ms - p)
                if abs(s.ms - p) / ((s.ms + p) / 2) > config.irregularDiffFraction { irregular += 1 }
            }
            prev = s.ms
        }
        let n = Double(w.count)
        let mean = sum / n
        let variance = max(0, (sumSq - n * mean * mean) / (n - 1))
        return WindowMetrics(
            beats: w.count, meanMs: mean, cv: variance.squareRoot() / mean,
            rmssd: (ssd / (n - 1)).squareRoot(), irregularFraction: Double(irregular) / (n - 1))
    }

    /// Entropy of the last 30 s of intervals. Worked out only when the cheaper measures already agree.
    private func windowCOSEn() -> Double? { Stats.cosen(window.active.map(\.ms)) }

    /// AF is irregularly irregular. Bigeminy/trigeminy repeat: each interval matches the one
    /// 2–4 beats earlier. Returns the best match share over those lags.
    private func repeatingPatternFraction() -> Double {
        let w = Array(window.active.map(\.ms))
        var best = 0.0
        for lag in 2...4 where w.count > lag + 4 {
            var match = 0
            for i in lag..<w.count where abs(w[i] - w[i - lag]) / w[i] < 0.08 { match += 1 }
            best = max(best, Double(match) / Double(w.count - lag))
        }
        return best
    }

    private mutating func confirmEpisode(at t: Double) -> [DetectorEvent] {
        let fallback = (irregularSince ?? t) - config.afibWindowSeconds
        var start = candidateOnset ?? fallback
        if let first = firstBeat { start = max(start, first) }
        let inProgress = firstBeat.map { start - $0 < 120 } ?? false
        let e = AFibEpisode(start: start, confirmedAt: t, end: nil, inProgressAtRecordingStart: inProgress)
        episode = e
        episodeMinutes = [:]
        for s in recent.active where s.t >= start { addToEpisode(s) }
        longNoticeSent = false
        candidateEnd = nil
        // Extra beats inside the episode were AF, not ectopy.
        pacs.removeAll { $0.t >= start }
        extras.removeAll { $0.t >= start }
        cueStreak = 0
        cueGiven = false
        cueOffStreak = 0
        lastCueMinute = nil
        cueAt = nil
        resetClassifier()
        resetIrregularRun()
        lowRateSince = nil

        var ev: [DetectorEvent] = [.afibOnset(e)]
        if !inProgress {
            let dur = Int(t - start)
            let m = windowMetrics()
            let rule = String(format: "Irregular for %.0f s: CV %.2f, RMSSD %.0f%% of the interval, %.0f%% of changes irregular, entropy %.1f",
                              config.afibSustainSeconds, m.cv, 100 * m.rmssd / max(1, m.meanMs), 100 * m.irregularFraction,
                              windowCOSEn() ?? 0)
            ev += raise(.afibOnset, at: t, reason: "Irregular rhythm for \(dur) s (onset \(clock(start)))", rule: rule)
        }
        return ev
    }

    private mutating func addToEpisode(_ s: RRInterval) {
        let minute = Int(s.t / 60)
        episodeMinutes[minute, default: MinuteBin()].sumMs += s.ms
        episodeMinutes[minute, default: MinuteBin()].sumSq += s.ms * s.ms
        episodeMinutes[minute, default: MinuteBin()].beats += 1
    }

    /// Once a minute in AFib: is the rate climbing (the last 5 minutes against 15–40 minutes earlier)
    /// while the intervals tighten (their spread in ms)? Held `conversionCueMinutes`, that's the cue,
    /// given once until it has lapsed for 10 minutes. Before conversions the rate rose 24–53 bpm and the
    /// spread fell to 0.6–0.75 of before (Dec 7, 13, 15), with CV unchanged.
    private mutating func checkConversionCue(at t: Double) -> [DetectorEvent] {
        let minute = Int(t / 60)
        guard minute != lastCueMinute else { return [] }
        lastCueMinute = minute
        func pooled(_ range: ClosedRange<Int>) -> (bpm: Double, sd: Double, minutes: Int)? {
            let bins = range.compactMap { episodeMinutes[$0] }.filter { $0.beats >= 20 }
            let n = Double(bins.reduce(0) { $0 + $1.beats })
            guard n > 0 else { return nil }
            let sum = bins.reduce(0) { $0 + $1.sumMs }, sq = bins.reduce(0) { $0 + $1.sumSq }
            let mean = sum / n
            return (60_000 / mean, (max(0, sq / n - mean * mean)).squareRoot(), bins.count)
        }
        guard let last = pooled((minute - 5)...(minute - 1)), last.minutes >= 4,
              let before = pooled((minute - 40)...(minute - 15)), before.minutes >= 10, before.sd > 0 else {
            cueStreak = 0
            return []
        }
        let rise = last.bpm - before.bpm, ratio = last.sd / before.sd
        guard rise >= config.conversionCueRiseBpm, ratio <= config.conversionCueSpreadRatio else {
            cueStreak = 0
            cueOffStreak += 1
            if cueOffStreak >= 10 { cueGiven = false }
            return []
        }
        cueOffStreak = 0
        cueStreak += 1
        guard cueStreak >= config.conversionCueMinutes, !cueGiven else { return [] }
        cueGiven = true
        cueAt = t
        return [.conversionCue(t: t, riseBpm: rise, spreadRatio: ratio)]
    }

    // MARK: - Surge then rebound (logged only)

    /// Outside AFib: the last 10 beats' rate 25% above the median of the 2 minutes before, then within a
    /// minute the last 5 clean beats' rate under 90% of that median, or one interval 1.5 times it that
    /// isn't next to an extra beat (a pause after an extra beat is no rebound).
    private mutating func trackSurge(_ s: RRInterval) -> [DetectorEvent] {
        if let sg = surge {
            guard s.t - sg.t <= 60 else {
                surge = nil
                return []
            }
            let clean = nnLog.suffix(12).filter { !isIrregularBeat(at: $0.t, ms: $0.ms) }.suffix(5).map(\.ms)
            let low = clean.count == 5 ? 60_000 / Stats.mean(clean) : nil
            let nearExtra = irregularBeats.contains { abs($0 - s.t) < 2.5 }
            let baseBpm = 60_000 / sg.baseMs
            if (low.map { $0 <= 0.9 * baseBpm } ?? false) || (s.ms >= 1.5 * sg.baseMs && !nearExtra) {
                surge = nil
                lastSurgeLogged = s.t
                return [.surgeRebound(t: s.t, baselineBpm: baseBpm, peakBpm: sg.peakBpm, lowBpm: min(low ?? 999, 60_000 / s.ms))]
            }
            return []
        }
        guard s.t - lastSurgeLogged > 120, nnLog.count >= 80 else { return [] }
        let base = nnLog.filter { $0.t >= s.t - 130 && $0.t < s.t - 10 && $0.clean }.map(\.ms)
        guard base.count >= 60 else { return [] }
        let baseMs = Stats.median(base)
        let peakBpm = 60_000 / Stats.mean(nnLog.suffix(10).map(\.ms))
        if peakBpm >= 1.25 * 60_000 / baseMs { surge = (s.t, baseMs, peakBpm) }
        return []
    }

    /// The interval ending at `t` is an extra beat's, or starts at one (the interval after it).
    private func isIrregularBeat(at t: Double, ms: Double) -> Bool {
        nearIrregular(t) || nearIrregular(t - ms / 1000)
    }

    /// `irregularBeats` is kept in time order, so a lookup is a binary search.
    private func nearIrregular(_ t: Double) -> Bool {
        var lo = 0, hi = irregularBeats.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if irregularBeats[mid] < t - 0.005 { lo = mid + 1 } else { hi = mid }
        }
        return lo < irregularBeats.count && irregularBeats[lo] < t + 0.005
    }

    private mutating func insertIrregular(_ t: Double) {
        var i = irregularBeats.count
        while i > 0, irregularBeats[i - 1] > t { i -= 1 }
        irregularBeats.insert(t, at: i)
    }

    // MARK: - HRV

    /// HRV from `a` to `b` from clean intervals only: extra beats, the interval after each, noise and
    /// AFib are left out (AFib's beat-to-beat swings would read as huge HRV).
    public func hrv(from a: Double, to b: Double) -> HRVReading {
        let span = nnLog.filter { $0.t >= a && $0.t <= b }
        let clean = span.filter { $0.clean && !isIrregularBeat(at: $0.t, ms: $0.ms) }.map(\.ms)
        var r = HRVReading(start: a, end: b, beats: clean.count, excluded: span.count - clean.count,
                           duringAFib: span.contains { $0.inAF })
        guard clean.count >= 2 else { return r }
        r.meanBpm = 60_000 / Stats.mean(clean)
        r.sdnnMs = Stats.standardDeviation(clean)
        // Successive differences only between intervals that follow each other: a left-out beat leaves a gap.
        let d = Stats.adjacentDifferences(span.filter { $0.clean && !isIrregularBeat(at: $0.t, ms: $0.ms) }.map { ($0.t, $0.ms) })
        r.rmssdMs = Stats.rmssd(differences: d)
        if !d.isEmpty { r.pnn50 = Double(d.filter { abs($0) > 50 }.count) / Double(d.count) }
        return r
    }

    // MARK: - Vagal monitoring (logged only)

    /// Clean intervals from `a` to `b`, or nil if any of it was in possible AFib.
    private func cleanNN(from a: Double, to b: Double) -> [(t: Double, ms: Double)]? {
        let span = nnLog.filter { $0.t > a && $0.t <= b }
        if span.contains(where: { $0.inAF }) { return nil }
        return span.filter { $0.clean && !isIrregularBeat(at: $0.t, ms: $0.ms) }.map { ($0.t, $0.ms) }
    }

    /// RMSSD over the 60 s ending at `e`, from at least 30 successive differences between clean beats.
    private func rmssd60(endingAt e: Double) -> (ms: Double, pairs: Int, meanBpm: Double)? {
        guard let beats = cleanNN(from: e - 60, to: e) else { return nil }
        let d = Stats.adjacentDifferences(beats)
        guard d.count >= 30, let r = Stats.rmssd(differences: d) else { return nil }
        return (r, d.count, 60_000 / Stats.mean(beats.map(\.ms)))
    }

    /// High-frequency power over the 5 minutes ending at `e`, from at least 2 minutes and 90 clean beats.
    private func hfPower(endingAt e: Double) -> Double? {
        guard let beats = cleanNN(from: e - 300, to: e), beats.count >= 90,
              let first = beats.first, let last = beats.last, last.t - first.t >= 120 else { return nil }
        return Stats.bandPower(times: beats.map(\.t), values: beats.map(\.ms))
    }

    /// After each beat: the minute's measures once a minute is over (from beats a few seconds old, since
    /// an extra beat is only known a beat or two later), dips, and whatever has waited long enough.
    private mutating func vagalChecks() -> [DetectorEvent] {
        guard let now = lastBeat else { return [] }
        let minute = Int(((now - 3) / 60).rounded(.down))
        if let last = lastVagalMinute, minute > last {
            logVagalMinute(minute)
        }
        lastVagalMinute = minute
        checkVagalDips()
        return releaseVagal(now: now)
    }

    private mutating func logVagalMinute(_ minute: Int) {
        let end = Double(minute) * 60
        guard let r = rmssd60(endingAt: end) else {
            riseStreak = 0
            return
        }
        let before = rmssdMinutes.filter { $0.minute >= minute - 30 && $0.minute < minute }.map(\.ms)
        let baseline = before.count >= 10 ? Stats.median(before) : nil
        rmssdMinutes.append((minute, r.ms))
        rmssdMinutes.removeAll { $0.minute < minute - 30 }
        heldVagal.append(.vagalMinute(t: end, VagalMinute(rmssdMs: r.ms, hfMs2: hfPower(endingAt: end), meanBpm: r.meanBpm,
                                                          baselineRmssdMs: baseline, pairs: r.pairs)))
        if let b = baseline, r.ms >= config.vagalRiseRatio * b {
            riseStreak += 1
            if riseStreak >= 2, end - lastRiseAt >= 900 {
                lastRiseAt = end
                heldVagal.append(.vagalRise(t: end, rmssdMs: r.ms, baselineMs: b))
            }
        } else {
            riseStreak = 0
        }
    }

    /// Asleep, outside AFib: an interval at least 1/(1 − 25%) of the usual (the median of up to 12 clean
    /// intervals in the 30 s before, at least 80% of the 5-minute median, the rhythm not irregular) reached within 3
    /// beats of the usual rate, straight on from clean beats
    /// with no extra beat among them (a pause after an extra beat is no dip). One per drop: the next needs
    /// the rate back within 10% and 30 s.
    private mutating func checkVagalDips() {
        guard nnLog.count >= 16 else { return }
        // Only beats not checked yet (newest last), up to two beats ago so their neighbours are classified.
        var first = nnLog.count - 2
        while first > 3, nnLog[first - 1].t > dipCheckedThrough { first -= 1 }
        guard first <= nnLog.count - 3 else { return }
        for k in first...(nnLog.count - 3) {
            dipCheckedThrough = nnLog[k].t
            let c = nnLog[k]
            guard asleep, c.clean else { continue }
            if !dipRecovered {
                if c.ms <= 1.1 * dipRefMs { dipRecovered = true }
                continue
            }
            // Cheap first: a dip needs this interval at least 1.21 times one of the three before (1/0.75
            // of the usual against 1.1 of it), so most beats stop here.
            guard c.ms >= 1.2 * min(nnLog[k - 1].ms, nnLog[k - 2].ms, nnLog[k - 3].ms) else { continue }
            let usual = nnLog[(k - min(k, 40))..<(k - 2)].filter { $0.t >= c.t - 30 && $0.clean }
                .filter { !isIrregularBeat(at: $0.t, ms: $0.ms) }
            guard usual.count >= 8 else { continue }
            let ref = Stats.median(usual.suffix(12).map(\.ms))
            guard c.ms >= ref / (1 - config.vagalDipPercent / 100), c.t - lastDipAt >= 30,
                  !isIrregularBeat(at: c.t, ms: c.ms) else { continue }
            let run = Array(nnLog[(k - 3)...k])
            guard Stats.adjacentDifferences(run.map { ($0.t, $0.ms) }).count == 3,
                  run.dropLast().allSatisfy({ $0.clean && !isIrregularBeat(at: $0.t, ms: $0.ms) }),
                  run.dropLast().contains(where: { $0.ms <= 1.1 * ref }) else { continue }
            // From about the usual rate of the last 5 minutes, in a regular rhythm: the end of a fast run is
            // no vagal dip (Dec 19, 00:20: 152 to 106 bpm as AFib began, a minute before it was confirmed).
            guard irregularSince == nil else { continue }
            let recentUsual = nnLog[..<k].filter { $0.t >= c.t - 300 && $0.t < c.t - 30 && $0.clean }
                .filter { !isIrregularBeat(at: $0.t, ms: $0.ms) }
            if recentUsual.count >= 60, ref < 0.8 * Stats.median(recentUsual.map(\.ms)) { continue }
            lastDipAt = c.t
            dipRecovered = false
            dipRefMs = ref
            heldVagal.append(.vagalDip(t: c.t, fromBpm: 60_000 / ref, toBpm: 60_000 / c.ms))
        }
    }

    /// Hands on vagal events that have waited long enough with no AFib building, and drops any inside an
    /// episode (a minute's measures, if any of their 60 s was).
    private mutating func releaseVagal(now: Double, all: Bool = false) -> [DetectorEvent] {
        guard let oldest = heldVagal.first, all || now - oldest.t >= Self.vagalHoldSeconds else { return [] }
        var spans = recentEpisodeSpans
        if let ep = episode { spans.append(ep.start...Double.greatestFiniteMagnitude) }
        let settled = all || irregularSince == nil
        var out: [DetectorEvent] = [], keep: [DetectorEvent] = []
        for e in heldVagal {
            let covers: ClosedRange<Double> = if case .vagalMinute(let t, _) = e { (t - 60)...t } else { e.t...e.t }
            if spans.contains(where: { $0.overlaps(covers) }) { continue }
            if settled, all || now - e.t >= Self.vagalHoldSeconds { out.append(e) } else { keep.append(e) }
        }
        heldVagal = keep
        return out
    }

    /// Vagal measures still waiting at the end of a recording.
    public mutating func flushHeldLogs() -> [DetectorEvent] {
        releaseVagal(now: lastBeat ?? 0, all: true)
    }

    private mutating func finishEpisode(at end: Double, pWaveShare: Double? = nil) -> AFibEpisode {
        var e = episode!
        e.end = end
        recentEpisodeSpans.append(e.start...max(e.start, end))
        recentEpisodeSpans.removeAll { $0.upperBound < end - 3600 }
        e.pWaveShareAtEnd = pWaveShare
        let endMinute = Int(end / 60)
        let bins = episodeMinutes.filter { $0.key < endMinute && $0.value.beats >= 10 }
        let totalMs = bins.values.reduce(0) { $0 + $1.sumMs }
        let totalBeats = bins.values.reduce(0) { $0 + $1.beats }
        if totalBeats > 0 { e.meanBpm = 60_000 * Double(totalBeats) / totalMs }
        e.maxBpm = bins.values.map { 60_000 * Double($0.beats) / $0.sumMs }.max()
        func meanBpm(_ range: Range<Int>) -> Double? {
            let b = bins.filter { range.contains($0.key) }.values
            let beats = b.reduce(0) { $0 + $1.beats }
            guard beats > 0 else { return nil }
            return 60_000 * Double(beats) / b.reduce(0) { $0 + $1.sumMs }
        }
        if let late = meanBpm((endMinute - 10)..<endMinute), let before = meanBpm((endMinute - 40)..<(endMinute - 15)) {
            e.rateRiseBeforeEndBpm = late - before
        }
        episode = nil
        episodeMinutes = [:]
        candidateEnd = nil
        candidateOnset = nil
        irregularSince = nil
        regularStreak = config.onsetRegularStreak
        resetClassifier()
        return e
    }

    private mutating func trackIrregularRun(irregular: Bool, s: RRInterval, p: RRInterval) -> [DetectorEvent] {
        var ev: [DetectorEvent] = []
        if irregular {
            if runStart == nil {
                runStart = p.t
                runChanges = 0
            }
            runChanges += 1
            runRegularGap = 0
            runLast = s.t
            if !runAlarmed, let start = runStart, runChanges >= config.irregularRunMinBeats,
               runLast - start >= config.irregularRunSeconds {
                runLong = true
                // Handling the strap makes it invent and skip beats. Hold the alarm while movement swamps
                // the ECG; each further irregular beat looks again, so a run that goes on alarms as soon
                // as its last few seconds are readable. Possible AFib alarms regardless.
                let swamped = ecgSwamped(from: max(start, runLast - config.irregularRunSeconds), to: runLast)
                runAlarmed = !swamped
                // Only meaningful against an established sinus rhythm (not when a recording starts in AF).
                if config.burstEnabled, baseline.count >= config.baselineWarmupBeats {
                    ev += raise(.burst, at: s.t, reason: String(format: "Irregular run %.0f s", runLast - start), ecgSwamped: swamped,
                                rule: "\(config.irregularRunMinBeats) irregular beat-to-beat changes over \(Int(config.irregularRunSeconds)) s or more")
                }
            }
        } else if let start = runStart {
            runRegularGap += 1
            if runRegularGap > 1 {
                if runLong { ev.append(.irregularRun(start: start, end: runLast, changes: runChanges)) }
                resetIrregularRun()
            }
        }
        return ev
    }

    private mutating func resetIrregularRun() {
        runStart = nil
        runChanges = 0
        runRegularGap = 0
        runLong = false
        runAlarmed = false
    }

    /// Movement swamps the ECG over this stretch (strap clock). False without an ECG lined up.
    private func ecgSwamped(from a: Double, to b: Double) -> Bool {
        guard let from = ecgTime(a), let to = ecgTime(b) else { return false }
        let beats = recent.active.filter { $0.t >= a - 0.5 && $0.t <= b + 0.5 }.compactMap { ecgTime($0.t) }
        return ecg.isSwamped(from: from, to: to, beats: beats)
    }

    private mutating func trackLowRate(s: RRInterval, meanMs: Double) -> [DetectorEvent] {
        guard meanMs > 0 else { return [] }
        let bpm = 60_000 / meanMs
        if bpm < config.lowRateBpm {
            if lowRateSince == nil { lowRateSince = s.t }
            if !lowRateLogged, let since = lowRateSince, s.t - since >= config.lowRateSeconds {
                lowRateLogged = true
                var ev: [DetectorEvent] = [.lowRate(t: s.t, since: since, bpm: bpm)]
                if config.lowRateAlarmEnabled {
                    ev += raise(.lowRate, at: s.t, reason: String(format: "Heart rate %.0f for %.0f min", bpm, (s.t - since) / 60))
                }
                return ev
            }
        } else if bpm >= config.lowRateBpm + 2 {
            lowRateSince = nil
            lowRateLogged = false
        }
        return []
    }

    // MARK: - Beat classification

    private mutating func classifyStep(_ s: RRInterval) -> [DetectorEvent] {
        guard let c = cur else {
            cur = s
            curAfterArtifact = afterArtifact
            afterArtifact = false
            return []
        }
        let (cls, ev) = classify(cur: c, next: s)
        prev = c
        prevClass = cls
        cur = s
        curAfterArtifact = afterArtifact
        afterArtifact = false
        return ev
    }

    private mutating func classify(cur c: RRInterval, next n: RRInterval) -> (BeatClass, [DetectorEvent]) {
        var ev: [DetectorEvent] = []
        guard baseline.count >= config.baselineWarmupBeats, let base = baseline.median else {
            // Learn the baseline only from steady rhythm, never from AF.
            if let p = prev, abs(c.ms - p.ms) / p.ms < 0.15, abs(n.ms - c.ms) / c.ms < 0.15,
               windowMetrics().irregularFraction < 0.3 {
                baseline.add(c.ms)
            }
            return (.unknown, ev)
        }
        if curAfterArtifact {
            runBuffer = []
            return (.unknown, ev)
        }
        // After a wide beat the strap missed (a probable PVC) the interval runs from that beat, so it
        // can't say whether this one is early (Dec 10, 03:56:20: a normal beat 347 ms after a late PVC,
        // right on time for the rhythm).
        if let p = prev, ecgFoundWide.contains(p.t) {
            runBuffer = []
            return (.postEctopic, ev)
        }

        let p = config.prematurity
        let prevMs = prev?.ms ?? base
        // A hidden beat splits its interval in two, so the local rhythm is half of it.
        let prevRef = prevClass == .hidden ? prevMs / 2 : prevMs
        let inRun = !runBuffer.isEmpty

        // Hidden extra beat: one interval about twice the local rhythm.
        if !inRun {
            let ref = Stats.median3(prevRef, n.ms, base)
            let ratio = c.ms / ref
            let hiddenRange = config.hiddenBeatMinRatio...config.hiddenBeatMaxRatio
            let neighborsSteady = abs(prevRef - n.ms) <= 0.25 * ref || hiddenRange.contains(n.ms / ref) || prevClass == .hidden
            if hiddenRange.contains(ratio), neighborsSteady {
                let beat = EctopicBeat(
                    t: c.t - c.ms / 2000, kind: .hiddenBeat, shape: .doubled, rrMs: c.ms, prevMs: prevMs,
                    nextMs: n.ms, baselineMs: base, runIndex: 1, runLength: 1)
                ev += registerEctopic(beat, at: n.t)
                rejectBuffer = []
                return (.hidden, ev)
            }
        }

        // Premature beat: clearly short, abruptly so, then a return to a longer interval.
        let short = c.ms <= (1 - p) * base
        let abrupt = inRun || c.ms <= (1 - p / 2) * prevRef
        if short && abrupt {
            if n.ms <= (1 - p) * base {
                if runBuffer.isEmpty { runPrevMs = prevMs }
                runBuffer.append(c)
                if runBuffer.count >= config.maxRunBeats {
                    // Too long to be a run of extra beats: the rate itself changed.
                    baseline.reset(with: runBuffer.map(\.ms))
                    runBuffer = []
                    ev.append(.rateChange(t: c.t, baselineMs: baseline.median ?? c.ms))
                    return (.other, ev)
                }
                return (.pendingRun, ev)
            }
            if n.ms >= c.ms * (1 + p / 2) {
                let run = runBuffer + [c]
                if run.count == 2, ecgShowsOneExtraBeat(first: run[0], second: run[1]) {
                    let beat = EctopicBeat(
                        t: run[0].t, kind: .pac, shape: .earlyThenNormal, rrMs: run[0].ms, prevMs: runPrevMs,
                        nextMs: run[1].ms, baselineMs: base, runIndex: 1, runLength: 1)
                    ev += registerEctopic(beat, at: n.t)
                    runBuffer = []
                    rejectBuffer = []
                    return (.premature, ev)
                }
                let shape: EctopicShape = run.count == 1 ? .premature : (run.count == 2 ? .couplet : .run)
                for (i, b) in run.enumerated() {
                    let beat = EctopicBeat(
                        t: b.t, kind: .pac, shape: shape, rrMs: b.ms,
                        prevMs: i == 0 ? (inRun ? runPrevMs : prevMs) : run[i - 1].ms,
                        nextMs: i == run.count - 1 ? n.ms : run[i + 1].ms,
                        baselineMs: base, runIndex: i + 1, runLength: run.count)
                    ev += registerEctopic(beat, at: n.t)
                }
                runBuffer = []
                rejectBuffer = []
                return (.premature, ev)
            }
        }
        runBuffer = []

        // Mildly early beat followed by a clear compensatory pause.
        let pc = config.compensatoryPrematurity
        if c.ms <= (1 - pc) * base, c.ms <= (1 - pc) * prevRef, n.ms >= config.compensatoryPauseRatio * base {
            let beat = EctopicBeat(
                t: c.t, kind: .pac, shape: .compensatory, rrMs: c.ms, prevMs: prevMs,
                nextMs: n.ms, baselineMs: base, runIndex: 1, runLength: 1)
            ev += registerEctopic(beat, at: n.t)
            rejectBuffer = []
            return (.premature, ev)
        }

        if c.ms >= config.pauseMs { ev += pauseCandidate(t: c.t, ms: c.ms) }

        // An extra beat with no pause after it leaves the strap's interval about normal, and the
        // strap may not report the beat at all. With ECG streaming, look for one inside.
        if c.ms < config.pauseMs, let found = ecgBeatBetween(c) {
            var beat = EctopicBeat(
                t: found.t, kind: .hiddenBeat, shape: .betweenBeats, rrMs: c.ms, prevMs: prevMs,
                nextMs: n.ms, baselineMs: base, runIndex: 1, runLength: 1)
            // A real one squeezed in delays the next beat (Dec 10–11, 23:18:33: the interval 12% longer
            // than its neighbours; Dec 10, 05:04: 18%). One that leaves the rhythm untouched is movement
            // (Dec 17, 22:41: arm movement on a phone call, within 1.4%). Moving, it takes a clearer delay.
            beat.moving = moving(at: found.t)
            if c.ms < (beat.moving ? Self.squeezedInDelayMoving : Self.squeezedInDelay) * (prevMs + n.ms) / 2 {
                beat.check = .artifact
                beat.couplingMs = (found.t - (c.t - c.ms / 1000)) * 1000
                ev.append(.ectopicRuledOut(beat))
                rejectBuffer = []
                return (.other, ev)
            }
            beat.couplingMs = (found.t - (c.t - c.ms / 1000)) * 1000
            beat.ecgOffset = found.offset
            beat.ecgShape = switch found.shape {
            case .normal: "normal"
            case .different: "different"
            case .unknown: "unknown"
            }
            ev += registerEctopic(beat, at: n.t, verdict: .confirmed)
            rejectBuffer = []
            return (.other, ev)
        }

        if prevClass == .premature { return (.postEctopic, ev) }
        if abs(c.ms - base) <= config.normalTolerance * base {
            baseline.add(c.ms)
            rejectBuffer = []
            return (.normal, ev)
        }
        rejectBuffer.append(c.ms)
        if rejectBuffer.count >= config.rateChangeReseedBeats {
            if Stats.cv(rejectBuffer) < 0.06 {
                baseline.reset(with: rejectBuffer)
                rejectBuffer = []
                ev.append(.rateChange(t: c.t, baselineMs: baseline.median ?? c.ms))
            } else {
                rejectBuffer.removeFirst()
            }
        }
        return (.other, ev)
    }

    private mutating func clearLookahead() {
        prev = nil
        prevClass = .unknown
        cur = nil
        runBuffer = []
        afterArtifact = false
        curAfterArtifact = false
    }

    private mutating func resetClassifier() {
        baseline.reset()
        prev = nil
        prevClass = .unknown
        cur = nil
        runBuffer = []
        rejectBuffer = []
        afterArtifact = false
        curAfterArtifact = false
    }

    /// Data was lost: nothing on either side of the gap can be compared.
    private mutating func discontinuity() {
        prev = nil
        prevClass = .unknown
        cur = nil
        runBuffer = []
        lastValid = nil
        window.removeAll()
        irregularSince = nil
        candidateEnd = nil
        resetIrregularRun()
    }

    // MARK: - Alarms

    private mutating func registerEctopic(_ found: EctopicBeat, at now: Double, verdict: BeatVerdict? = nil) -> [DetectorEvent] {
        var beat = found
        var verdict = verdict
        // Out of HRV, whatever the ECG says about it: the beat and (for a doubled interval) its end.
        insertIrregular(found.t)
        if found.shape == .doubled { insertIrregular(found.t + found.rrMs / 2000) }
        if let first = irregularBeats.first, first < now - 1500 { irregularBeats.removeAll { $0 < now - 1200 } }
        if foundInECG(beat.t) {
            guard !ecgCounted.contains(beat.t) else { return [] }
            ecgCounted.append(beat.t)
            // Only the ECG showed it. Shaped like the normal beats it's an early beat (PAC) the strap
            // missed; otherwise a probable PVC, like the hidden beats.
            let shape: ECGWindow.Shape = ecgFoundWide.contains(beat.t) ? .different : ecgShape(at: beat.t)
            beat.strapMissed = true
            beat.kind = shape == .normal ? .pac : .hiddenBeat
            beat.couplingMs = beat.rrMs
            beat.ecgOffset = offset(at: beat.t)
            beat.ecgShape = switch shape {
            case .normal: "normal"
            case .different: "different"
            case .unknown: "unknown"
            }
            verdict = .confirmed
        }
        beat.moving = moving(at: beat.t)
        switch verdict ?? ecgVerdict(for: beat) {
        case .refuted: return [.ectopicRuledOut(beat)]
        case .confirmed:
            beat.check = .ecgConfirmed
            beat.confidence = .confirmed
        case .noECG:
            beat.check = .noECG
            beat.confidence = .unconfirmed
        case .unreadable:
            beat.check = .ecgUnreadable
            // A doubled interval the ECG can't check is as likely a beat the strap dropped while you
            // moved: logged, not counted.
            guard beat.kind == .pac else { return [.ectopic(beat)] }
            // An early one counts on its timing alone (Dec 20, 11:57: six beats at 510 ms against
            // 1,120 ms were dropped while the counters read 0), unless the rhythm carried on untouched:
            // the next beat landing two normal intervals after the one before is movement.
            if beat.runLength == 1, landsOnSchedule(beat) {
                beat.check = .artifact
                return [.ectopicRuledOut(beat)]
            }
            beat.confidence = .unconfirmed
        }
        var ev: [DetectorEvent] = [.ectopic(beat)]
        let coupling = beat.couplingPercent
        let confidence = beat.confidence
        extras.append((beat.t, beat.kind, coupling, confidence))
        if beat.kind == .pac {
            // A very early one counts more: the beats that set off AFib came at 45–50% of the interval before.
            pacs.append((beat.t, coupling < config.veryEarlyCouplingPercent ? config.veryEarlyWeight : 1, coupling, confidence))
        }
        pacs.removeAll { $0.t < now - 3600 }
        extras.removeAll { $0.t < now - 3600 }

        if beat.kind == .pac {
            func describe(_ list: [PACRecord], within: String) -> (count: Double, reason: String, beats: [AlarmBeat]) {
                let veryEarly = list.filter { $0.weight > 1 }.count
                let unconfirmed = list.filter { $0.confidence == .unconfirmed }.count
                let reason = "\(list.count) early beats in \(within)" + (veryEarly > 0 ? ", \(veryEarly) very early" : "")
                    + (unconfirmed > 0 ? ", \(unconfirmed) unconfirmed" : "")
                return (list.reduce(0) { $0 + $1.weight }, reason,
                        list.map { AlarmBeat(t: $0.t, kind: .pac, couplingPercent: $0.coupling, confidence: $0.confidence) })
            }
            let weighting = String(format: " (one sooner than %.0f%% of the interval before counts %.1f)",
                                   config.veryEarlyCouplingPercent, config.veryEarlyWeight)
            let burst = describe(pacs.filter { $0.t > beat.t - config.burstWindowSeconds }, within: "\(Int(config.burstWindowSeconds)) s")
            let early = describe(pacs.filter { $0.t > beat.t - config.earlyWarningWindowSeconds },
                                 within: "\(Int(config.earlyWarningWindowSeconds / 60)) min")
            if config.burstEnabled, burst.count >= Double(config.burstCount) {
                ev += raise(.burst, at: now, reason: burst.reason,
                            rule: "\(config.burstCount) early beats within \(Int(config.burstWindowSeconds)) s" + weighting, beats: burst.beats)
            } else if config.earlyWarningEnabled, early.count >= Double(config.earlyWarningCount) {
                ev += raise(.earlyWarning, at: now, reason: early.reason,
                            rule: "\(config.earlyWarningCount) early beats within \(Int(config.earlyWarningWindowSeconds / 60)) min" + weighting,
                            beats: early.beats)
            }
        }
        let dense = extras.filter { $0.t > beat.t - config.denseBurstWindowSeconds }
        if config.denseBurstEnabled, dense.count >= config.denseBurstCount {
            ev += raise(.denseBurst, at: now, reason: "\(dense.count) extra beats in \(Int(config.denseBurstWindowSeconds / 60)) min",
                        rule: "\(config.denseBurstCount) extra beats of any kind within \(Int(config.denseBurstWindowSeconds / 60)) min",
                        beats: dense.map { AlarmBeat(t: $0.t, kind: $0.kind, couplingPercent: $0.coupling, confidence: $0.confidence) })
        }
        return ev
    }

    /// The early interval and the next together come to about two normal intervals: the beat after
    /// landed where it would have anyway.
    private func landsOnSchedule(_ beat: EctopicBeat) -> Bool {
        let twoBeats = 2 * beat.baselineMs
        return abs(beat.rrMs + beat.nextMs - twoBeats) <= config.unconfirmedOnScheduleTolerance * twoBeats
    }

    private mutating func raise(_ kind: AlarmKind, at t: Double, reason: String, ecgSwamped: Bool = false,
                                rule: String? = nil, beats: [AlarmBeat]? = nil) -> [DetectorEvent] {
        let hr: Double? = {
            let beats = recent.active.filter { $0.t >= t - 10 }
            return beats.isEmpty ? nil : 60_000 / Stats.mean(beats.map(\.ms))
        }()
        let activity = motion.activity(at: t)
        let trigger = AlarmTrigger(t: t, kind: kind, reason: reason, heartRateBpm: hr, recentRR: Array(recent.active),
                                   activity: activity, rule: rule, beats: beats)
        let gated = kind != .afibOnset && kind != .signalLost
        // Log at most one held or extending trigger per alarm kind per minute.
        func limited(_ e: DetectorEvent) -> [DetectorEvent] {
            if let last = lastSuppressionLogged[kind], t - last < 60 { return [] }
            lastSuppressionLogged[kind] = t
            return [e]
        }
        if gated, !config.quietWindow.contains(t, timeZone: timeZone) {
            return limited(.alarmSuppressed(trigger, .outsideQuietWindow))
        }
        if ecgSwamped { return limited(.alarmSuppressed(trigger, .ecgUnreadable)) }
        // Heart alarms sound until stopped. A lost signal always gets its own alarm (and gives way to a
        // heart alarm), and a low rate only chimes.
        guard kind != .signalLost, kind != .lowRate else { return [.alarm(trigger)] }
        if let s = sounding, let d = assumedAlarmSeconds, t - s.since >= d { sounding = nil }
        if let s = sounding {
            // Already sounding: the trigger keeps it going. A more urgent one takes it over.
            guard kind.severity > s.severity else { return limited(.alarmExtended(trigger)) }
            sounding = (s.since, kind.severity)
            return [.alarm(trigger)]
        }
        // No cooldown. Asleep, every trigger sounds the alarm, unless you're already up and walking,
        // which is what the alarm asks for: then the app vibrates once.
        if asleep, activity == .walking { return limited(.alarmSuppressed(trigger, .walking)) }
        sounding = (t, kind.severity)
        return [.alarm(trigger)]
    }

    private mutating func raiseSignalLost(at t: Double, lastBeat: Double) -> [DetectorEvent] {
        signalLost = true
        let ev: [DetectorEvent] = [.signalLost(t: t, lastBeat: lastBeat)]
        let gap = t - lastBeat
        let reason = gap < 120 ? String(format: "No data for %.0f s", gap) : String(format: "No data for %.0f min", gap / 60)
        return ev + raise(.signalLost, at: t, reason: reason,
                          rule: asleep && firstBeat != nil ? "No data for \(Int(config.signalLossSecondsAsleep)) s while asleep"
                              : "No data for \(Int(config.signalLossSeconds / 60)) min")
    }

    private func clock(_ t: Double) -> String {
        let f = DateFormatter()
        f.timeZone = timeZone
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: t))
    }
}
