import Foundation
import Testing
@testable import SentinelCore

extension Array where Element == DetectorEvent {
    var vagalDips: [(t: Double, from: Double, to: Double)] {
        compactMap { if case .vagalDip(let t, let a, let b) = $0 { (t, a, b) } else { nil } }
    }
    var vagalMinutes: [(t: Double, m: VagalMinute)] {
        compactMap { if case .vagalMinute(let t, let m) = $0 { (t, m) } else { nil } }
    }
}

@Suite("Vagal measures")
struct VagalStatsTests {
    /// Beats about a second apart whose intervals swing by `amplitude` ms at `hz`.
    static func swinging(hz: Double, amplitude: Double, seconds: Double = 300) -> (t: [Double], ms: [Double]) {
        var t = 0.0, ts: [Double] = [], ms: [Double] = []
        while t < seconds {
            let v = 1000 + amplitude * sin(2 * .pi * hz * t)
            t += v / 1000
            ts.append(t)
            ms.append(v)
        }
        return (ts, ms)
    }

    @Test("High-frequency power of a breathing-rate swing is its variance; a slow swing has almost none")
    func bandPower() throws {
        let fast = Self.swinging(hz: 0.25, amplitude: 50)
        let hf = try #require(Stats.bandPower(times: fast.t, values: fast.ms))
        #expect(abs(hf - 1250) < 0.15 * 1250)
        let slow = Self.swinging(hz: 0.05, amplitude: 50)
        let lf = try #require(Stats.bandPower(times: slow.t, values: slow.ms))
        #expect(lf < 0.1 * 1250)
    }

    @Test("Successive differences don't bridge a left-out beat")
    func noGapFilling() {
        let beats: [(t: Double, ms: Double)] = [(1.0, 1000), (2.0, 1000), (3.1, 1100), (5.0, 900), (6.0, 1000)]
        // 3.1 → 5.0 isn't one interval (a beat between them was left out).
        #expect(Stats.adjacentDifferences(beats) == [0, 100, 100])
    }
}

@Suite("Vagal dips")
struct VagalDipTests {
    /// Steady beats around `interval` s, one interval `stretch` times as long, then back over a few beats.
    static func scenario(stretch: Double = 1.5, afterEarlyBeat: Bool = false) -> PauseScenario {
        var s = PauseScenario()
        s.regular(240)
        if afterEarlyBeat {
            // An early beat and the long pause after it: no dip.
            let last = s.trueBeats.last!
            s.trueBeats += [last + 0.55, last + 0.55 + stretch]
        } else {
            let last = s.trueBeats.last!
            s.trueBeats += [last + stretch, last + stretch + 1.3, last + stretch + 2.5, last + stretch + 3.6]
        }
        s.regular(120)
        s.makeStrap()
        return s
    }

    @Test("Asleep, a beat stretched to 1.5 times the usual logs one vagal dip")
    func dip() throws {
        let ev = Self.scenario().replay(config: ExtraBeatECGTests.allDay)
        let dip = try #require(ev.vagalDips.first)
        #expect(ev.vagalDips.count == 1)
        #expect(dip.to < 0.75 * dip.from)
        #expect(DetectorEvent.vagalDip(t: dip.t, fromBpm: dip.from, toBpm: dip.to).record.type == "vagal_dip")
    }

    @Test("Awake, or after an early beat, it doesn't")
    func noDip() {
        let awake = Self.scenario().replay(config: ExtraBeatECGTests.allDay) { $0.asleep = false }
        #expect(awake.vagalDips.isEmpty)
        let afterPAC = Self.scenario(afterEarlyBeat: true).replay(config: ExtraBeatECGTests.allDay)
        #expect(afterPAC.vagalDips.isEmpty)
    }
}

@Suite("Real recordings: vagal monitoring")
struct RealVagalTests {
    static let night19 = "2026-12-19_195930"
    static let night16 = "2026-12-16_214824"

    @Test("Dec 19 evening: one vagal dip, at 9:23:51 pm", .enabled(if: Recordings.phoneAvailable(night19)))
    func dec19Evening() throws {
        let s = try Recordings.phoneStretch(Self.night19, from: Recordings.at(19, "19:59:00"), to: Recordings.at(19, "23:59:59"))
        try #require(!s.ecgTimes.isEmpty)
        var d = Recordings.detector()
        let ev = d.replay(beats: s.beats, ecgTimes: s.ecgTimes, ecgMicrovolts: s.ecgUV, accTimes: s.accTimes, accSamples: s.acc)
        #expect(ev.vagalDips.count == 1)
        let dip = try #require(ev.vagalDips.first)
        #expect(abs(dip.t - Recordings.at(19, "21:23:51")) < 1.5)
        #expect(dip.from > 55 && dip.to < 42)
        // HRV every minute of clean beats, with the high-frequency power once 5 minutes are in.
        #expect(ev.vagalMinutes.count > 180)
        #expect(ev.vagalMinutes.filter { $0.m.hfMs2 != nil }.count > 150)
    }

    @Test("Dec 16: no HRV, dip or rise inside the AFib episode from 9:58 pm", .enabled(if: Recordings.phoneAvailable(night16)))
    func noHRVInAFib() throws {
        let s = try Recordings.phoneStretch(Self.night16, from: Recordings.at(16, "21:48:00"), to: Recordings.at(16, "22:40:00"))
        var d = Recordings.detector()
        let ev = d.replay(beats: s.beats, ecgTimes: s.ecgTimes, ecgMicrovolts: s.ecgUV, accTimes: s.accTimes, accSamples: s.acc)
        let onset = try #require(ev.compactMap { if case .afibOnset(let e) = $0 { e.start } else { nil } }.first)
        #expect(!ev.vagalMinutes.contains { $0.t > onset })
        #expect(!ev.vagalDips.contains { $0.t > onset })
        #expect(!ev.contains { if case .vagalRise(let t, _, _) = $0 { t > onset } else { false } })
        #expect(d.snapshot(now: Recordings.at(16, "22:30:00")).rmssd60Ms == nil)
        // Before it there were clean minutes.
        #expect(ev.vagalMinutes.contains { $0.t < onset })
    }
}
