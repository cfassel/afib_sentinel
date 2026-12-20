import Foundation
import Observation
import SentinelCore
import UIKit

/// One night of monitoring: strap → beat timestamps → recorder + detector → alarms and UI.
@Observable
final class NightSession {
    let ble: PolarH10Client
    let alarms: AlarmController
    let settings: SettingsStore
    /// Asleep, a heart alarm stops only once you've walked (Settings › Stopping an alarm).
    let walk = WalkCheck()

    private(set) var isRecording = false
    private(set) var startedAt: Date?
    private(set) var snapshot = DetectorSnapshot()
    private(set) var recentBeats: [RRInterval] = []      // last 5 minutes, for the tachogram
    private(set) var recentEvents: [EventRecord] = []    // newest first
    private(set) var notes: [EventRecord] = []           // tonight's notes, newest (by note time) first
    private(set) var activeAlarm: AlarmTrigger?
    private(set) var deviceHeartRate: Int?
    private(set) var sensorContact: Bool?
    private(set) var lastBeatAt: Date?
    private(set) var phoneBatteryWarning = false
    private(set) var demoRunning = false
    /// The session is a synthetic demo: no dead-man's switch, no wall-clock ticks, not resumed after relaunch.
    private(set) var isDemo = false
    private(set) var sessionInfo: SessionInfo?
    /// Asleep (alarms sound) or awake (alerts only vibrate). Can be switched while recording.
    private(set) var mode: SessionMode = .night
    /// A bedtime posture calibration under way (or just finished, for its sheet to show).
    private(set) var calibrator: PostureCalibrator?
    /// A 2-minute HRV check: when it started, and its reading once done.
    private(set) var hrvCheck: (start: Date, reading: HRVReading?)?
    static let hrvCheckSeconds: TimeInterval = 120

    /// The last few seconds of ECG for the live strip (redraws on its own; not observed).
    @ObservationIgnored let liveECG = LiveECG()
    @ObservationIgnored private var detector: RhythmDetector?
    @ObservationIgnored private var recorder: Recorder?
    @ObservationIgnored private var beatClock = BeatClock()
    @ObservationIgnored private var ecgClock = SensorClockMapper()
    @ObservationIgnored private var accClock = SensorClockMapper()
    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var lastSnapshotAt = Date.distantPast
    @ObservationIgnored private var pendingConversionRecords: [Double] = []
    @ObservationIgnored private var batteryWarned = false
    @ObservationIgnored private var demoTask: Task<Void, Never>?
    @ObservationIgnored private var demoECGTask: Task<Void, Never>?

    private static let activeSessionKey = "activeSession"

    init(ble: PolarH10Client, alarms: AlarmController, settings: SettingsStore) {
        self.ble = ble
        self.alarms = alarms
        self.settings = settings
        ble.onHeartRate = { [weak self] m, at in self?.receive(m, at: at) }
        ble.onECG = { [weak self] f, at in self?.receive(f, at: at) }
        ble.onACC = { [weak self] f, at in self?.receive(f, at: at) }
        ble.onLinkChange = { [weak self] link in self?.linkChanged(link) }
        alarms.onVolumeCheck = { [weak self] before, now in
            self?.log(EventRecord(t: Date().timeIntervalSince1970, type: "alarm_volume",
                                  detail: String(format: "before=%.0f%% now=%.0f%%", before * 100, now * 100)))
        }
        walk.onGoal = { [weak self] in self?.dismissAlarm(by: .walked) }
        walk.onUp = { [weak self] in self?.alarms.userIsWalking() }
        // Counting broke partway: the alarm screen shows its button, so no more repeat alarms.
        walk.onFail = { [weak self] in self?.alarms.walkGoal = 0 }
        alarms.onVolumeLowered = { [weak self] v in
            // Awake alerts don't use the volume.
            guard let self, self.isRecording, !self.isDemo, self.mode == .night else { return }
            self.log(EventRecord(t: Date().timeIntervalSince1970, type: "volume_low", detail: String(format: "volume=%.0f%%", v * 100)))
        }
        resumeIfNeeded()
    }

    // MARK: - Start / stop

    func start(mode: SessionMode = .night) {
        guard !isRecording else { return }
        self.mode = mode
        // Keeps the app running in the background; silent, and mixes with other apps' audio.
        alarms.startKeepAlive()
        if mode == .night, settings.app.overrideVolume, settings.app.bedtimeVolume { alarms.raiseVolumeForNight() }
        let rec = Recorder(device: ble.deviceName ?? ble.pairedName)
        rec.update { $0.mode = mode }
        begin(with: rec)
        log(EventRecord(t: Date().timeIntervalSince1970, type: "session_start",
                        detail: "device=\(ble.deviceName ?? "?") mode=\(mode.rawValue)"))
        ble.wantECG = settings.app.recordECG
        ble.wantACC = settings.app.recordACC
        ble.connectPaired()
        ble.refreshStreams()
    }

    func stop() {
        guard isRecording else { return }
        demoTask?.cancel()
        demoTask = nil
        demoECGTask?.cancel()
        demoECGTask = nil
        demoRunning = false
        isDemo = false
        // Vagal measures wait a few minutes in case AFib was building; log the last of them.
        if let held = detector?.flushHeldLogs() { for e in held { log(e.record) } }
        log(EventRecord(t: Date().timeIntervalSince1970, type: "session_end"))
        if let ep = detector?.currentEpisode {
            log(EventRecord(t: Date().timeIntervalSince1970, type: "afib_ongoing_at_end",
                            detail: String(format: "start=%.3f duration_s=%.0f", ep.start, Date().timeIntervalSince1970 - ep.start)))
        }
        for end in pendingConversionRecords { recorder?.saveConversionRecord(end: end) }
        pendingConversionRecords = []
        recorder?.finish()
        recorder = nil
        detector = nil
        isRecording = false
        startedAt = nil
        sessionInfo = nil
        tickTimer?.invalidate()
        tickTimer = nil
        walk.stop()
        alarms.stop()
        alarms.stopKeepAlive()
        alarms.restoreVolumeAfterNight()
        alarms.disarmDeadMansSwitch()
        activeAlarm = nil
        UserDefaults.standard.removeObject(forKey: Self.activeSessionKey)
        UIDevice.current.isBatteryMonitoringEnabled = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func begin(with rec: Recorder, demo: Bool = false) {
        isDemo = demo
        configureAlarms()
        recorder = rec
        sessionInfo = rec.info
        var d = RhythmDetector(config: detectorConfig(), timeZone: .current)
        d.arm(at: Date().timeIntervalSince1970)
        detector = d
        configureDetectorMode()
        beatClock.reset()
        ecgClock.reset()
        accClock.reset()
        recentBeats = []
        recentEvents = []
        notes = []
        liveECG.reset()
        snapshot = DetectorSnapshot()
        startedAt = rec.info.start
        isRecording = true
        batteryWarned = false
        phoneBatteryWarning = false
        if !demo { UserDefaults.standard.set(rec.info.id, forKey: Self.activeSessionKey) }
        UIDevice.current.isBatteryMonitoringEnabled = true
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if !demo { alarms.feedDeadMansSwitch() }
    }

    private func configureAlarms() {
        alarms.hapticOnly = mode == .day
        alarms.useAlarmKit = settings.app.useAlarmKit
        alarms.overrideVolume = settings.app.overrideVolume
        alarms.rampSeconds = settings.app.alarmRampSeconds
    }

    /// iOS may relaunch the app in the background (Bluetooth state restoration) after killing it.
    private func resumeIfNeeded() {
        guard let id = UserDefaults.standard.string(forKey: Self.activeSessionKey),
              let info = SessionStore.list().first(where: { $0.id == id }), info.end == nil else { return }
        mode = info.mode ?? .night
        begin(with: Recorder(resuming: info, device: info.device))
        log(EventRecord(t: Date().timeIntervalSince1970, type: "session_resumed", detail: "app was relaunched by iOS"))
        ble.wantECG = settings.app.recordECG
        ble.wantACC = settings.app.recordACC
        ble.connectPaired()
    }

    /// Asleep, the detector holds an alarm for one buzz when you're already up and walking, and an
    /// alarm sounds until stopped (triggers meanwhile extend it). Awake, alerts buzz for 2 minutes, so
    /// a trigger after that buzzes again even if the alert is still on screen.
    private func configureDetectorMode() {
        detector?.asleep = mode == .night
        detector?.assumedAlarmSeconds = mode == .day ? AlarmController.buzzFor : nil
        detector?.postureCalibration = settings.app.postureCalibration
    }

    // MARK: - Posture calibration

    /// Starts (or restarts) the guided calibration; the strap's accelerometer feeds it.
    func startCalibration() { calibrator = PostureCalibrator() }

    func endCalibration() { calibrator = nil }

    // MARK: - HRV check

    /// Two minutes sitting or lying still; the reading leaves out extra beats, noise and AFib.
    func startHRVCheck() { hrvCheck = (Date(), nil) }

    func endHRVCheck() { hrvCheck = nil }

    private func finishHRVCheckIfDue(now: Date) {
        guard let check = hrvCheck, check.reading == nil, let d = detector,
              now.timeIntervalSince(check.start) >= Self.hrvCheckSeconds else { return }
        let a = check.start.timeIntervalSince1970
        let r = d.hrv(from: a, to: a + Self.hrvCheckSeconds)
        hrvCheck = (check.start, r)
        var detail = "beats=\(r.beats) excluded=\(r.excluded)"
        if r.duringAFib { detail += " during_afib=true" }
        if let v = r.rmssdMs { detail += String(format: " rmssd_ms=%.0f", v) }
        if let v = r.sdnnMs { detail += String(format: " sdnn_ms=%.0f", v) }
        if let v = r.pnn50 { detail += String(format: " pnn50=%.0f%%", v * 100) }
        log(EventRecord(t: a, type: "hrv_check", heartRateBpm: r.meanBpm, detail: detail))
    }

    private func feedCalibration(times: [Double], samples: [PolarPMD.ACCSample]) {
        guard var c = calibrator, c.step != nil else { return }
        c.append(times: times, samples: samples)
        calibrator = c
        guard let result = c.calibration else { return }
        settings.app.postureCalibration = result
        detector?.postureCalibration = result
        log(EventRecord(t: result.t, type: "posture_calibration", detail: result.eventDetail))
    }

    /// The detector settings for this session. Alarms (asleep) and alerts (awake) come at any time
    /// of day: the hours in Settings only pick which mode the Record tab suggests.
    private func detectorConfig() -> DetectorConfig {
        var c = settings.detector
        c.quietWindow = .allDay
        return c
    }

    /// Switches between asleep (alarms sound) and awake (alerts only vibrate) while recording.
    /// Called from a tap, so the app is in front and may change the volume.
    func setMode(_ newMode: SessionMode) {
        guard isRecording, newMode != mode else { return }
        mode = newMode
        configureAlarms()
        detector?.config = detectorConfig()
        configureDetectorMode()
        if !isDemo {
            if newMode == .night, settings.app.overrideVolume, settings.app.bedtimeVolume {
                alarms.raiseVolumeForNight()
            } else if newMode == .day {
                alarms.restoreVolumeAfterNight()
            }
            // Swap a ringing system alarm for a vibrating notice, or back.
            alarms.disarmDeadMansSwitch()
            alarms.feedDeadMansSwitch()
        }
        recorder?.update { $0.mode = newMode }
        sessionInfo = recorder?.info
        log(EventRecord(t: Date().timeIntervalSince1970, type: "mode", subtype: newMode.rawValue,
                        detail: newMode == .day ? "awake: alerts vibrate only" : "asleep: alarms sound"))
    }

    // MARK: - User actions

    enum AlarmStop: String {
        /// The alarm's button (awake alerts, lost signal, or no step counting).
        case tap
        /// Walked the steps.
        case walked
        /// The button offered after `WalkCheck.escapeAfter` without reaching the steps.
        case escape
        /// Rolled off the right side or propped back up (position alarm).
        case rolled
    }

    func dismissAlarm(by how: AlarmStop = .tap) {
        guard let a = activeAlarm else { return }
        let now = Date().timeIntervalSince1970
        let steps = walk.steps
        let counted = walk.state == .counting
        walk.stop()
        alarms.stop()
        detector?.acknowledgeAlarm(at: now)
        var detail = String(format: "after_s=%.0f", now - a.t) + " by=\(how.rawValue)"
        if counted { detail += " steps=\(steps)" }
        log(EventRecord(t: now, type: "alarm_dismissed", subtype: a.kind.rawValue, detail: detail))
        activeAlarm = nil
    }

    /// Steps toward stopping the alarm on screen, or nil when its button stops it.
    var walkProgress: WalkProgress? {
        guard let a = activeAlarm, a.kind != .signalLost, a.kind != .position, walk.state == .counting, let since = walk.startedAt else { return nil }
        return WalkProgress(steps: walk.steps, goal: walk.goal, since: since)
    }

    /// Why the button stops this alarm although walking was asked for (no step counting).
    var walkUnavailable: String? {
        guard let a = activeAlarm, a.kind != .signalLost, a.kind != .position, case .unavailable(let why) = walk.state else { return nil }
        return why
    }

    /// Steps that stop this alarm: asleep, heart alarms only. A lost signal needs the strap seen to,
    /// and the position alarm stops when you roll over.
    private func walkGoal(for a: AlarmTrigger) -> Int {
        guard mode == .night, a.kind != .signalLost, a.kind != .position else { return 0 }
        return settings.app.walkStepsToStop
    }

    /// Logs a note at `time` (which may be earlier than now, e.g. "ate 30 minutes ago").
    func addNote(_ text: String, kind: String = "quick", at time: Date = Date()) {
        let backdated = Date().timeIntervalSince(time) > 60
        let r = EventRecord(t: time.timeIntervalSince1970, type: "note", subtype: backdated ? "\(kind) (backdated)" : kind,
                            // The current heart rate only describes "now".
                            heartRateBpm: backdated ? nil : snapshot.heartRateBpm, detail: text)
        log(r)
        notes.append(r)
        notes.sort { $0.t > $1.t }
    }

    /// Settings changed mid-night: apply the new thresholds to the running detector.
    func applySettings() {
        detector?.config = detectorConfig()
        detector?.postureCalibration = settings.app.postureCalibration
        configureAlarms()
        ble.wantECG = settings.app.recordECG
        ble.wantACC = settings.app.recordACC
        ble.refreshStreams()
    }

    // MARK: - Data in

    private func receive(_ m: HeartRateMeasurement, at date: Date) {
        deviceHeartRate = m.heartRate
        sensorContact = m.sensorContact
        guard isRecording, let recorder else { return }
        let beats = beatClock.timestamp(rrMs: m.rrMs, receivedAt: date.timeIntervalSince1970)
        guard !beats.isEmpty else { return }
        lastBeatAt = date
        alarms.feedDeadMansSwitch(now: date)
        var events: [DetectorEvent] = []
        for b in beats {
            recorder.writeRR(b, hr: m.heartRate, contact: m.sensorContact)
            // No skin contact: the beat is logged but kept out of detection.
            if m.sensorContact == false { continue }
            events += detector?.process(b) ?? []
        }
        ingest(beats: beats, events: events)
    }

    private func receive(_ f: PolarPMD.ECGFrame, at date: Date) {
        guard isRecording, let recorder else { return }
        ecgClock.update(sensorNs: f.sensorTimestampNs, receivedAt: date.timeIntervalSince1970)
        let times = ecgClock.sampleTimes(lastSensorNs: f.sensorTimestampNs, count: f.microvolts.count, sampleRate: 130)
        recorder.writeECG(times: times, microvolts: f.microvolts)
        liveECG.append(times: times, microvolts: f.microvolts, receivedAt: date.timeIntervalSince1970)
        // The detector checks the strap's long R-R intervals against the ECG before calling them pauses.
        let ev = detector?.processECG(times: times, microvolts: f.microvolts) ?? []
        if !ev.isEmpty { handle(ev) }
    }

    private func receive(_ f: PolarPMD.ACCFrame, at date: Date) {
        guard isRecording, let recorder else { return }
        accClock.update(sensorNs: f.sensorTimestampNs, receivedAt: date.timeIntervalSince1970)
        let times = accClock.sampleTimes(lastSensorNs: f.sensorTimestampNs, count: f.samples.count,
                                         sampleRate: Double(PolarH10Client.accSampleRate))
        recorder.writeACC(times: times, samples: f.samples)
        feedCalibration(times: times, samples: f.samples)
        // Posture, the position alarm, and whether you're up and walking (which turns an alarm into a buzz).
        let ev = detector?.processACC(times: times, samples: f.samples) ?? []
        if !ev.isEmpty { handle(ev) }
    }

    private func linkChanged(_ link: PolarH10Client.Link) {
        guard isRecording else { return }
        let t = Date().timeIntervalSince1970
        switch link {
        case .connected:
            beatClock.reset()
            ecgClock.reset()
            accClock.reset()
            // The strap's first R-R values after connecting can span beats it never reported.
            detector?.noteConnected(at: t)
            log(EventRecord(t: t, type: "strap_connected", detail: ble.deviceName ?? ""))
        case .reconnecting:
            log(EventRecord(t: t, type: "strap_disconnected", detail: ble.statusMessage ?? ""))
        default:
            break
        }
    }

    /// Shared by live data and demo/replay feeds.
    private func ingest(beats: [RRInterval], events: [DetectorEvent]) {
        recentBeats.append(contentsOf: beats)
        if let last = beats.last {
            let cutoff = last.t - 300
            if let i = recentBeats.firstIndex(where: { $0.t >= cutoff }), i > 0 { recentBeats.removeFirst(i) }
        }
        handle(events)
        let now = Date()
        if now.timeIntervalSince(lastSnapshotAt) >= 1 || !events.isEmpty, let d = detector {
            snapshot = d.snapshot(now: beats.last?.t ?? now.timeIntervalSince1970)
            lastSnapshotAt = now
        }
    }

    private func handle(_ events: [DetectorEvent]) {
        for e in events {
            if case .artifact = e {
                recorder?.writeEvent(e.record)
                continue
            }
            log(e.record)
            switch e {
            case .ectopic(let b):
                // Confirmed and unconfirmed beats count; a doubled interval the ECG couldn't check is only logged.
                guard b.counted else { break }
                recorder?.update { b.kind == .pac ? ($0.pacs += 1) : ($0.hiddenBeats += 1) }
            case .alarm(let a):
                recorder?.writeAlarm(a)
                recorder?.update { $0.alarms += 1 }
                if a.kind == .lowRate {
                    if settings.app.chimeOnLowRate { alarms.chime() }
                } else {
                    activeAlarm = a
                    let goal = walkGoal(for: a)
                    // An escalation while you're already walking keeps the count going.
                    if goal > 0 { walk.start(goal: goal) } else { walk.stop() }
                    alarms.walkGoal = walk.state == .counting ? goal : 0
                    alarms.sound(a)
                }
            case .alarmSuppressed(let a, .walking):
                // Asleep but already up and walking, which is what the alarm would ask for.
                alarms.nudge(a)
            case .alarmExtended(let a) where a.kind == .position && activeAlarm?.kind == .position:
                // Off the right side but still flat, or the other way round: the screen says so.
                activeAlarm = a
            case .positionCleared:
                if activeAlarm?.kind == .position { dismissAlarm(by: .rolled) }
            case .conversionCue:
                alarms.notify(title: "Conversion often follows", body: "Your rate is climbing and the rhythm tightening. Keep moving.",
                              level: .passive, sound: nil)
            case .afibOnset(let ep):
                recorder?.update { $0.afibEpisodes += 1 }
                if ep.inProgressAtRecordingStart {
                    alarms.notify(title: "Irregular rhythm since recording started",
                                  body: "AFib Sentinel is tracking it as a possible AFib episode.", level: .passive)
                }
            case .afibLongEpisode(let ep):
                let reach = Date(timeIntervalSince1970: ep.start + 24 * 3600).formatted(date: .abbreviated, time: .shortened)
                alarms.notify(title: "Possible AFib for 12 hours", body: "It will reach 24 hours at \(reach).", level: .timeSensitive)
            case .afibEnd(let ep):
                let end = ep.end ?? Date().timeIntervalSince1970
                recorder?.update { $0.afibSeconds += end - ep.start }
                pendingConversionRecords.append(end)
                let at = Date(timeIntervalSince1970: end).formatted(date: .omitted, time: .shortened)
                alarms.notify(title: "Back in normal rhythm",
                              body: "Back in normal rhythm at \(at) after \(Format.duration(end - ep.start)).",
                              level: .passive, sound: nil)
            case .noise(let s, let end):
                recorder?.update { $0.noiseSeconds += end - s }
            default:
                break
            }
        }
    }

    private func log(_ r: EventRecord) {
        recorder?.writeEvent(r)
        recentEvents.insert(r, at: 0)
        if recentEvents.count > 200 { recentEvents.removeLast(recentEvents.count - 200) }
    }

    // MARK: - Periodic checks

    private func tick() {
        guard isRecording else { return }
        let now = Date()
        // Demo data runs 20x faster than the wall clock, so wall-clock checks would misfire.
        if !isDemo, detector != nil {
            // Mutated in place: the detector carries a couple of minutes of ECG.
            let ev = detector!.tick(now: now.timeIntervalSince1970)
            handle(ev)
            snapshot = detector!.snapshot(now: now.timeIntervalSince1970)
        }
        finishHRVCheckIfDue(now: now)
        // Conversion records need the 10 minutes after the end.
        let due = pendingConversionRecords.filter { now.timeIntervalSince1970 > $0 + 600 }
        for end in due { recorder?.saveConversionRecord(end: end) }
        pendingConversionRecords.removeAll { now.timeIntervalSince1970 > $0 + 600 }

        let level = UIDevice.current.batteryLevel
        let unplugged = UIDevice.current.batteryState == .unplugged
        phoneBatteryWarning = level >= 0 && level < 0.2 && unplugged
        if phoneBatteryWarning, !batteryWarned {
            batteryWarned = true
            alarms.notify(title: "Phone battery below 20%", body: "Plug in your phone so AFib Sentinel can keep recording.", level: .timeSensitive)
            log(EventRecord(t: now.timeIntervalSince1970, type: "phone_battery_low", detail: String(format: "level=%.0f%%", level * 100)))
        }
        if let rec = recorder {
            rec.flush()
            sessionInfo = rec.info
        }
    }

    // MARK: - Demo (simulator / try-out): synthetic night at 20x speed through the real pipeline

    func startDemo(mode: SessionMode = .night) {
        guard !isRecording else { return }
        self.mode = mode
        alarms.startKeepAlive()
        let rec = Recorder(device: "Demo")
        rec.update { $0.mode = mode }
        // The demo alarms whatever the time of day (see detectorConfig()).
        begin(with: rec, demo: true)
        log(EventRecord(t: Date().timeIntervalSince1970, type: "session_start", detail: "demo mode=\(mode.rawValue)"))
        demoRunning = true
        demoTask = Task { [weak self] in
            var g = SyntheticRR(start: Date().timeIntervalSince1970, seed: UInt64.random(in: 1...1000))
            g.sinus(bpm: 58, seconds: 90)
            for _ in 0..<3 { g.pac(bpm: 58, coupling: 0.55); g.sinus(bpm: 58, seconds: 15) }
            g.hiddenBeat(bpm: 58)
            g.sinus(bpm: 58, seconds: 60)
            g.afib(meanBpm: 92, seconds: 150)
            g.sinus(bpm: 66, seconds: 120)
            let speed = 20.0
            let wallStart = Date().timeIntervalSince1970
            let dataStart = g.samples.first?.t ?? wallStart
            for b in g.samples {
                guard let self, !Task.isCancelled, self.demoRunning else { return }
                let due = wallStart + (b.t - dataStart) / speed
                let wait = due - Date().timeIntervalSince1970
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                let beat = RRInterval(t: b.t, ms: b.ms)
                self.recorder?.writeRR(beat, hr: Int(beat.bpm), contact: true)
                self.lastBeatAt = Date()
                self.deviceHeartRate = Int(beat.bpm)
                let ev = self.detector?.process(beat) ?? []
                self.ingest(beats: [beat], events: ev)
            }
            self?.demoRunning = false
            self?.log(EventRecord(t: Date().timeIntervalSince1970, type: "note", subtype: "demo", detail: "Demo finished. Tap Stop to save it to History."))
        }
        startDemoECG()
    }

    /// A synthetic ECG for the live strip, in real time. The demo beats run 20x faster, so each
    /// drawn beat just takes the current demo R-R; P waves vanish while the rhythm is irregular.
    /// Shown only, never recorded.
    private func startDemoECG() {
        demoECGTask?.cancel()
        demoECGTask = Task { [weak self] in
            let rate = 130.0
            var t = Date().timeIntervalSince1970
            var lastR = t - 0.6
            var nextR = t + 0.4
            var nextHasP = true
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.isDemo, self.isRecording else { return }
                let now = Date().timeIntervalSince1970
                var times: [Double] = []
                var uv: [Int32] = []
                while t < now {
                    if t >= nextR {
                        lastR = nextR
                        nextR = lastR + max(0.33, (self.recentBeats.last?.ms ?? 1000) / 1000)
                        nextHasP = self.snapshot.episode == nil && (self.snapshot.windowCV ?? 0) < 0.12
                    }
                    var v = SyntheticECG.qrst(at: t - lastR) + SyntheticECG.wander(at: t)
                    v += nextHasP ? SyntheticECG.pWave(at: t - nextR) : SyntheticECG.fibrillation(at: t)
                    times.append(t)
                    uv.append(Int32(v.rounded()))
                    t += 1 / rate
                }
                self.liveECG.append(times: times, microvolts: uv, receivedAt: now)
            }
        }
    }
}

enum Format {
    static func duration(_ s: TimeInterval) -> String {
        let m = Int(s / 60)
        if m >= 60 { return "\(m / 60)\u{00A0}h \(m % 60)\u{00A0}min" }
        if m >= 1 { return "\(m)\u{00A0}min" }
        return "\(Int(s))\u{00A0}s"
    }

    static func clock(_ t: Double) -> String {
        Date(timeIntervalSince1970: t).formatted(date: .omitted, time: .shortened)
    }
}
