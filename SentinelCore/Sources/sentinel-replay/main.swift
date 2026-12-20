import Foundation
import SentinelCore

// Replays recorded R-R CSVs through the detector and prints what it would have done.
//
//   swift run sentinel-replay <rr.csv> [more.csv ...] [ecg.csv ...] [acc.csv] [--from HH:MM] [--to HH:MM]
//                             [--beats] [--suppressed] [--events-csv out.csv] [--tz America/Los_Angeles]
//                             [--config settings.json] [--awake] [--alarm-seconds 45]
//                             [events.csv | --calibration "propped=x,y,z flat=… left=… right=…"] [--posture]
//
// Several files are concatenated in time order (e.g. Dec 6 + Dec 7 for one continuous episode).
// ECG files (t_utc_ms + uv columns) are recognised by their header and used to check pauses and extra beats.
// acc.csv (t_utc_ms,x_mg,...) tells whether the wearer was up and walking, which turns an alarm into one buzz.
// Alarms are taken to sound for --alarm-seconds (walking 40 steps took 26–89 s on the phone), and
// triggers meanwhile extend them. --config reads detector settings as JSON (missing keys keep defaults).
// A recording's events.csv supplies its posture calibration (the last one in it), which turns on the
// position alarm; --posture lists every change of posture.

var files: [String] = []
var from: Int?
var to: Int?
var showBeats = false
var showSuppressed = false
var eventsCSV: String?
var tzOverride: TimeZone?
var configPath: String?
var awake = false
var alarmSeconds = 45.0
var showPosture = false
var calibration: PostureCalibration?

var args = CommandLine.arguments.dropFirst().makeIterator()
func hhmm(_ s: String?) -> Int? {
    guard let s, case let parts = s.split(separator: ":"), parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
    return h * 60 + m
}
while let a = args.next() {
    switch a {
    case "--from": from = hhmm(args.next())
    case "--to": to = hhmm(args.next())
    case "--beats": showBeats = true
    case "--suppressed": showSuppressed = true
    case "--events-csv": eventsCSV = args.next()
    case "--tz": tzOverride = args.next().flatMap(TimeZone.init(identifier:))
    case "--config": configPath = args.next()
    case "--awake": awake = true
    case "--alarm-seconds": alarmSeconds = args.next().flatMap(Double.init) ?? alarmSeconds
    case "--posture": showPosture = true
    case "--calibration": calibration = args.next().flatMap { PostureCalibration(eventDetail: $0, t: 0) }
    case "-h", "--help":
        print("usage: sentinel-replay <rr.csv>... [ecg.csv ...] [acc.csv] [events.csv] [--from HH:MM] [--to HH:MM] [--beats] [--suppressed] [--events-csv out.csv] [--tz ID] [--config settings.json] [--awake] [--alarm-seconds S] [--calibration \"propped=x,y,z flat=… left=… right=…\"] [--posture]")
        exit(0)
    default: files.append(a)
    }
}
guard !files.isEmpty else {
    FileHandle.standardError.write("usage: sentinel-replay <rr.csv>... (see --help)\n".data(using: .utf8)!)
    exit(2)
}

var samples: [RRInterval] = []
var ecgParts: [(times: [Double], microvolts: [Int32])] = []
var accParts: [(times: [Double], samples: [PolarPMD.ACCSample])] = []
var tz = tzOverride
for f in files {
    let url = URL(fileURLWithPath: f)
    let data = try Data(contentsOf: url)
    if ACCFiles.looksLikeACC(Substring(String(decoding: data.prefix(64), as: UTF8.self))) {
        accParts.append(ACCFiles.parse(data))
        continue
    }
    let text = String(decoding: data, as: UTF8.self)
    if text.hasPrefix("time_local,t_utc_ms,type") {
        // Sentinel's events.csv: take its last posture calibration.
        for line in text.split(separator: "\n") where line.contains(",posture_calibration,") {
            let cols = line.split(separator: ",", maxSplits: 5, omittingEmptySubsequences: false)
            guard cols.count == 6, let ms = Double(cols[1]) else { continue }
            let detail = cols[5].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let c = PostureCalibration(eventDetail: detail, t: ms / 1000) { calibration = calibration.map { $0.t > c.t ? $0 : c } ?? c }
        }
        continue
    }
    if ECGImport.looksLikeECG(text[...]) {
        ecgParts.append(ECGImport.parse(text))
        continue
    }
    if tz == nil { tz = RRImport.timeZone(ofFirstRowIn: text) }
    samples += try RRImport.parse(text)
}
samples.sort { $0.t < $1.t }
ecgParts.sort { ($0.times.first ?? 0) < ($1.times.first ?? 0) }
let ecgTimes = ecgParts.flatMap(\.times)
let ecgMicrovolts = ecgParts.flatMap(\.microvolts)
accParts.sort { ($0.times.first ?? 0) < ($1.times.first ?? 0) }
let accTimes = accParts.flatMap(\.times)
let accSamples = accParts.flatMap(\.samples)
let timeZone = tz ?? .current

let fmt = DateFormatter()
fmt.timeZone = timeZone
fmt.dateFormat = "MMM d HH:mm:ss"
func when(_ t: Double) -> String { fmt.string(from: Date(timeIntervalSince1970: t)) }
func dur(_ s: Double) -> String {
    let m = Int(s / 60)
    return m >= 60 ? "\(m / 60) h \(m % 60) min" : (m > 0 ? "\(m) min \(Int(s) % 60) s" : "\(Int(s)) s")
}
@MainActor func inRange(_ t: Double) -> Bool {
    let m = DailyWindow.minuteOfDay(t, timeZone: timeZone)
    if let from, let to { return from <= to ? (m >= from && m < to) : (m >= from || m < to) }
    if let from { return m >= from }
    if let to { return m < to }
    return true
}

guard let first = samples.first, let last = samples.last else { print("No beats found."); exit(1) }
print("Replaying \(samples.count) beats, \(when(first.t)) – \(when(last.t)) (\(timeZone.identifier))"
      + (ecgTimes.isEmpty ? "" : ", ECG \(when(ecgTimes.first!)) – \(when(ecgTimes.last!))")
      + (accTimes.isEmpty ? ", no accelerometer (every trigger alarms)" : ", accelerometer \(when(accTimes.first!)) – \(when(accTimes.last!))")
      + (awake ? ", awake" : ", asleep") + String(format: ", alarms last %.0f s", alarmSeconds)
      + (calibration == nil ? ", no posture calibration (no position alarm)" : ", posture calibrated") + "\n")

// Like the app, alarm at any time of day.
var replayConfig = DetectorConfig()
if let configPath { replayConfig = DetectorConfig.decodeMerged(from: try Data(contentsOf: URL(fileURLWithPath: configPath))) }
replayConfig.quietWindow = .allDay
var detector = RhythmDetector(config: replayConfig, timeZone: timeZone)
detector.asleep = !awake
detector.assumedAlarmSeconds = alarmSeconds
detector.postureCalibration = calibration
var all: [DetectorEvent] = []
let started = Date()
all = detector.replay(beats: samples, ecgTimes: ecgTimes, ecgMicrovolts: ecgMicrovolts, accTimes: accTimes, accSamples: accSamples)
let elapsed = Date().timeIntervalSince(started)

var noiseSeconds = 0.0
var pacs = 0, hidden = 0, between = 0, couplets = 0, runs = 0, pauses = 0, missed = 0, artifacts = 0
var checks: [BeatCheck: Int] = [:]
var ruledOut = 0, unconfirmed = 0, uncounted = 0
var vagalMinutes: [VagalMinute] = []
for e in all {
    switch e {
    case .ectopic(let b):
        checks[b.check, default: 0] += 1
        if b.confidence == .unconfirmed { unconfirmed += 1 }
        if !b.counted { uncounted += 1 }
        if b.kind == .pac { pacs += 1 } else { hidden += 1 }
        if b.shape == .betweenBeats { between += 1 }
        if b.shape == .couplet, b.runIndex == 1 { couplets += 1 }
        if b.shape == .run, b.runIndex == 1 { runs += 1 }
    case .ectopicRuledOut: ruledOut += 1
    case .pause: pauses += 1
    case .missedBeats: missed += 1
    case .artifact: artifacts += 1
    default: break
    }
    guard inRange(e.t) else { continue }
    switch e {
    case .ectopic(let b):
        guard showBeats else { continue }
        print(String(format: "  %@  %-10@ %-12@ rr %4.0f  prev %4.0f  next %4.0f  base %4.0f  (%.2f)  %@",
                     when(b.t), b.kind.rawValue, b.shape.rawValue, b.rrMs, b.prevMs, b.nextMs, b.baselineMs, b.prematurity,
                     b.check == .ecgUnreadable ? (b.counted ? "unconfirmed: ECG unreadable" + (b.moving ? " (movement)" : "") : "ECG unreadable, not counted")
                         : b.check == .noECG ? "unconfirmed: no ECG" : b.check.rawValue))
    case .ectopicRuledOut(let b):
        guard showBeats else { continue }
        print(String(format: "  %@  %-10@ %-12@ rr %4.0f  prev %4.0f  next %4.0f  RULED OUT: %@",
                     when(b.t), b.kind.rawValue, b.shape.rawValue, b.rrMs, b.prevMs, b.nextMs,
                     b.check == .artifact ? "movement, the rhythm didn't change" : "the ECG shows no extra beat"))
    case .alarm(let a):
        print("🔔 \(when(a.t))  ALARM \(a.kind.title): \(a.reason)" + (a.heartRateBpm.map { String(format: ", HR %.0f", $0) } ?? "")
              + (a.activity.map { " [\($0.rawValue)]" } ?? ""))
    case .alarmSuppressed(let a, .walking):
        print("📳 \(when(a.t))  buzz only, up and walking: \(a.kind.title): \(a.reason)")
    case .alarmSuppressed(let a, let why):
        guard showSuppressed else { continue }
        print("   \(when(a.t))  (held, \(why.rawValue)) \(a.kind.title): \(a.reason)")
    case .alarmExtended(let a):
        guard showSuppressed else { continue }
        print("   \(when(a.t))  (alarm already sounding) \(a.kind.title): \(a.reason)")
    case .afibOnset(let ep):
        print("💔 \(when(ep.start))  AFIB ONSET (confirmed \(when(ep.confirmedAt)))" + (ep.inProgressAtRecordingStart ? " — already in progress when recording began" : ""))
    case .afibLongEpisode(let ep):
        print("⏱  \(when(ep.start + 12 * 3600))  AFib past 12 h; reaches 24 h at \(when(ep.start + 24 * 3600))")
    case .afibEnd(let ep):
        var line = "💚 \(when(ep.end!))  BACK IN NORMAL RHYTHM after \(dur(ep.duration(now: ep.end!)))"
        if let m = ep.meanBpm, let x = ep.maxBpm { line += String(format: " (mean %.0f, max %.0f bpm", m, x) + (ep.rateRiseBeforeEndBpm.map { String(format: ", last-10-min rate change %+.0f", $0) } ?? "") + ")" }
        print(line)
    case .irregularRun(let s, let e, let n):
        print("〰️ \(when(s))  irregular run \(String(format: "%.1f", e - s)) s (\(n) changes)")
    case .signalLost(let t, let lastBeat):
        print("📡 \(when(t))  signal lost (last beat \(when(lastBeat)))")
    case .signalRestored(let t, let gap):
        print("📡 \(when(t))  signal back after \(dur(gap))")
    case .lowRate(let t, let since, let bpm):
        print(String(format: "🐢 %@  low rate %.0f bpm since %@", when(t), bpm, when(since)))
    case .rateChange(let t, let b):
        if showBeats { print(String(format: "   %@  baseline reset to %.0f ms", when(t), b)) }
    case .pause(let t, let ms, let check):
        print(String(format: "⏸  %@  pause %.2f s (%@)", when(t), ms / 1000, check.rawValue))
    case .missedBeats(let t, let ms, let n):
        print(String(format: "   %@  strap reported %.2f s but the ECG shows %d beat(s) inside: not a pause", when(t), ms / 1000, n))
    case .noise(let s, let e):
        noiseSeconds += e - s
        if e - s >= 60 { print("〰  \(when(s))  noisy signal for \(dur(e - s)), detection paused") }
    case .posture(let t, let r):
        guard showPosture else { continue }
        let flat = r.flat == true ? ", flat" : ""
        print(String(format: "🛏  %@  %@%@ (raised %.0f°, rolled %.0f°)", when(t), r.posture.rawValue, flat, r.incline, r.roll))
    case .positionCleared(let t):
        print("🛏  \(when(t))  off the right side and not flat: position alarm stops")
    case .conversionCue(let t, let rise, let ratio):
        print(String(format: "🏃 %@  rate up %.0f bpm, intervals tighter (%.2f): conversion often follows, keep moving", when(t), rise, ratio))
    case .surgeRebound(let t, let base, let peak, let low):
        print(String(format: "↕️  %@  surge then rebound: %.0f → %.0f → %.0f bpm (logged only)", when(t), base, peak, low))
    case .vagalMinute(_, let m):
        vagalMinutes.append(m)
    case .vagalDip(let t, let from, let to):
        print(String(format: "⬇️  %@  vagal dip %.0f → %.0f bpm (%.0f%%, logged only)", when(t), from, to, 100 * (1 - to / from)))
    case .vagalRise(let t, let r, let base):
        print(String(format: "⤴️  %@  vagal rise: RMSSD %.0f ms, %.1f× its 30-min baseline (logged only)", when(t), r, r / base))
    case .artifact:
        break
    }
}

if !ecgTimes.isEmpty {
    print("\nECG check of extra beats: \(checks[.ecgConfirmed] ?? 0) confirmed, \(ruledOut) ruled out (strap glitches or movement), "
          + "\(checks[.ecgUnreadable] ?? 0) unreadable, \(checks[.noECG] ?? 0) without ECG to check. Counted unconfirmed (timing alone): "
          + "\(unconfirmed); logged but not counted: \(uncounted).")
}
if !vagalMinutes.isEmpty {
    let r = vagalMinutes.map(\.rmssdMs).sorted(), hf = vagalMinutes.compactMap(\.hfMs2).sorted()
    print(String(format: "\nVagal: %d minutes with clean beats, 60-s RMSSD median %.0f ms (10–90%%: %.0f–%.0f)",
                 r.count, r[r.count / 2], r[r.count / 10], r[r.count * 9 / 10])
          + (hf.isEmpty ? "" : String(format: ", HF power median %.0f ms²", hf[hf.count / 2])) + ".")
}
if let ep = detector.currentEpisode {
    print("💔 AFib still in progress at end of data: \(dur(last.t - ep.start)) since \(when(ep.start))")
}
let hours = (last.t - first.t) / 3600
print(String(format: "\nExtra beats: %d PACs (%.1f/h), %d hidden/probable PVCs (%d the strap never reported, found in the ECG), %d couplets, %d runs; %d pauses ≥2 s, %d long strap intervals ruled out by ECG, %d artifacts; %.1f%% of time noisy. Replay took %.2f s.",
             pacs, Double(pacs) / max(hours, 0.01), hidden, between, couplets, runs, pauses, missed, artifacts, 100 * noiseSeconds / max(last.t - first.t, 1), elapsed))

if let eventsCSV {
    var out = "t_utc_ms,time_local,type,subtype,hr_bpm,detail\n"
    let iso = ISO8601DateFormatter()
    iso.timeZone = timeZone
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for e in all {
        let r = e.record
        let detail = "\"" + r.detail.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        out += String(format: "%.0f", r.t * 1000) + ",\(iso.string(from: Date(timeIntervalSince1970: r.t))),\(r.type),\(r.subtype),"
            + (r.heartRateBpm.map { String(format: "%.0f", $0) } ?? "") + ",\(detail)\n"
    }
    try out.write(toFile: eventsCSV, atomically: true, encoding: .utf8)
    print("Wrote \(all.count) events to \(eventsCSV)")
}
