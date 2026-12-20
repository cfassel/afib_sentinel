import Foundation
import Testing
@testable import SentinelCore

/// Synthetic H10 accelerometer at 25 Hz (milli-g), shaped like the Dec 18 and Dec 20 recordings.
struct SyntheticACC {
    enum Pose { case lyingPropped, lyingFlat, standing, walking, sittingReclined, leftSide, rightSide, leftSideFlat }
    var times: [Double] = []
    var samples: [PolarPMD.ACCSample] = []
    var t: Double
    /// Strap worn upside down: the torso axis reads +g when upright.
    var flipped = false
    private var rng = SeededRandom(seed: 3)

    init(start: Double) { t = start }

    mutating func add(_ pose: Pose, seconds: Double) {
        let end = t + seconds
        while t < end {
            var (x, y, z): (Double, Double, Double)
            let noise = { (r: inout SeededRandom) in r.uniform(-4, 4) }
            switch pose {
            case .lyingPropped: (x, y, z) = (-250, 22, 952)
            case .lyingFlat: (x, y, z) = (-30, 40, 980)
            case .sittingReclined: (x, y, z) = (-680, 85, 695)
            case .leftSide: (x, y, z) = (-450, -860, 100)
            case .rightSide: (x, y, z) = (-300, 930, -30)
            case .leftSideFlat: (x, y, z) = (-60, -970, 90)
            case .standing: (x, y, z) = (-965, 0, 210)
            case .walking:
                // Steps at 1.8 Hz bounce along the torso; the body sways side to side at half that.
                let step = sin(2 * .pi * 1.8 * t)
                (x, y, z) = (-980 + 220 * step, 60 * sin(2 * .pi * 0.9 * t), 80 + 90 * sin(2 * .pi * 1.8 * t + 1))
            }
            if flipped { x = -x }
            times.append(t)
            samples.append(PolarPMD.ACCSample(x: Int32(x + noise(&rng)), y: Int32(y + noise(&rng)), z: Int32(z + noise(&rng))))
            t += 0.04
        }
    }
}

/// Small deterministic generator for test noise.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1 }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 11
    }
    mutating func uniform(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * Double(next()) / Double(1 << 53) }
}

@Suite("Posture from the strap's accelerometer")
struct MotionTrackerTests {
    func activity(_ build: (inout SyntheticACC) -> Void) -> Activity {
        var a = SyntheticACC(start: 1_000)
        build(&a)
        var m = MotionTracker()
        m.append(times: a.times, samples: a.samples)
        return m.activity(at: a.t)
    }

    @Test("Lying propped, lying flat and sitting reclined are lying")
    func lying() {
        #expect(activity { $0.add(.lyingPropped, seconds: 30) } == .lying)
        #expect(activity { $0.add(.lyingFlat, seconds: 30) } == .lying)
        #expect(activity { $0.add(.sittingReclined, seconds: 30) } == .lying)
    }

    @Test("Standing still is upright, walking is walking")
    func upright() {
        #expect(activity { $0.add(.standing, seconds: 30) } == .upright)
        #expect(activity { $0.add(.walking, seconds: 30) } == .walking)
    }

    @Test("Strap worn upside down still reads walking")
    func flipped() {
        #expect(activity { $0.flipped = true; $0.add(.walking, seconds: 30) } == .walking)
    }

    @Test("Standing still for 8 s, then moving for 3 s, isn't walking yet (Dec 18, 2:40:15)")
    func jolt() {
        #expect(activity { $0.add(.standing, seconds: 20); $0.add(.walking, seconds: 3) } == .upright)
        // Ten seconds into a walk it is.
        #expect(activity { $0.add(.standing, seconds: 20); $0.add(.walking, seconds: 10) } == .walking)
    }

    @Test("Just got up from lying: not walking until most of the 12 s is upright")
    func gettingUp() {
        #expect(activity { $0.add(.lyingPropped, seconds: 30); $0.add(.walking, seconds: 4) } == .lying)
    }

    @Test("No data, or data that stopped coming, is unknown")
    func unknown() {
        #expect(MotionTracker().activity(at: 1_000) == .unknown)
        var a = SyntheticACC(start: 1_000)
        a.add(.walking, seconds: 30)
        var m = MotionTracker()
        m.append(times: a.times, samples: a.samples)
        #expect(m.activity(at: a.t + 10) == .unknown)
    }

    @Test("Reads acc.csv")
    func parse() {
        let csv = "t_utc_ms,x_mg,y_mg,z_mg\n1797739169488,-935,-31,310\n1797739169528,-930,-35,306\n"
        let (t, s) = ACCFiles.parse(Data(csv.utf8))
        #expect(t == [1797739169.488, 1797739169.528])
        #expect(s.first == PolarPMD.ACCSample(x: -935, y: -31, z: 310))
        #expect(ACCFiles.looksLikeACC(Substring(csv)))
    }
}

@Suite("Posture-aware alarms")
struct PostureAlarmTests {
    /// Sinus, then 3 early beats in 50 s (an early warning at the third), with the wearer in `pose`
    /// throughout. Returns the events.
    func earlyWarning(pose: SyntheticACC.Pose, asleep: Bool = true) -> [DetectorEvent] {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<3 { g.pac(bpm: 60, coupling: 0.6); g.sinus(bpm: 60, seconds: 25) }
        var a = SyntheticACC(start: g.samples.first!.t - 5)
        a.add(pose, seconds: g.samples.last!.t - a.t + 5)
        var d = RhythmDetector(config: DetectorConfig(), timeZone: pacific)
        d.asleep = asleep
        return d.replay(beats: g.samples, accTimes: a.times, accSamples: a.samples)
    }

    func buzzes(_ ev: [DetectorEvent]) -> [AlarmTrigger] {
        ev.compactMap { if case .alarmSuppressed(let a, .walking) = $0 { a } else { nil } }
    }

    @Test("Lying down: the alarm sounds")
    func lying() {
        let ev = earlyWarning(pose: .lyingPropped)
        #expect(ev.alarms.count == 1)
        #expect(ev.alarms.first?.activity == .lying)
        #expect(buzzes(ev).isEmpty)
    }

    @Test("Standing still: the alarm sounds")
    func standing() {
        let ev = earlyWarning(pose: .standing)
        #expect(ev.alarms.count == 1)
        #expect(ev.alarms.first?.activity == .upright)
    }

    @Test("Up and walking: no alarm, one buzz, logged")
    func walking() {
        let ev = earlyWarning(pose: .walking)
        #expect(ev.alarms.isEmpty)
        #expect(buzzes(ev).count == 1)
        #expect(buzzes(ev).first?.kind == .earlyWarning)
        #expect(ev.compactMap { if case .alarmSuppressed = $0 { $0.record.detail } else { nil } }.first?.hasPrefix("walking: ") == true)
    }

    @Test("No accelerometer: the alarm sounds")
    func noAccelerometer() {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<3 { g.pac(bpm: 60, coupling: 0.6); g.sinus(bpm: 60, seconds: 25) }
        let ev = run(g.samples)
        #expect(ev.alarms.count == 1)
        #expect(ev.alarms.first?.activity == .unknown)
    }

    @Test("Awake, walking doesn't matter: the app gets the alarm (and only vibrates)")
    func awake() {
        let ev = earlyWarning(pose: .walking, asleep: false)
        #expect(ev.alarms.count == 1)
    }
}

// MARK: - Real recordings

extension Recordings {
    /// Beats, ECG and accelerometer of a phone recording between two times (ECG and accelerometer only
    /// for that stretch, to keep the tests quick).
    static func phoneStretch(_ id: String, from: Double, to: Double)
        throws -> (beats: [RRInterval], ecgTimes: [Double], ecgUV: [Int32], accTimes: [Double], acc: [PolarPMD.ACCSample]) {
        let folder = phone(id)
        let beats = try RRImport.read(url: folder.appendingPathComponent("rr.csv")).filter { $0.t >= from && $0.t <= to }
        var et: [Double] = [], ev: [Int32] = []
        let ecgDir = folder.appendingPathComponent("ecg")
        for name in try FileManager.default.contentsOfDirectory(atPath: ecgDir.path).sorted() where name.hasSuffix(".csv") {
            let url = ecgDir.appendingPathComponent(name)
            guard let r = ECGFiles.timeRange(of: url), r.upperBound >= from, r.lowerBound <= to else { continue }
            let e = ECGFiles.parse(try Data(contentsOf: url))
            for (t, v) in zip(e.times, e.microvolts) where t >= from && t <= to {
                et.append(t)
                ev.append(v)
            }
        }
        let a = ACCFiles.parse(try Data(contentsOf: folder.appendingPathComponent("acc.csv")))
        let lo = a.times.firstIndex { $0 >= from } ?? a.times.count
        let hi = a.times.firstIndex { $0 > to } ?? a.times.count
        return (beats, et, ev, Array(a.times[lo..<hi]), Array(a.samples[lo..<hi]))
    }
}

@Suite("Real recordings: posture-aware alarms")
struct RealPostureAlarmTests {
    static let night18 = "2026-12-17_214946"
    static let night20 = "2026-12-19_195930"

    /// Replays like the phone asleep, with alarms walked off in about 45 s.
    func replay(_ id: String, from: Double, to: Double, earlyWarning: (count: Int, minutes: Double))
        throws -> (events: [DetectorEvent], detector: RhythmDetector) {
        let s = try Recordings.phoneStretch(id, from: from, to: to)
        try #require(!s.ecgTimes.isEmpty && !s.accTimes.isEmpty)
        var c = DetectorConfig()
        c.quietWindow = .allDay
        c.earlyWarningCount = earlyWarning.count
        c.earlyWarningWindowSeconds = earlyWarning.minutes * 60
        var d = RhythmDetector(config: c, timeZone: pacific)
        d.assumedAlarmSeconds = 45
        let ev = d.replay(beats: s.beats, ecgTimes: s.ecgTimes, ecgMicrovolts: s.ecgUV,
                          accTimes: s.accTimes, accSamples: s.acc)
        return (ev, d)
    }

    func buzzes(_ ev: [DetectorEvent]) -> [AlarmTrigger] {
        ev.compactMap { if case .alarmSuppressed(let a, .walking) = $0 { a } else { nil } }
    }

    @Test("Dec 18: standing still at 2:40:15, the 449 ms early beat that started AFib sounds the alarm",
          .enabled(if: Recordings.phoneAvailable(night18)))
    func dec18() throws {
        // The phone then warned at 3 early beats in 8 minutes.
        let (ev, _) = try replay(Self.night18, from: Recordings.at(18, "01:30:00"), to: Recordings.at(18, "02:50:00"),
                                 earlyWarning: (3, 8))
        let pac = try #require(ev.pacs.first { abs($0.t - Recordings.at(18, "02:40:15")) < 1 })
        #expect(abs(pac.rrMs - 449) < 5)
        // The cooldown held this one ("cooldown: 7 early beats in 8 min").
        let alarm = try #require(ev.alarms.first { $0.t >= pac.t && $0.t - pac.t < 3 })
        #expect(alarm.kind == .earlyWarning)
        #expect(alarm.activity == .upright)
        // 2:36:19, lying: sounds, as it did.
        #expect(ev.alarms.contains { abs($0.t - Recordings.at(18, "02:36:19")) < 2 && $0.activity == .lying })
    }

    @Test("Dec 20: alarms while lying or sitting still, one buzz each while walking 12:50–1:15 am",
          .enabled(if: Recordings.phoneAvailable(night20)))
    func dec20() throws {
        // The phone then warned at 2 early beats in 8 minutes.
        let (ev, _) = try replay(Self.night20, from: Recordings.at(20, "00:00:00"), to: Recordings.at(20, "01:20:00"),
                                 earlyWarning: (2, 8))
        let window = Recordings.at(20, "00:50:00")...Recordings.at(20, "01:15:00")
        let alarms = ev.alarms.filter { window.contains($0.t) && $0.kind != .lowRate }
        // 12:50:41 lying propped and 1:09:22 sitting back, still: both woke you, both still sound.
        #expect(alarms.count == 2)
        #expect(alarms.contains { abs($0.t - Recordings.at(20, "00:50:41")) < 2 })
        #expect(alarms.contains { abs($0.t - Recordings.at(20, "01:09:22")) < 2 })
        // 12:54:10 and 1:11:21, walking (the cooldown held both): a buzz, no alarm.
        let held = buzzes(ev).filter { window.contains($0.t) }
        #expect(held.count == 2)
        #expect(held.contains { abs($0.t - Recordings.at(20, "00:54:10")) < 2 })
        #expect(held.contains { abs($0.t - Recordings.at(20, "01:11:21")) < 2 })
        // 12:50:48, while the 12:50:41 alarm sounded: it just keeps that alarm going.
        #expect(ev.contains { if case .alarmExtended(let a) = $0 { abs(a.t - Recordings.at(20, "00:50:48")) < 2 } else { false } })
    }
}
