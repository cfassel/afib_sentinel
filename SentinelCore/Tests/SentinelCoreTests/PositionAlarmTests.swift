import Foundation
import Testing
@testable import SentinelCore

/// A calibration made from the synthetic poses (`SyntheticACC`).
func syntheticCalibration() -> PostureCalibration? {
    var a = SyntheticACC(start: 1_000)
    for pose in [SyntheticACC.Pose.lyingPropped, .lyingFlat, .leftSide, .rightSide] {
        a.add(.walking, seconds: 1.5)   // rolling over
        a.add(pose, seconds: 8)
    }
    var c = PostureCalibrator()
    c.append(times: a.times, samples: a.samples)
    return c.calibration
}

@Suite("Posture calibration")
struct PostureCalibrationTests {
    @Test("Angles: torso raised and rolled")
    func angles() {
        #expect(abs(Gravity(x: -980, y: 0, z: 0).incline - 90) < 0.1)
        #expect(abs(Gravity(x: 0, y: 0, z: 980).incline) < 0.1)
        #expect(abs(Gravity(x: 0, y: 980, z: 0).roll - 90) < 0.1)
        #expect(abs(Gravity(x: 0, y: -980, z: 0).roll + 90) < 0.1)
    }

    @Test("Propped, flat, left, right: about 4 × 6 s, and it survives the event log")
    func calibrate() throws {
        let c = try #require(syntheticCalibration())
        #expect(c.left.roll < -60)
        #expect(c.right.roll > 60)
        let flat = try #require(c.flatBelow)
        #expect(flat > c.flat.incline && flat < c.propped.incline)
        let back = try #require(PostureCalibration(eventDetail: c.eventDetail, t: c.t))
        #expect(abs(back.right.y - c.right.y) < 1)
    }

    @Test("Staying on the left side for the right-side step fails, saying why")
    func wrongSide() {
        var a = SyntheticACC(start: 1_000)
        for pose in [SyntheticACC.Pose.lyingPropped, .lyingFlat, .leftSide] {
            a.add(.walking, seconds: 1.5)
            a.add(pose, seconds: 8)
        }
        a.add(.leftSide, seconds: 50)
        var c = PostureCalibrator()
        c.append(times: a.times, samples: a.samples)
        #expect(c.calibration == nil)
        #expect(c.step == nil)
        #expect(c.problem?.contains("left side") == true)
    }

    @Test("Readings: back, flat, sides, bent forward, and a strap now worn the other way up")
    func readings() throws {
        let c = try #require(syntheticCalibration())
        func read(_ x: Double, _ y: Double, _ z: Double) -> PostureReading {
            PostureMath.reading(Gravity(x: x, y: y, z: z), calibration: c)
        }
        let propped = read(-250, 22, 952)
        #expect(propped.posture == .back && propped.flat == false && propped.calibrated)
        #expect(read(-30, 40, 980).flat == true)
        #expect(read(-450, -860, 100).posture == .left)
        #expect(read(-300, 930, -30).posture == .right)
        #expect(read(-600, 0, -780).posture == .upright)   // sitting bent forward
        let flipped = read(250, -22, 952)
        #expect(!flipped.calibrated)
        #expect(flipped.flat == nil)
    }
}

@Suite("Position alarm")
struct PositionAlarmTests {
    /// Asleep (unless `awake`), calibrated (unless told not to), alarms at any time of day.
    func run(_ build: (inout SyntheticACC) -> Void, awake: Bool = false, calibrated: Bool = true,
             beats: [RRInterval] = [], alarmSeconds: Double? = 0) -> (events: [DetectorEvent], acc: SyntheticACC) {
        var a = SyntheticACC(start: 10_000)
        build(&a)
        var c = DetectorConfig()
        c.quietWindow = .allDay
        var d = RhythmDetector(config: c, timeZone: pacific)
        d.asleep = !awake
        d.assumedAlarmSeconds = alarmSeconds
        if calibrated { d.postureCalibration = syntheticCalibration() }
        if beats.isEmpty {
            var ev: [DetectorEvent] = []
            var i = 0
            while i < a.times.count {
                let j = min(a.times.count, i + 25)   // one-second frames, as the strap sends them
                ev += d.processACC(times: Array(a.times[i..<j]), samples: Array(a.samples[i..<j]))
                i = j
            }
            return (ev, a)
        }
        return (d.replay(beats: beats, accTimes: a.times, accSamples: a.samples), a)
    }

    func positionAlarms(_ ev: [DetectorEvent]) -> [AlarmTrigger] { ev.alarms.filter { $0.kind == .position } }
    func cleared(_ ev: [DetectorEvent]) -> [Double] { ev.compactMap { if case .positionCleared(let t) = $0 { t } else { nil } } }

    @Test("Right side for 15 s sounds it within 20 s of rolling over; rolling back stops it")
    func rightSide() throws {
        var rolledRight = 0.0, rolledBack = 0.0
        let (ev, _) = run {
            $0.add(.lyingPropped, seconds: 60)
            rolledRight = $0.t
            $0.add(.rightSide, seconds: 40)
            rolledBack = $0.t
            $0.add(.lyingPropped, seconds: 30)
        }
        let alarm = try #require(positionAlarms(ev).first)
        #expect(alarm.t - rolledRight >= 15 && alarm.t - rolledRight <= 20)
        #expect(alarm.reason.hasPrefix("On your right side"))
        #expect(positionAlarms(ev).count == 1)
        let stop = try #require(cleared(ev).first)
        #expect(stop - rolledBack <= 10)
        #expect(ev.contains { if case .posture(_, let r) = $0 { r.posture == .right } else { false } })
    }

    @Test("Under 15 s on the right side: no alarm")
    func briefly() {
        let (ev, _) = run {
            $0.add(.lyingPropped, seconds: 60)
            $0.add(.rightSide, seconds: 12)
            $0.add(.lyingPropped, seconds: 60)
        }
        #expect(positionAlarms(ev).isEmpty)
    }

    @Test("Flat for a minute sounds it, still flat on the left side too; propping back up stops it")
    func flat() throws {
        var wentFlat = 0.0
        let (ev, _) = run {
            $0.add(.lyingPropped, seconds: 60)
            wentFlat = $0.t
            $0.add(.lyingFlat, seconds: 40)
            $0.add(.leftSideFlat, seconds: 40)   // rolling onto a side while flat keeps the clock going
            $0.add(.lyingPropped, seconds: 30)
        }
        let alarm = try #require(positionAlarms(ev).first)
        #expect(alarm.t - wentFlat >= 60 && alarm.t - wentFlat <= 66)
        #expect(alarm.reason.hasPrefix("Lying flat"))
        #expect(cleared(ev).count == 1)
    }

    @Test("Awake, or without a calibration: postures logged, no alarm")
    func notWatching() {
        let roll: (inout SyntheticACC) -> Void = {
            $0.add(.lyingPropped, seconds: 60)
            $0.add(.rightSide, seconds: 60)
        }
        #expect(positionAlarms(run(roll, awake: true).events).isEmpty)
        let uncalibrated = run(roll, calibrated: false).events
        #expect(positionAlarms(uncalibrated).isEmpty)
        #expect(uncalibrated.contains { if case .posture(_, let r) = $0 { r.posture == .side } else { false } })
    }

    @Test("A heart alarm already sounding comes first; the position alarm follows once it stops")
    func heartFirst() throws {
        var g = SyntheticRR(start: 10_000)
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<3 { g.pac(bpm: 60); g.sinus(bpm: 60, seconds: 5) }   // early warning at about 315 s
        g.sinus(bpm: 60, seconds: 200)
        let (ev, _) = run({
            $0.add(.lyingPropped, seconds: 305)
            $0.add(.rightSide, seconds: 200)
        }, beats: g.samples, alarmSeconds: 60)
        let heart = try #require(ev.alarms.first { $0.kind == .earlyWarning })
        #expect(ev.contains { if case .alarmExtended(let a) = $0 { a.kind == .position } else { false } })
        let position = try #require(positionAlarms(ev).first)
        #expect(position.t - heart.t >= 60 && position.t - heart.t < 65)
    }
}

@Suite("Real recordings: posture")
struct RealPostureTests {
    static let night13 = "2026-12-12_225350"

    @Test("Dec 13: the roll onto a side at 2:09, 8 minutes before AFib, is logged",
          .enabled(if: Recordings.phoneAvailable(night13)))
    func dec13() throws {
        let s = try Recordings.phoneStretch(Self.night13, from: Recordings.at(13, "01:45:00"), to: Recordings.at(13, "02:20:00"))
        var d = Recordings.detector()
        let ev = d.replay(beats: s.beats, accTimes: s.accTimes, accSamples: s.acc)
        let roll = try #require(ev.compactMap { e -> (Double, PostureReading)? in
            if case .posture(let t, let r) = e, r.posture == .side { (t, r) } else { nil }
        }.first)
        #expect(abs(roll.0 - Recordings.at(13, "02:09:37")) < 10)
        #expect(roll.1.roll < -60)
    }
}
