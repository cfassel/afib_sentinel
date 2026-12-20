import Foundation
import Testing
@testable import SentinelCore

/// Acceptance checks against the real inner tape recordings in ../data (not committed).
/// Extract with: unzip inner-tape_2026-12-0X.zip 'rr/*' -d data/2026-12-0X
enum Recordings {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("data")

    static func rr(_ day: String) -> URL { root.appendingPathComponent("2026-12-\(day)/rr/rr_2026-12-\(day).csv") }
    static func available(_ days: String...) -> Bool { days.allSatisfy { FileManager.default.fileExists(atPath: rr($0).path) } }

    static func replay(_ days: String...) throws -> [DetectorEvent] {
        var samples: [RRInterval] = []
        for d in days { samples += try RRImport.read(url: rr(d)) }
        samples.sort { $0.t < $1.t }
        var d = detector()
        return samples.flatMap { d.process($0) }
    }

    /// A detector as the replay tool sets it up: asleep, each alarm walked off after about 45 s
    /// (triggers meanwhile extend it). No accelerometer in these, so every other trigger alarms.
    static func detector(_ config: DetectorConfig = DetectorConfig()) -> RhythmDetector {
        var d = RhythmDetector(config: config, timeZone: pacific)
        d.assumedAlarmSeconds = 45
        return d
    }

    /// Unix time of a Pacific (UTC-8) wall-clock time in December 2026.
    static func at(_ day: Int, _ hms: String) -> Double {
        let f = ISO8601DateFormatter()
        return f.date(from: String(format: "2026-12-%02dT%@-08:00", day, hms))!.timeIntervalSince1970
    }
}

@Suite("Real recordings")
struct RealRecordingTests {
    @Test("Dec 6: early warning by ~10:25 pm, hidden beats at 10:35, burst ~11:25:52, AFib from ~11:28:30",
          .enabled(if: Recordings.available("06")))
    func dec6() throws {
        let ev = try Recordings.replay("06")
        let alarms = ev.alarms

        let early = try #require(alarms.first { $0.kind == .earlyWarning })
        #expect(early.t >= Recordings.at(6, "22:20:00") && early.t <= Recordings.at(6, "22:26:00"))
        // Repeats while the extra beats continue.
        #expect(alarms.filter { $0.kind == .earlyWarning }.count >= 2)

        let hiddenTimes = ev.hidden.map(\.t)
        for hms in ["22:35:07", "22:35:09"] {
            let target = Recordings.at(6, hms)
            #expect(hiddenTimes.contains { abs($0 - target) < 2.5 }, "hidden beat near \(hms)")
        }

        let burst = try #require(alarms.first { $0.kind == .burst })
        #expect(abs(burst.t - Recordings.at(6, "23:25:52")) < 10)
        // No cooldown: it sounds again each time the last alarm has been walked off, but only in the
        // run-up to the onset.
        #expect(alarms.filter { $0.kind == .burst }.allSatisfy { $0.t >= burst.t && $0.t <= Recordings.at(6, "23:29:10") })

        let onset = try #require(ev.onsets.first)
        #expect(abs(onset.start - Recordings.at(6, "23:28:30")) < 30)
        #expect(ev.onsets.count == 1)
    }

    @Test("Dec 6 + 7: one 14-hour episode ending at 1:28:55 pm", .enabled(if: Recordings.available("06", "07")))
    func dec6to7() throws {
        let ev = try Recordings.replay("06", "07")
        #expect(ev.onsets.count == 1)
        let end = try #require(ev.ends.first)
        #expect(abs(end.end! - Recordings.at(7, "13:28:55")) < 60)
        #expect(abs(end.duration(now: 0) - 14 * 3600) < 15 * 60)
        #expect(ev.contains { if case .afibLongEpisode = $0 { true } else { false } })
    }

    @Test("Dec 7 alone: AFib end at 1:28:55 pm", .enabled(if: Recordings.available("07")))
    func dec7() throws {
        let ev = try Recordings.replay("07")
        let end = try #require(ev.ends.first)
        #expect(abs(end.end! - Recordings.at(7, "13:28:55")) < 60)
        #expect(ev.onsets.first?.inProgressAtRecordingStart == true)
        #expect(!ev.alarms.contains { $0.kind == .afibOnset })
    }

    @Test("Dec 9: AFib end at 3:32:31 pm; evening strap noise isn't AFib", .enabled(if: Recordings.available("09")))
    func dec9() throws {
        let ev = try Recordings.replay("09")
        let end = try #require(ev.ends.first)
        #expect(abs(end.end! - Recordings.at(9, "15:32:31")) < 60)
        #expect((end.rateRiseBeforeEndBpm ?? 0) > 10)
        #expect(ev.onsets.count == 1)
        #expect(ev.contains { if case .noise(let s, _) = $0 { abs(s - Recordings.at(9, "17:44:05")) < 30 } else { false } })
    }
}

extension Recordings {
    /// A Sentinel recording copied from the phone: data/phone/<session id>/
    static func phone(_ id: String) -> URL { root.appendingPathComponent("phone/\(id)") }
    static func phoneAvailable(_ id: String) -> Bool { FileManager.default.fileExists(atPath: phone(id).path) }
}

@Suite("Real recordings: pauses")
struct RealPauseTests {
    static let dec10 = "2026-12-10_023257"

    @Test("Dec 10 night: strap lined up with the ECG; no confirmed pauses; extra beats checked",
          .enabled(if: Recordings.phoneAvailable(dec10)))
    func dec10WithECG() throws {
        let folder = Recordings.phone(Self.dec10)
        let beats = try RRImport.read(url: folder.appendingPathComponent("rr.csv"))
        var times: [Double] = [], uv: [Int32] = []
        for h in ["02", "03", "04", "05", "06"] {
            let url = folder.appendingPathComponent("ecg/ecg_2026-12-10_\(h).csv")
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let e = ECGImport.parse(text)
            times += e.times
            uv += e.microvolts
        }
        try #require(!times.isEmpty)
        var d = Recordings.detector()
        let ev = d.replay(beats: beats, ecgTimes: times, ecgMicrovolts: uv)

        // The strap reports beats ~7.5 s after the ECG by the end of the night (two Bluetooth hiccups
        // with the old beat clock added ~4.7 s to its ~2.8 s reporting delay).
        let off = try #require(d.ecgOffset)
        #expect(abs(off - 7.55) < 0.2)

        // 2:38:20: the strap's 3,857 ms interval lies inside movement artifact, so it can't be confirmed.
        #expect(!ev.pauses.contains { $0.check == .ecgConfirmed })
        #expect(ev.pauses.allSatisfy { $0.check == .ecgUnreadable })
        // 2:38:15: the strap's "early beat" during that movement (390 ms, then 1,436: the next beat on
        // schedule) is ruled out as movement.
        #expect(!ev.extraBeats.contains { abs($0.t - Recordings.at(10, "02:38:15")) < 1 })
        let glitch = try #require(ev.ruledOut.first { abs($0.t - Recordings.at(10, "02:38:15")) < 1 })
        #expect(glitch.check == .artifact)

        // Every other extra beat is in the ECG.
        #expect(ev.extraBeats.filter { $0.check == .ecgConfirmed }.count >= 45)
        // Most "couplets" are one odd-shaped beat then a normal one, counted once: that drops the
        // 5:17 burst alarm (2 extra beats in 60 s, not 4).
        #expect(ev.extraBeats.filter { $0.shape == .earlyThenNormal }.count >= 10)
        var strapOnly = Recordings.detector()
        let rr = strapOnly.replay(beats: beats)
        // No cooldown: each trigger once the last alarm was walked off sounds again (with the old
        // 10-minute cooldown it was 10 and 8). Two very early beats (under 55% of the interval before)
        // count as three, which adds the early warnings at 4:08, 4:30, 5:14, 5:27 and 6:01.
        #expect(rr.alarms.count == 23)
        #expect(ev.alarms.count == 21)
        #expect(!ev.alarms.contains { $0.kind == .burst && abs($0.t - Recordings.at(10, "05:17:36")) < 60 })
        let early408 = try #require(ev.alarms.first { abs($0.t - Recordings.at(10, "04:08:51")) < 60 })
        #expect(early408.beats?.count == 2)
        #expect(early408.beats?.allSatisfy { ($0.couplingPercent ?? 100) < 55 } == true)
        // 2:36:42 came straight after a 4 s jump in the beat clock, so even without ECG it's ignored.
        #expect(!rr.pauses.contains { abs($0.t - Recordings.at(10, "02:36:42")) < 2 })

        // Wide extra beats the strap never reported, found in the ECG: at 5:04:10 squeezed between two
        // normal beats (the next one 18% late, as after a real one), at 3:56:28 inside a long interval.
        // At 2:40:20 and 4:02:10 the deflection left the rhythm untouched, during movement: artifact.
        // Movement swings at 2:36:14, 3:03:19 and 5:03:27 look beat-sized but aren't counted either.
        let between = ev.extraBeats.filter { $0.shape == .betweenBeats }
        for hms in ["03:56:28", "05:04:10"] {
            #expect(between.contains { abs($0.t - Recordings.at(10, hms)) < 1.5 }, "beat between strap beats near \(hms)")
        }
        let artifacts = ev.ruledOut.filter { $0.check == .artifact }
        for hms in ["02:40:20", "04:02:10"] {
            #expect(artifacts.contains { abs($0.t - Recordings.at(10, hms)) < 1.5 }, "artifact near \(hms)")
        }
        for hms in ["02:36:14", "03:03:19", "05:03:27"] {
            #expect(!between.contains { abs($0.t - Recordings.at(10, hms)) < 1.5 }, "movement near \(hms)")
        }
        #expect(between.count == 2)
        #expect(between.allSatisfy { $0.check == .ecgConfirmed && $0.kind == .hiddenBeat })
    }

    static let dec11 = "2026-12-10_230921"

    @Test("Night of Dec 10–11: the wide extra beat at 23:18:33 the strap skipped is found in the ECG",
          .enabled(if: Recordings.phoneAvailable(dec11)))
    func dec11BeatBetween() throws {
        let folder = Recordings.phone(Self.dec11)
        let beats = try RRImport.read(url: folder.appendingPathComponent("rr.csv"))
        var times: [Double] = [], uv: [Int32] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("ecg").path).sorted() {
            let e = ECGFiles.parse(try Data(contentsOf: folder.appendingPathComponent("ecg/\(name)")))
            times += e.times
            uv += e.microvolts
        }
        var d = Recordings.detector()
        let ev = d.replay(beats: beats, ecgTimes: times, ecgMicrovolts: uv)
        // The strap reported 1065, 1163, 1020 ms around it; the ECG shows a wide beat 562 ms after the
        // first (23:18:33.44 on the ECG clock, 23:18:35.8 on the strap's, which runs 2.4 s behind).
        let between = ev.extraBeats.filter { $0.shape == .betweenBeats && $0.t <= Recordings.at(10, "23:22:44") }
        try #require(between.count == 1)
        #expect(abs(between[0].t - (Recordings.at(10, "23:18:35") + 0.85)) < 0.2)
        #expect(between[0].ecgShape == "different")
        // Nothing else in the first 13 minutes, and no alarm from one beat.
        #expect(ev.extraBeats.filter { $0.t <= Recordings.at(10, "23:22:44") }.count == 1)
    }

    @Test("Dec 6: every long strap interval with ECG coverage is backed or explained by the ECG",
          .enabled(if: Recordings.available("06")))
    func dec6WithECG() throws {
        let beats = try RRImport.read(url: Recordings.rr("06"))
        var times: [Double] = [], uv: [Int32] = []
        for h in ["22", "23"] {
            let url = Recordings.root.appendingPathComponent("2026-12-06/ecg/ecg_2026-12-06_\(h).csv")
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            let e = ECGImport.parse(text)
            times += e.times
            uv += e.microvolts
        }
        var d = Recordings.detector()
        let ev = d.replay(beats: beats, ecgTimes: times, ecgMicrovolts: uv)
        // The ECG must not change any alarm: same early warning, burst and AFib onset as without it.
        let without = try Recordings.replay("06")
        #expect(ev.alarms.map(\.t) == without.alarms.map(\.t))
        #expect(ev.onsets.map(\.start) == without.onsets.map(\.start))
        #expect(!ev.pauses.contains { $0.check == .ecgConfirmed && $0.t >= times.first! })
        // The strict check on ordinary intervals finds nothing here (the ECG splitting long ones does).
        #expect(!ev.extraBeats.contains { $0.shape == .betweenBeats && !$0.strapMissed })
    }
}
