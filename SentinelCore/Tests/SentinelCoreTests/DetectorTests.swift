import Foundation
import Testing
@testable import SentinelCore

let pacific = TimeZone(identifier: "America/Los_Angeles")!

func run(_ samples: [RRInterval], config: DetectorConfig = DetectorConfig()) -> [DetectorEvent] {
    var d = RhythmDetector(config: config, timeZone: pacific)
    return samples.flatMap { d.process($0) }
}

extension Array where Element == DetectorEvent {
    var alarms: [AlarmTrigger] { compactMap { if case .alarm(let a) = $0 { a } else { nil } } }
    var ectopics: [EctopicBeat] { compactMap { if case .ectopic(let b) = $0 { b } else { nil } } }
    var pacs: [EctopicBeat] { ectopics.filter { $0.kind == .pac } }
    var hidden: [EctopicBeat] { ectopics.filter { $0.kind == .hiddenBeat } }
    var onsets: [AFibEpisode] { compactMap { if case .afibOnset(let e) = $0 { e } else { nil } } }
    var ends: [AFibEpisode] { compactMap { if case .afibEnd(let e) = $0 { e } else { nil } } }
}

@Suite("Detector on synthetic rhythms")
struct SyntheticDetectorTests {
    @Test("Normal sinus variation never alarms", arguments: [(54.0, 0.03), (62.0, 0.05), (70.0, 0.07)])
    func sinusIsQuiet(bpm: Double, breathing: Double) {
        var g = SyntheticRR(seed: 7)
        g.breathingAmplitude = breathing
        g.sinus(bpm: bpm, seconds: 3600)
        let ev = run(g.samples)
        #expect(ev.ectopics.isEmpty)
        #expect(ev.alarms.isEmpty)
        #expect(ev.onsets.isEmpty)
    }

    @Test("A single PAC is flagged but doesn't alarm")
    func singlePAC() {
        var g = SyntheticRR()
        g.sinus(bpm: 58, seconds: 300)
        g.pac(bpm: 58)
        g.sinus(bpm: 58, seconds: 300)
        let ev = run(g.samples)
        #expect(ev.pacs.count == 1)
        #expect(ev.alarms.isEmpty)
    }

    @Test("3 PACs within 60 s sound the alarm within 5 s of the third")
    func threePACsAlarm() throws {
        var g = SyntheticRR()
        g.sinus(bpm: 58, seconds: 300)
        // At 60% of the interval before: not "very early", so each counts once.
        g.pac(bpm: 58, coupling: 0.6)
        g.sinus(bpm: 58, seconds: 25)
        g.pac(bpm: 58, coupling: 0.6)
        g.sinus(bpm: 58, seconds: 25)
        g.pac(bpm: 58, coupling: 0.6)
        g.sinus(bpm: 58, seconds: 120)
        let ev = run(g.samples)
        #expect(ev.pacs.count == 3)
        let third = try #require(ev.pacs.last)
        let alarm = try #require(ev.alarms.first)
        #expect(alarm.kind == .earlyWarning)
        #expect(alarm.t - third.t <= 5)
        #expect(alarm.t >= third.t)
        #expect(!alarm.recentRR.isEmpty)
    }

    @Test("4 PACs within 60 s raise the urgent burst alarm")
    func burst() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<4 {
            g.pac(bpm: 60, coupling: 0.55)
            g.sinus(bpm: 60, seconds: 10)
        }
        g.sinus(bpm: 60, seconds: 60)
        let ev = run(g.samples)
        #expect(ev.alarms.contains { $0.kind == .burst })
    }

    @Test("A more urgent alarm takes over from the early warning")
    func escalation() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<3 { g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 100) }   // early warning
        for _ in 0..<4 { g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 8) }     // burst, 1–2 min later
        g.sinus(bpm: 60, seconds: 60)
        let kinds = run(g.samples).alarms.map(\.kind)
        #expect(kinds.first == .earlyWarning)
        #expect(kinds.contains(.burst))
    }

    @Test("No cooldown: once an alarm has stopped, the next trigger alarms again")
    func noCooldown() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        func cluster() { for _ in 0..<3 { g.pac(bpm: 60, coupling: 0.6); g.sinus(bpm: 60, seconds: 30) } }
        cluster()                      // alarm at the third
        g.sinus(bpm: 60, seconds: 120)
        cluster()                      // 2 minutes later: each one alarms again (4, 5, 6 in 10 min)
        g.sinus(bpm: 60, seconds: 60)
        let ev = run(g.samples)
        #expect(ev.alarms.filter { $0.kind == .earlyWarning }.count == 4)
        #expect(!ev.contains { if case .alarmSuppressed = $0 { true } else { false } })
    }

    @Test("Triggers while an alarm sounds extend it; a worse one takes over; after it stops the next one alarms")
    func extendWhileSounding() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<3 { g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 30) }   // early warning
        g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 70)                       // a 4th while it sounds
        for _ in 0..<4 { g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 8) }     // burst while it sounds
        g.sinus(bpm: 60, seconds: 120)
        let stopAt = g.samples.last!.t
        g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 30)                       // after it was stopped

        var d = RhythmDetector(config: DetectorConfig(), timeZone: pacific)
        d.assumedAlarmSeconds = nil   // like the app: sounds until stopped
        var ev: [DetectorEvent] = []
        var stopped = false
        for b in g.samples {
            if !stopped, b.t > stopAt { d.acknowledgeAlarm(at: stopAt); stopped = true }
            ev += d.process(b)
        }
        let kinds = ev.alarms.map(\.kind)
        #expect(kinds.first == .earlyWarning)
        // The 4th early beat only extends it; the burst takes it over.
        #expect(ev.contains { if case .alarmExtended(let a) = $0 { a.kind == .earlyWarning } else { false } })
        #expect(kinds.filter { $0 == .burst }.count == 1)
        // Stopped: the next early beat (still 3+ in 10 min) alarms again.
        #expect(ev.alarms.contains { $0.t > stopAt && $0.kind == .earlyWarning })
        #expect(!ev.alarms.contains { $0.t > g.samples.first!.t + 300 + 100 && $0.t < stopAt && $0.kind == .earlyWarning })
    }

    @Test("Alarms outside the quiet window are logged, not sounded")
    func quietWindow() {
        var g = SyntheticRR(start: 1_796_583_600) // Dec 6 11:00 Pacific
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<3 { g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 20) }
        let ev = run(g.samples)
        #expect(ev.alarms.isEmpty)
        #expect(ev.contains { if case .alarmSuppressed(_, .outsideQuietWindow) = $0 { true } else { false } })
    }

    @Test("Hidden (doubled) beats count as probable PVCs and stay out of the early warning")
    func hiddenBeatsDontTriggerEarlyWarning() {
        // Dec 8-like PVC clusters: 4 in 3 minutes, later 7 in 7 minutes.
        var g = SyntheticRR()
        g.sinus(bpm: 58, seconds: 300)
        for _ in 0..<4 { g.hiddenBeat(bpm: 58); g.sinus(bpm: 58, seconds: 45) }
        g.sinus(bpm: 58, seconds: 1800)
        for _ in 0..<7 { g.hiddenBeat(bpm: 58); g.sinus(bpm: 58, seconds: 60) }
        g.sinus(bpm: 58, seconds: 300)
        let ev = run(g.samples)
        #expect(ev.hidden.count == 11)
        #expect(ev.pacs.isEmpty)
        #expect(ev.alarms.isEmpty)
    }

    @Test("Dense extra beats at a low rate trigger the second early warning")
    func denseBurst() {
        // Dec 8 onset-like: rate ~50 with PVCs every 5–15 s.
        var g = SyntheticRR()
        g.sinus(bpm: 50, seconds: 300)
        for i in 0..<20 { g.hiddenBeat(bpm: 50); g.sinus(bpm: 50, seconds: Double(5 + (i % 3) * 5)) }
        let ev = run(g.samples)
        #expect(ev.alarms.contains { $0.kind == .denseBurst })
        #expect(!ev.alarms.contains { $0.kind == .earlyWarning })
    }

    @Test("Couplets are logged as two PACs")
    func couplet() throws {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        g.couplet(bpm: 60)
        g.sinus(bpm: 60, seconds: 60)
        let pacs = run(g.samples).pacs
        #expect(pacs.count == 2)
        #expect(pacs.allSatisfy { $0.shape == .couplet && $0.runLength == 2 })
    }

    @Test("Trigeminy raises the burst alarm")
    func trigeminy() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        g.trigeminy(bpm: 60, seconds: 120)
        g.sinus(bpm: 60, seconds: 60)
        let ev = run(g.samples)
        #expect(ev.pacs.count >= 20)
        #expect(ev.alarms.contains { $0.kind == .burst })
        #expect(ev.onsets.isEmpty)
    }

    @Test("A sudden sustained rate change isn't mistaken for extra beats")
    func rateChange() {
        var g = SyntheticRR()
        g.sinus(bpm: 56, seconds: 600)
        g.sinus(bpm: 80, seconds: 600)   // woke up and sat up
        g.sinus(bpm: 56, seconds: 600)
        let ev = run(g.samples)
        #expect(ev.pacs.count <= 1)
        #expect(ev.alarms.isEmpty)
    }

    @Test("AF-like rhythm: onset back-dated, end detected, notification-ready summary")
    func afibEpisode() throws {
        var g = SyntheticRR()
        g.sinus(bpm: 58, seconds: 600)
        let trueOnset = g.t
        g.afib(meanBpm: 95, seconds: 1800)
        let trueEnd = g.t
        g.sinus(bpm: 70, seconds: 600)
        let ev = run(g.samples)
        let onset = try #require(ev.onsets.first)
        #expect(ev.onsets.count == 1)
        #expect(abs(onset.start - trueOnset) < 5)
        #expect(onset.confirmedAt - trueOnset < 90)
        #expect(ev.alarms.contains { $0.kind == .afibOnset })
        let end = try #require(ev.ends.first)
        #expect(abs(end.end! - trueEnd) < 60)
        #expect(abs((end.meanBpm ?? 0) - 95) < 10)
        // Individual extra beats aren't counted inside the episode.
        #expect(!ev.pacs.contains { $0.t > onset.confirmedAt && $0.t < trueEnd })
    }

    @Test("A 20-second irregular run doesn't become an AF episode")
    func shortRunIsNotAF() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 600)
        g.afib(meanBpm: 75, seconds: 20)
        g.sinus(bpm: 60, seconds: 300)
        let ev = run(g.samples)
        #expect(ev.onsets.isEmpty)
        #expect(ev.alarms.contains { $0.kind == .burst })
    }

    @Test("Loose-strap noise pauses detection instead of calling AF")
    func noiseIsNotAF() {
        var g = SyntheticRR()
        g.sinus(bpm: 70, seconds: 600)
        var rng = SplitMix64(seed: 3)
        for _ in 0..<600 { g.beat([270, 300, 330, 360, 420, 510, 540, 600].randomElement(using: &rng)!) }
        g.sinus(bpm: 70, seconds: 600)
        let ev = run(g.samples)
        #expect(ev.onsets.isEmpty)
        #expect(ev.contains { if case .noise = $0 { true } else { false } })
    }

    @Test("Awake, no data for 3 minutes raises the no-signal alarm, once")
    func signalLoss() {
        var d = RhythmDetector(timeZone: pacific)
        d.asleep = false
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 60)
        for s in g.samples { _ = d.process(s) }
        let last = g.t
        #expect(d.tick(now: last + 120).isEmpty)
        let lost = d.tick(now: last + 181)
        #expect(lost.alarms.first?.kind == .signalLost)
        #expect(d.tick(now: last + 300).isEmpty)
        let back = d.process(RRInterval(t: last + 400, ms: 1000))
        #expect(back.contains { if case .signalRestored = $0 { true } else { false } })
    }

    @Test("No-signal alarm fires even if no beat ever arrived")
    func signalLossBeforeFirstBeat() {
        var d = RhythmDetector(timeZone: pacific)
        d.arm(at: 1000)
        #expect(d.tick(now: 1100).isEmpty)
        #expect(d.tick(now: 1181).alarms.first?.kind == .signalLost)
    }

    @Test("Long episodes get a 12-hour notice")
    func longEpisode() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        g.afib(meanBpm: 90, seconds: 12.2 * 3600)
        let ev = run(g.samples)
        #expect(ev.contains { if case .afibLongEpisode = $0 { true } else { false } })
    }
}
