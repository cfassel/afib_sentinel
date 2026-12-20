import Foundation
import Testing
@testable import SentinelCore

@Suite("P waves")
struct PWaveTests {
    func run(_ s: PauseScenario) -> (events: [DetectorEvent], detector: RhythmDetector) {
        let (t, v) = s.ecg()
        var d = RhythmDetector(config: DetectorConfig(), timeZone: pacific)
        let ev = d.replay(beats: s.strap, ecgTimes: t, ecgMicrovolts: v)
        return (ev, d)
    }

    func share(_ d: RhythmDetector, _ a: Double, _ b: Double) -> (present: Double, judged: Int) {
        let s = d.pWaveSummary(from: a, to: b)
        return (Double(s.present) / Double(max(1, s.present + s.absent + s.unknown)), s.present + s.absent)
    }

    @Test("Sinus beats show a P wave, fibrillation doesn't")
    func sinusAndAFib() {
        var s = PauseScenario()
        s.regular(300)
        let afStart = s.trueBeats.last!
        s.fibrillation(240)
        let afEnd = s.trueBeats.last!
        s.noP = [afStart...afEnd]
        s.fibrillating = [afStart...afEnd]
        s.makeStrap()
        let (_, d) = run(s)
        let delay = PauseScenario.strapDelay
        #expect(share(d, PauseScenario.start + 120 + delay, afStart + delay).present >= 0.95)
        let af = share(d, afStart + 10 + delay, afEnd + delay)
        #expect(af.present < 0.2)
        #expect(af.judged >= 20)
    }

    @Test("A P wave that changes shape for good (position, electrode) becomes the template again")
    func relearn() {
        var s = PauseScenario()
        s.regular(300)
        let change = s.trueBeats.last!
        s.regular(300)
        s.invertedP = [change...s.trueBeats.last!]
        s.makeStrap()
        let (_, d) = run(s)
        let delay = PauseScenario.strapDelay
        #expect(share(d, change + 5 + delay, change + 15 + delay).present < 0.5)   // it doesn't match at first
        #expect(share(d, change + 100 + delay, s.trueBeats.last! + delay).present >= 0.9)
    }

    @Test("AFib doesn't end on regular beats without P waves; it does once they're back")
    func endsOnlyWithPWaves() {
        func scenario(pWavesAfter: Bool) -> [DetectorEvent] {
            var s = PauseScenario()
            s.regular(300)
            let afStart = s.trueBeats.last!
            s.fibrillation(240)
            let afEnd = s.trueBeats.last!
            s.regular(240)
            s.noP = [afStart...(pWavesAfter ? afEnd : s.trueBeats.last!)]
            s.fibrillating = [afStart...afEnd]
            s.makeStrap()
            return run(s).events
        }
        #expect(scenario(pWavesAfter: true).ends.count == 1)
        let withoutP = scenario(pWavesAfter: false)
        #expect(withoutP.onsets.count == 1)
        #expect(withoutP.ends.isEmpty)
    }
}

@Suite("Real recordings: P waves")
struct RealPWaveTests {
    static let night18 = "2026-12-17_214946"
    static let night19 = "2026-12-18_221759"
    static let night13 = "2026-12-12_225350"

    func replay(_ id: String, day: Int, from: String, to: String, nextDay: Bool = false) throws -> (events: [DetectorEvent], detector: RhythmDetector) {
        let s = try Recordings.phoneStretch(id, from: Recordings.at(day, from), to: Recordings.at(nextDay ? day + 1 : day, to))
        try #require(!s.ecgTimes.isEmpty)
        var d = Recordings.detector()
        let ev = d.replay(beats: s.beats, ecgTimes: s.ecgTimes, ecgMicrovolts: s.ecgUV)
        return (ev, d)
    }

    @Test("Dec 18: sinus beats show a P wave (95%+); in the 2:40 AFib run fewer than 20% do",
          .enabled(if: Recordings.phoneAvailable(night18)))
    func dec18() throws {
        let (_, d) = try replay(Self.night18, day: 18, from: "02:00:00", to: "02:42:00")
        let sinus = d.pWaveSummary(from: Recordings.at(18, "02:20:00"), to: Recordings.at(18, "02:30:00"))
        #expect(Double(sinus.present) / Double(sinus.present + sinus.absent + sinus.unknown) >= 0.95)
        // The AFib beats between the early beat that set it off and the return of sinus (strap clock:
        // the strap ran 1.4 s behind the ECG's 2:40:14–2:40:27).
        let af = d.pWaveSummary(from: Recordings.at(18, "02:40:15") + 0.6, to: Recordings.at(18, "02:40:28") + 0.6)
        #expect(af.present + af.absent + af.unknown >= 15)
        #expect(Double(af.present) / Double(af.present + af.absent + af.unknown) < 0.2)
    }

    @Test("Dec 19: sinus before 00:21 shows P waves, the AFib after it few; it ends at 6:07 with them back",
          .enabled(if: Recordings.phoneAvailable(night19)))
    func dec19() throws {
        let (_, d) = try replay(Self.night19, day: 19, from: "00:00:00", to: "01:00:00")
        let sinus = d.pWaveSummary(from: Recordings.at(19, "00:05:00"), to: Recordings.at(19, "00:17:00"))
        #expect(Double(sinus.present) / Double(sinus.present + sinus.absent + sinus.unknown) >= 0.95)
        // Beats showing a P wave, of all beats (most are too fast to judge), and of those judged: far
        // below the 70% an episode needs to end.
        let af = d.pWaveSummary(from: Recordings.at(19, "00:40:00"), to: Recordings.at(19, "01:00:00"))
        #expect(Double(af.present) / Double(af.present + af.absent + af.unknown) < 0.2)
        #expect(Double(af.present) / Double(af.present + af.absent) < 0.3)
        // Joining mid-episode there's no template at all: the beats' own P waves end it.
        let (ev, _) = try replay(Self.night19, day: 19, from: "05:30:00", to: "06:12:00")
        let end = try #require(ev.ends.first)
        #expect(abs(end.end! - Recordings.at(19, "06:07:57")) < 120)
        #expect((end.pWaveShareAtEnd ?? 0) >= 0.7)
    }

    @Test("Dec 13: after 8 hours of AFib the template is stale, but the beats' own P waves end it at 10:12",
          .enabled(if: Recordings.phoneAvailable(night13)))
    func dec13() throws {
        let (ev, _) = try replay(Self.night13, day: 13, from: "01:50:00", to: "10:20:00")
        let end = try #require(ev.ends.first)
        #expect(abs(end.end! - Recordings.at(13, "10:12:25")) < 120)
        #expect((end.pWaveShareAtEnd ?? 0) >= 0.9)
    }
}
