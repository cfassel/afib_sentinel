import Foundation
import Testing
@testable import SentinelCore

/// The app's beat clock eases the strap timeline back (steps up to 10% shorter than their R-R values)
/// when it runs ahead of the Bluetooth receive time. The ECG checks have to follow it.
@Suite("Beat clock easing")
struct BeatClockEasingTests {
    /// Steady beats, the clock eased back 0.9 s over ten beats starting at `easeAt` s, then three early
    /// beats 10 s apart on a clean ECG, all within the 40 beats it used to take to re-measure the shift.
    static func scenario(easeAt: Double = 125) -> PauseScenario { eased(easeAt: easeAt).scenario }

    /// The scenario and how far the clock was eased back in all.
    static func eased(easeAt: Double = 125) -> (scenario: PauseScenario, shift: Double) {
        var s = PauseScenario()
        s.regular(130)
        for _ in 0..<3 {
            s.resettingEarlyBeat(fraction: 0.5)
            s.regular(10)
        }
        s.regular(60)
        s.makeStrap()
        let from = PauseScenario.start + PauseScenario.strapDelay + easeAt
        var shift = 0.0
        for i in s.strap.indices {
            if s.strap[i].t >= from, shift > -0.9 { shift -= 0.09 * s.strap[i].ms / 1000 }
            s.strap[i].t += shift
        }
        return (s, shift)
    }

    @Test("Early beats just after the clock eased back 0.9 s are confirmed by a clean ECG")
    func earlyBeatsAfterEasing() {
        let ev = Self.scenario().replay(config: ExtraBeatECGTests.allDay)
        let pacs = ev.extraBeats.filter { $0.kind == .pac }
        #expect(pacs.count == 3)
        #expect(pacs.allSatisfy { $0.check == .ecgConfirmed && $0.confidence == .confirmed })
    }

    @Test("The shift the detector reports moves with the easing")
    func offsetFollows() {
        var d = RhythmDetector(config: ExtraBeatECGTests.allDay, timeZone: pacific)
        let (s, shift) = Self.eased()
        let (t, v) = s.ecg()
        _ = d.replay(beats: s.strap, ecgTimes: t, ecgMicrovolts: v)
        let off = try? #require(d.ecgOffset)
        #expect(abs((off ?? 0) - (PauseScenario.strapDelay + shift)) < 0.02)
    }

    @Test("Dec 20, 11:57: after the clock eased back 0.92 s, the early beats are confirmed by the ECG and counted",
          .enabled(if: Recordings.phoneAvailable(UnconfirmedBeatsTests.noon20)))
    func dec20() throws {
        let s = try Recordings.phoneStretch(UnconfirmedBeatsTests.noon20, from: Recordings.at(20, "11:50:00"),
                                            to: Recordings.at(20, "12:00:00"))
        var c = DetectorConfig()
        c.earlyWarningCount = 2
        c.earlyWarningWindowSeconds = 480
        c.quietWindow = .allDay
        var d = Recordings.detector(c)
        let ev = d.replay(beats: s.beats, ecgTimes: s.ecgTimes, ecgMicrovolts: s.ecgUV, accTimes: s.accTimes, accSamples: s.acc)
        let window = Recordings.at(20, "11:57:30")...Recordings.at(20, "11:58:02")
        let pacs = ev.pacs.filter { window.contains($0.t) }
        // Five: the last "couplet" is an odd-shaped early beat then a normal one, counted once.
        #expect(pacs.count == 5)
        #expect(pacs.allSatisfy { $0.check == .ecgConfirmed })
        #expect(d.snapshot(now: Recordings.at(20, "12:00:00")).pacsLast5Min == 5)
        let alarm = try #require(ev.alarms.first { window.contains($0.t) })
        #expect(alarm.kind == .earlyWarning && alarm.t < Recordings.at(20, "11:57:55"))
    }
}
