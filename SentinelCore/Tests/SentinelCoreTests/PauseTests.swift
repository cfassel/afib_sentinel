import Foundation
import Testing
@testable import SentinelCore

/// Builds the strap's R-R stream and a matching ECG from the heart's true beat times.
struct PauseScenario {
    static let start = 1_796_623_200.0
    /// The H10 reports each R-R interval this long after the ECG shows the beat (Dec 10: 2.65–7.5 s).
    static let strapDelay = 2.7
    var trueBeats: [Double] = []
    /// Beats that show in the ECG but that the strap never reports (smaller, different shape).
    var hiddenECGBeats: [Double] = []
    /// Indexes of true beats drawn with a different shape (inverted, no P wave), like an extra beat.
    var oddBeats: Set<Int> = []
    /// R-R stream as the strap reports it (may skip beats it missed, or invent some).
    var strap: [RRInterval] = []
    var artifact: [ClosedRange<Double>] = []
    var noise: [ClosedRange<Double>] = []
    /// Movement that shifts the baseline by `uv` over 0.3 s starting at `t` (it stays shifted).
    var swings: [(t: Double, uv: Double)] = []
    /// Beats in these times have no P wave; in `fibrillating` the baseline wavers as in AFib.
    var noP: [ClosedRange<Double>] = []
    /// Beats in these times have their P wave upside down (as after a change of position or electrode).
    var invertedP: [ClosedRange<Double>] = []
    var fibrillating: [ClosedRange<Double>] = []
    private var seed: UInt64 = 42

    private mutating func jitter() -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Double(seed >> 11) / Double(1 << 53) * 2 - 1
    }

    /// Beats about every `interval` seconds for `seconds`, with the usual beat-to-beat variation.
    mutating func regular(_ seconds: Double, interval: Double = 1.0) {
        let from = trueBeats.last ?? Self.start
        var t = from
        var k = Double(trueBeats.count)
        while true {
            let step = interval * (1 + 0.04 * sin(k * 0.9) + 0.03 * jitter())
            guard t + step <= from + seconds else { break }
            t += step
            k += 1
            trueBeats.append(t)
        }
    }

    /// The heart really stops for `seconds` before the next beat.
    mutating func truePause(_ seconds: Double) {
        trueBeats.append((trueBeats.last ?? Self.start) + seconds)
    }

    /// An early beat at `fraction` of the usual interval, then a longer one back to the rhythm.
    mutating func earlyBeat(fraction: Double = 0.55, interval: Double = 1.0) {
        let last = trueBeats.last ?? Self.start
        trueBeats.append(last + fraction * interval)
        trueBeats.append(last + 2 * interval)
    }

    /// An early beat at `fraction` of the usual interval that resets the rhythm, as an early beat (PAC)
    /// usually does: the next beat comes about one usual interval later, not on the old schedule.
    mutating func resettingEarlyBeat(fraction: Double = 0.5, interval: Double = 1.0) {
        let last = trueBeats.last ?? Self.start
        trueBeats.append(last + fraction * interval)
        trueBeats.append(last + (fraction + 1.05) * interval)
    }

    /// Strap R-R from true beats, skipping those in `missed` (it reports one long interval instead).
    mutating func makeStrap(missing missed: Set<Int> = []) {
        makeStrap(reporting: trueBeats.enumerated().filter { !missed.contains($0.offset) }.map(\.element))
    }

    /// Strap R-R from whatever beat times it detected, reported `strapDelay` late.
    mutating func makeStrap(reporting beats: [Double]) {
        strap = zip(beats, beats.dropFirst()).map { RRInterval(t: $1 + Self.strapDelay, ms: ($1 - $0) * 1000) }
    }

    func ecg() -> ([Double], [Int32]) {
        let rate = 130.0
        var times: [Double] = [], uv: [Int32] = []
        var t = Self.start
        var k = 0
        var h = 0
        let end = (trueBeats.last ?? Self.start) + 5
        var n: UInt64 = 7
        while t < end {
            while k + 1 < trueBeats.count, trueBeats[k + 1] <= t { k += 1 }
            var v = 0.0
            for j in max(0, k - 1)...min(trueBeats.count - 1, k + 2) {
                if oddBeats.contains(j) {
                    v -= 0.7 * SyntheticECG.qrst(at: t - trueBeats[j])
                } else {
                    v += SyntheticECG.qrst(at: t - trueBeats[j])
                    if !noP.contains(where: { $0.contains(trueBeats[j]) }) {
                        let sign: Double = invertedP.contains(where: { $0.contains(trueBeats[j]) }) ? -1 : 1
                        v += sign * SyntheticECG.pWave(at: t - trueBeats[j])
                    }
                }
            }
            while h < hiddenECGBeats.count, hiddenECGBeats[h] < t - 1 { h += 1 }
            for j in h..<min(hiddenECGBeats.count, h + 2) { v -= 0.7 * SyntheticECG.qrst(at: t - hiddenECGBeats[j]) }
            v += SyntheticECG.wander(at: t)
            if fibrillating.contains(where: { $0.contains(t) }) { v += SyntheticECG.fibrillation(at: t) }
            for sw in swings where t > sw.t {
                let x = min(1, (t - sw.t) / 0.3)
                v += sw.uv * (1 - cos(.pi * x)) / 2
            }
            if artifact.contains(where: { $0.contains(t) }) { v += 12_000 * sin(2 * .pi * 2.3 * t) }
            if noise.contains(where: { $0.contains(t) }) {
                n = n &* 6364136223846793005 &+ 1442695040888963407
                v += 500 * (Double(n >> 11) / Double(1 << 53) * 2 - 1)
            }
            times.append(t)
            uv.append(Int32(v.rounded()))
            t += 1 / rate
        }
        return (times, uv)
    }

    func replay(withECG: Bool = true, config: DetectorConfig = DetectorConfig(),
                prepare: (inout RhythmDetector) -> Void = { _ in }) -> [DetectorEvent] {
        var d = RhythmDetector(config: config, timeZone: pacific)
        prepare(&d)
        if withECG {
            let (t, v) = ecg()
            return d.replay(beats: strap, ecgTimes: t, ecgMicrovolts: v)
        }
        return d.replay(beats: strap)
    }
}

extension Array where Element == DetectorEvent {
    var pauses: [(t: Double, ms: Double, check: PauseCheck)] {
        compactMap { if case .pause(let t, let ms, let c) = $0 { (t, ms, c) } else { nil } }
    }
    var missedBeats: [(t: Double, ms: Double, n: Int)] {
        compactMap { if case .missedBeats(let t, let ms, let n) = $0 { (t, ms, n) } else { nil } }
    }
    var extraBeats: [EctopicBeat] { compactMap { if case .ectopic(let b) = $0 { b } else { nil } } }
    var ruledOut: [EctopicBeat] { compactMap { if case .ectopicRuledOut(let b) = $0 { b } else { nil } } }
}

@Suite("Pauses")
struct PauseTests {
    @Test("Strap skips 4 beats and reports 5 s: the ECG shows the beats, so it's not a pause")
    func strapMissedBeats() {
        var s = PauseScenario()
        s.regular(180)
        s.makeStrap(missing: [100, 101, 102, 103])
        let ev = s.replay()
        #expect(ev.pauses.isEmpty)
        let m = ev.missedBeats
        #expect(m.count == 1)
        #expect(m.first?.n == 4)
        #expect(abs((m.first?.ms ?? 0) - 5000) < 300)
    }

    @Test("A real 3-second pause is confirmed by the ECG")
    func realPause() throws {
        var s = PauseScenario()
        s.regular(100)
        s.truePause(3)
        s.regular(80)
        s.makeStrap()
        let ev = s.replay()
        let p = try #require(ev.pauses.first)
        #expect(ev.pauses.count == 1)
        #expect(p.check == .ecgConfirmed)
        #expect(abs(p.ms - 3000) < 1)
        #expect(ev.missedBeats.isEmpty)
    }

    @Test("Movement artifact over the interval: reported as unreadable, not confirmed")
    func pauseDuringMovement() throws {
        var s = PauseScenario()
        s.regular(180)
        s.makeStrap(missing: [100, 101, 102])
        // True beats 100–102 sit under artifact; the boundary beats 99 and 103 stay clean.
        let t0 = s.trueBeats[99]
        s.artifact = [(t0 + 0.4)...(t0 + 3.4)]
        let ev = s.replay()
        let p = try #require(ev.pauses.first)
        #expect(p.check == .ecgUnreadable)
        #expect(ev.missedBeats.isEmpty)
    }

    @Test("Without ECG a long interval is reported from the R-R value alone")
    func noECG() throws {
        var s = PauseScenario()
        s.regular(100)
        s.truePause(3)
        s.regular(80)
        s.makeStrap()
        let ev = s.replay(withECG: false)
        #expect(ev.pauses.count == 1)
        #expect(ev.pauses.first?.check == .noECG)
    }

    @Test("No pauses in the first 60 s after connecting")
    func settleAfterConnecting() {
        var s = PauseScenario()
        s.regular(30)
        s.truePause(4)
        s.regular(120)
        s.makeStrap()
        #expect(s.replay().pauses.isEmpty)

        // Same after a reconnect mid-recording.
        var r = PauseScenario()
        r.regular(200)
        r.truePause(4)
        r.regular(100)
        r.makeStrap()
        let reconnect = r.trueBeats[180]
        #expect(r.replay(prepare: { $0.noteConnected(at: reconnect) }).pauses.isEmpty)
        #expect(r.replay().pauses.count == 1)
    }

    @Test("No pause from an interval that follows a data gap (late packets)")
    func noPauseAfterDataGap() {
        var s = PauseScenario()
        s.regular(180)
        s.makeStrap(missing: [101, 102, 103])
        // Packets arrive 4 s late: the beat before the long interval jumps forward in time.
        if let i = s.strap.firstIndex(where: { $0.ms > 3500 }) {
            let late = s.strap[i - 1]
            s.strap[i - 1] = RRInterval(t: late.t + 4, ms: late.ms)
            let long = s.strap[i]
            s.strap[i] = RRInterval(t: long.t + 4, ms: long.ms)
            for j in (i + 1)..<s.strap.count { s.strap[j] = RRInterval(t: s.strap[j].t + 4, ms: s.strap[j].ms) }
        }
        let ev = s.replay(withECG: false)
        #expect(ev.pauses.isEmpty)
    }
}

@Suite("Extra beats checked against the ECG")
struct ExtraBeatECGTests {
    static var allDay: DetectorConfig {
        var c = DetectorConfig()
        c.quietWindow = .allDay
        return c
    }

    @Test("The strap's beat times are lined up with the ECG")
    func alignment() throws {
        var s = PauseScenario()
        s.regular(120)
        s.makeStrap()
        var d = RhythmDetector(config: DetectorConfig(), timeZone: pacific)
        let (t, v) = s.ecg()
        _ = d.replay(beats: s.strap, ecgTimes: t, ecgMicrovolts: v)
        let off = try #require(d.ecgOffset)
        #expect(abs(off - PauseScenario.strapDelay) < 0.03)
    }

    @Test("Real early beats are confirmed by the ECG and raise the early warning")
    func realEarlyBeats() {
        var s = PauseScenario()
        s.regular(120)
        for _ in 0..<3 { s.earlyBeat(); s.regular(40) }
        s.makeStrap()
        let ev = s.replay(config: Self.allDay)
        #expect(ev.extraBeats.filter { $0.kind == .pac }.count == 3)
        #expect(ev.extraBeats.allSatisfy { $0.check == .ecgConfirmed })
        #expect(ev.alarms.contains { $0.kind == .earlyWarning })
    }

    @Test("Strap glitches (a beat the ECG doesn't have) are ruled out and raise no alarm")
    func strapGlitches() {
        var s = PauseScenario()
        s.regular(120)
        var split: [Int] = []
        for _ in 0..<3 {
            split.append(s.trueBeats.count)
            s.regular(40)
        }
        // At each split the strap reports an extra beat 45% into the interval: it isn't in the ECG.
        var reported = s.trueBeats
        for i in split.reversed() {
            reported.insert(s.trueBeats[i] + 0.45 * (s.trueBeats[i + 1] - s.trueBeats[i]), at: i + 1)
        }
        s.makeStrap(reporting: reported)
        let ev = s.replay(config: Self.allDay)
        #expect(ev.ruledOut.count >= 3)
        #expect(!ev.extraBeats.contains { $0.kind == .pac && $0.counted })
        #expect(ev.alarms.isEmpty)

        // The same R-R stream without ECG would have alarmed.
        #expect(s.replay(withECG: false, config: Self.allDay).alarms.contains { $0.kind == .earlyWarning || $0.kind == .burst })
    }

    @Test("Early beats the ECG can't check count as unconfirmed: 3 at 50% of the usual interval raise the early warning")
    func noisyECG() {
        var s = PauseScenario()
        s.regular(120)
        for _ in 0..<3 {
            let t = s.trueBeats.last!
            s.noise.append((t - 2)...(t + 4))
            s.resettingEarlyBeat(fraction: 0.5)
            s.regular(40)
        }
        s.makeStrap()
        let ev = s.replay(config: Self.allDay)
        let pacs = ev.extraBeats.filter { $0.kind == .pac }
        #expect(pacs.count == 3)
        #expect(pacs.allSatisfy { $0.check == .ecgUnreadable && $0.confidence == .unconfirmed })
        #expect(ev.alarms.contains { $0.kind == .earlyWarning })
        #expect(pacs.allSatisfy { DetectorEvent.ectopic($0).record.detail.contains("confidence=unconfirmed") })
    }

    @Test("An early interval over an unreadable ECG whose next beat lands on schedule is movement, not a beat")
    func noisyECGOnSchedule() {
        var s = PauseScenario()
        s.regular(120)
        for _ in 0..<3 {
            let t = s.trueBeats.last!
            s.noise.append((t - 2)...(t + 4))
            s.earlyBeat()  // the beat after lands two usual intervals after the one before
            s.regular(40)
        }
        s.makeStrap()
        let ev = s.replay(config: Self.allDay)
        #expect(!ev.extraBeats.contains { $0.counted })
        #expect(ev.ruledOut.filter { $0.check == .artifact }.count == 3)
        #expect(ev.alarms.isEmpty)
    }

    @Test("A couplet whose first beat is odd-shaped and second normal counts as one extra beat")
    func oddThenNormalCouplet() {
        var s = PauseScenario()
        s.regular(120)
        // An odd early beat at 0.5 s, then a normal-looking beat 0.65 s later, then back to the rhythm.
        let last = s.trueBeats.last!
        s.oddBeats.insert(s.trueBeats.count)
        s.trueBeats += [last + 0.5, last + 1.15]
        s.regular(40)
        s.makeStrap()
        let ev = s.replay()
        let pacs = ev.extraBeats.filter { $0.kind == .pac }
        #expect(pacs.count == 1)
        #expect(pacs.first?.shape == .earlyThenNormal)
        // From the R-R values alone it's a couplet: two early beats.
        #expect(s.replay(withECG: false).extraBeats.filter { $0.shape == .couplet }.count == 2)

        // When both beats look normal the ECG can't tell them apart: still two.
        var n = PauseScenario()
        n.regular(120)
        let l = n.trueBeats.last!
        n.trueBeats += [l + 0.5, l + 1.15]
        n.regular(40)
        n.makeStrap()
        #expect(n.replay().extraBeats.filter { $0.shape == .couplet }.count == 2)
    }

    @Test("A doubled interval with an extra beat in the ECG is confirmed; one without is ruled out")
    func hiddenBeats() {
        var s = PauseScenario()
        s.regular(120)
        // An extra beat the strap misses: the ECG shows it, the strap reports ~2x.
        var last = s.trueBeats.last!
        s.hiddenECGBeats.append(last + 0.5)
        s.trueBeats.append(last + 2.0)
        s.regular(40)
        // A beat that simply didn't happen: ~2x with nothing inside.
        last = s.trueBeats.last!
        s.trueBeats.append(last + 2.0)
        s.regular(40)
        s.makeStrap()
        let ev = s.replay()
        let hidden = ev.extraBeats.filter { $0.kind == .hiddenBeat }
        #expect(hidden.count == 1)
        #expect(hidden.first?.check == .ecgConfirmed)
        #expect(ev.ruledOut.filter { $0.kind == .hiddenBeat }.count == 1)
    }
}

@Suite("Beats the strap skips, found in the ECG")
struct BeatsBetweenTests {
    /// Regular rhythm with an extra beat that only the ECG shows, `at` seconds into the interval
    /// after true beat `k`; the strap reports the two normal beats around it as one ordinary interval.
    /// Wide extra beats squeezed between beats `k` and the next, which come `delay` s late, as after a
    /// real one (Dec 10–11, 23:18:33: 12% late). With no delay the rhythm is untouched, as after movement.
    static func scenario(at fraction: Double = 0.55, beats k: [Int] = [100], delay: Double = 0.12) -> PauseScenario {
        var s = PauseScenario()
        s.regular(180)
        for i in k.sorted() {
            s.hiddenECGBeats.append(s.trueBeats[i] + fraction * (s.trueBeats[i + 1] - s.trueBeats[i]))
            for j in (i + 1)..<s.trueBeats.count { s.trueBeats[j] += delay }
        }
        s.makeStrap()
        return s
    }

    @Test("An extra beat squeezed between two normal beats is found and counted (Dec 10, 23:18:33)")
    func foundBetweenBeats() throws {
        let s = Self.scenario()
        let ev = s.replay()
        let found = ev.extraBeats.filter { $0.shape == .betweenBeats }
        try #require(found.count == 1)
        let b = found[0]
        #expect(b.kind == .hiddenBeat)
        #expect(b.check == .ecgConfirmed)
        #expect(b.ecgShape == "different")
        // Reported on the strap's clock, at the extra beat itself.
        #expect(abs(b.t - (s.hiddenECGBeats[0] + PauseScenario.strapDelay)) < 0.1)
        let ms = (s.trueBeats[101] - s.trueBeats[100]) * 1000
        #expect(abs((b.couplingMs ?? 0) - 0.55 * ms) < 80)
        // The strap's own R-R stream shows nothing: without ECG it's invisible.
        #expect(s.replay(withECG: false).extraBeats.isEmpty)
    }

    @Test("Early or late in the interval, it's still found")
    func earlyAndLate() {
        for fraction in [0.35, 0.68] {
            let ev = Self.scenario(at: fraction).replay()
            #expect(ev.extraBeats.filter { $0.shape == .betweenBeats }.count == 1, "at \(fraction)")
        }
    }

    @Test("Eight of them in five minutes raise the dense extra-beat alarm")
    func denseBurst() {
        var c = DetectorConfig()
        c.quietWindow = .allDay
        let ev = Self.scenario(beats: Array(stride(from: 60, to: 140, by: 10))).replay(config: c)
        #expect(ev.extraBeats.filter { $0.shape == .betweenBeats }.count == 8)
        #expect(ev.alarms.contains { $0.kind == .denseBurst })
    }

    @Test("Clean rhythm, noise, artifact and baseline swings: nothing found")
    func noFalseHits() {
        var s = PauseScenario()
        s.regular(600)
        // Noise and movement in different places, each well inside an interval.
        for (i, k) in [150, 250, 350, 450].enumerated() {
            let t = s.trueBeats[k] + 0.3
            switch i {
            case 0: s.noise.append(t...(t + 3))
            case 1: s.artifact.append(t...(t + 0.4))
            default: s.swings.append((t, i == 2 ? 1800 : -1800))
            }
        }
        s.makeStrap()
        #expect(!s.replay().extraBeats.contains { $0.shape == .betweenBeats })
    }
}

extension PauseScenario {
    /// Intervals an irregular rhythm might have, in seconds.
    static let uneven = [0.82, 0.55, 0.98, 0.61, 0.47, 0.9, 0.58, 1.05, 0.7, 0.5, 0.86, 0.6]

    /// AFib for `seconds`: irregular and never repeating (unlike `irregular`, a fixed 12-beat cycle,
    /// which the entropy check rightly doesn't call AFib).
    mutating func fibrillation(_ seconds: Double) {
        let end = (trueBeats.last ?? Self.start) + seconds
        var t = trueBeats.last ?? Self.start
        while true {
            t += 0.72 * (1 + 0.35 * jitter())
            if t > end { break }
            trueBeats.append(t)
        }
    }

    /// The heart itself beats irregularly for `seconds`.
    mutating func irregular(_ seconds: Double) {
        let from = trueBeats.last ?? Self.start
        trueBeats += Self.unevenTimes(from: from, seconds: seconds)
    }

    static func unevenTimes(from: Double, seconds: Double) -> [Double] {
        var out: [Double] = [], t = from, k = 0
        while t + uneven[k % uneven.count] <= from + seconds {
            t += uneven[k % uneven.count]
            k += 1
            out.append(t)
        }
        return out
    }
}

@Suite("Irregular runs checked against the ECG")
struct IrregularRunTests {
    private func alarms(_ ev: [DetectorEvent], _ kind: AlarmKind) -> [AlarmTrigger] {
        ev.compactMap { if case .alarm(let a) = $0, a.kind == kind { a } else { nil } }
    }
    private func held(_ ev: [DetectorEvent]) -> Int {
        ev.filter { if case .alarmSuppressed(_, .ecgUnreadable) = $0 { true } else { false } }.count
    }

    @Test("Strap handling over a swamped ECG: the irregular-run alarm is held, but early intervals of plausible length count as unconfirmed")
    func strapHandling() {
        var s = PauseScenario()
        s.regular(200)
        // The heart stays regular; the strap reports intervals of 470–1,050 ms for 9 s while it's moved.
        let a = s.trueBeats[99], b = a + 9
        let nonsense = PauseScenario.unevenTimes(from: a, seconds: 8.6)
        s.makeStrap(reporting: s.trueBeats.filter { $0 <= a } + nonsense + s.trueBeats.filter { $0 > b })
        s.artifact = [(a - 1)...(b + 1)]
        let ev = s.replay()
        #expect(ev.contains { if case .irregularRun = $0 { true } else { false } })
        #expect(held(ev) == 1)
        // Timing alone is enough to act on: those intervals look like early beats, so they alarm.
        #expect(alarms(ev, .burst).contains { $0.beats?.allSatisfy { $0.confidence == .unconfirmed } == true })
    }

    @Test("Strap handling that reports intervals under 300 ms raises no alarm")
    func strapHandlingImpossibleIntervals() {
        var s = PauseScenario()
        s.regular(200)
        // The usual handling: the strap reports a spray of impossible intervals while it's moved.
        let a = s.trueBeats[99], b = a + 9
        var spray: [Double] = [], t = a
        while t < b - 0.3 { t += [0.18, 0.25, 0.12, 0.22][spray.count % 4]; spray.append(t) }
        s.makeStrap(reporting: s.trueBeats.filter { $0 <= a } + spray + s.trueBeats.filter { $0 > b })
        s.artifact = [(a - 1)...(b + 1)]
        let ev = s.replay()
        #expect(!ev.extraBeats.contains { $0.counted })
        #expect(alarms(ev, .burst).isEmpty && alarms(ev, .earlyWarning).isEmpty)
    }

    @Test("A real irregular run on a clean ECG alarms")
    func realRun() {
        var s = PauseScenario()
        s.regular(100)
        s.irregular(12)
        s.regular(60)
        s.makeStrap()
        let ev = s.replay()
        #expect(!alarms(ev, .burst).isEmpty)
        #expect(held(ev) == 0)
    }

    @Test("A real run that starts during movement alarms once the ECG is readable again")
    func movementThenReadable() throws {
        var s = PauseScenario()
        s.regular(100)
        let a = s.trueBeats.last!
        s.irregular(25)
        s.regular(60)
        s.makeStrap()
        s.artifact = [(a - 1)...(a + 10)]
        let ev = s.replay()
        #expect(held(ev) == 1)
        // Its early beats count on their timing while the ECG is swamped, so it alarms during the movement.
        let first = try #require(alarms(ev, .burst).first)
        #expect(first.t < a + 10 + PauseScenario.strapDelay)
        #expect(first.beats?.contains { $0.confidence == .unconfirmed } == true)
    }

    @Test("Possible AFib still alarms when movement swamps the ECG throughout")
    func afibDuringMovement() {
        var s = PauseScenario()
        s.regular(200)  // past the first 2 minutes, when AFib counts as already under way
        let a = s.trueBeats.last!
        s.fibrillation(150)
        s.makeStrap()
        s.artifact = [(a - 1)...(a + 155)]
        #expect(alarms(s.replay(), .afibOnset).count == 1)
    }
}
