import Foundation
import Testing
@testable import SentinelCore

@Suite("Beats the strap missed, found in the ECG")
struct MissedBeatTests {
    @Test("A wide extra beat the strap skipped splits its doubled interval at the real beat")
    func missedPVC() throws {
        var s = PauseScenario()
        s.regular(180)
        s.earlyBeat(fraction: 0.5)
        let k = s.trueBeats.count - 2   // the early beat
        s.oddBeats.insert(k)
        s.regular(60)
        s.makeStrap(missing: [k])
        let ev = s.replay()
        let beat = try #require(ev.extraBeats.first { $0.strapMissed })
        #expect(abs(beat.t - (s.trueBeats[k] + PauseScenario.strapDelay)) < 0.05)
        let interval = (s.trueBeats[k] - s.trueBeats[k - 1]) * 1000
        #expect(abs(beat.rrMs - interval) < 40)
        #expect(beat.kind == .hiddenBeat)
        #expect(beat.check == .ecgConfirmed)
        // Not also guessed from the doubled interval.
        #expect(!ev.extraBeats.contains { $0.shape == .doubled })
    }

    @Test("A normal beat the strap skipped isn't an extra beat (the doubled interval used to count as one)")
    func missedNormalBeat() {
        var s = PauseScenario()
        s.regular(240)
        s.makeStrap(missing: [200])
        let ev = s.replay()
        #expect(ev.extraBeats.isEmpty)
        let noECG = s.replay(withECG: false)
        #expect(noECG.extraBeats.contains { $0.shape == .doubled })
    }
}

@Suite("Real recordings: beats the strap missed")
struct RealMissedBeatTests {
    static let night18 = "2026-12-17_214946"
    static let night14 = "2026-12-14_055622"

    func replay(_ id: String, day: Int, from: String, to: String) throws -> [DetectorEvent] {
        let s = try Recordings.phoneStretch(id, from: Recordings.at(day, from), to: Recordings.at(day, to))
        try #require(!s.ecgTimes.isEmpty)
        var d = Recordings.detector()
        return d.replay(beats: s.beats, ecgTimes: s.ecgTimes, ecgMicrovolts: s.ecgUV)
    }

    @Test("Dec 18, 00:30: the strap's 1,961 ms is an extra beat 508 ms in and 1,441 ms before the next",
          .enabled(if: Recordings.phoneAvailable(night18)))
    func dec18() throws {
        let ev = try replay(Self.night18, day: 18, from: "00:00:00", to: "00:35:00")
        let beat = try #require(ev.extraBeats.first { $0.strapMissed && abs($0.t - (Recordings.at(18, "00:30:02") + 0.4)) < 1 })
        #expect(abs(beat.rrMs - 508) < 30)
        #expect(abs(beat.nextMs - 1441) < 30)
        #expect(beat.kind == .hiddenBeat)
        #expect(beat.ecgShape == "different")
        #expect(!ev.extraBeats.contains { $0.shape == .doubled && abs($0.t - (Recordings.at(18, "00:30:02") + 0.4)) < 2 })
    }

    @Test("Dec 6, 10:35 pm: both wide beats are found in the ECG with their real timing",
          .enabled(if: Recordings.available("06")))
    func dec6() throws {
        let beats = try RRImport.read(url: Recordings.rr("06")).filter { $0.t >= Recordings.at(6, "22:00:00") && $0.t < Recordings.at(6, "22:45:00") }
        let e = ECGImport.parse(try String(contentsOf: Recordings.root.appendingPathComponent("2026-12-06/ecg/ecg_2026-12-06_22.csv"), encoding: .utf8))
        var d = Recordings.detector()
        let ev = d.replay(beats: beats, ecgTimes: e.times, ecgMicrovolts: e.microvolts)
        for hms in ["22:35:07", "22:35:09"] {
            let beat = try #require(ev.extraBeats.first { $0.strapMissed && abs($0.t - Recordings.at(6, hms)) < 2.5 }, "near \(hms)")
            #expect(beat.rrMs > 500 && beat.rrMs < 600)
            #expect(beat.nextMs > 1400 && beat.nextMs < 1550)
            #expect(beat.kind == .hiddenBeat)
        }
    }

    @Test("Dec 14, 2:01 pm: the strap's 2.5 s \"pause\" had beats in it (wide, upside down)",
          .enabled(if: Recordings.phoneAvailable(night14)))
    func dec14() throws {
        let ev = try replay(Self.night14, day: 14, from: "13:40:00", to: "14:05:00")
        #expect(!ev.pauses.contains { abs($0.t - Recordings.at(14, "14:01:10")) < 3 })
        #expect(ev.extraBeats.contains { $0.strapMissed && abs($0.t - (Recordings.at(14, "14:01:09") + 0.2)) < 1 })
    }
}
