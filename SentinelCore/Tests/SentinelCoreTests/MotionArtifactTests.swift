import Foundation
import Testing
@testable import SentinelCore

@Suite("Movement artifacts")
struct MotionArtifactTests {
    @Test("A deflection squeezed between beats that leaves the rhythm untouched is an artifact; one that delays the next beat counts")
    func timing() throws {
        let real = BeatsBetweenTests.scenario(delay: 0.12).replay()
        #expect(real.extraBeats.filter { $0.shape == .betweenBeats }.count == 1)
        let artifact = BeatsBetweenTests.scenario(delay: 0).replay()
        #expect(artifact.extraBeats.isEmpty)
        let ruled = try #require(artifact.ruledOut.first)
        #expect(ruled.check == .artifact)
        #expect(DetectorEvent.ectopicRuledOut(ruled).record.detail.contains("check=artifact"))
    }
}

@Suite("Real recordings: movement artifacts")
struct RealMotionArtifactTests {
    static let night18 = "2026-12-17_214946"
    static let night20 = "2026-12-19_195930"

    func replay(_ id: String, day: Int, from: String, to: String, earlyWarning: (Int, Double)) throws -> [DetectorEvent] {
        let s = try Recordings.phoneStretch(id, from: Recordings.at(day, from), to: Recordings.at(day, to))
        try #require(!s.ecgTimes.isEmpty && !s.accTimes.isEmpty)
        var c = DetectorConfig()
        c.earlyWarningCount = earlyWarning.0
        c.earlyWarningWindowSeconds = earlyWarning.1 * 60
        var d = Recordings.detector(c)
        return d.replay(beats: s.beats, ecgTimes: s.ecgTimes, ecgMicrovolts: s.ecgUV, accTimes: s.accTimes, accSamples: s.acc)
    }

    @Test("Dec 17, 10:40–10:41 pm: arm movement on a phone call makes no extra beats",
          .enabled(if: Recordings.phoneAvailable(night18)))
    func phoneCall() throws {
        let ev = try replay(Self.night18, day: 17, from: "22:20:00", to: "22:43:00", earlyWarning: (3, 8))
        let window = Recordings.at(17, "22:40:00")...Recordings.at(17, "22:42:00")
        #expect(!ev.extraBeats.contains { window.contains($0.t) && $0.check != .ecgUnreadable })
        let artifacts = ev.ruledOut.filter { window.contains($0.t) && $0.check == .artifact }
        #expect(artifacts.count == 2)
        #expect(artifacts.allSatisfy { $0.moving })
    }

    @Test("Real early beats while walking still count (Dec 20, 12:54 and 1:11 am)",
          .enabled(if: Recordings.phoneAvailable(night20)))
    func walkingPACs() throws {
        let ev = try replay(Self.night20, day: 20, from: "00:30:00", to: "01:15:00", earlyWarning: (2, 8))
        for hms in ["00:54:09", "01:11:20"] {
            let beat = try #require(ev.pacs.first { abs($0.t - Recordings.at(20, hms)) < 1.5 }, "PAC near \(hms)")
            #expect(beat.check == .ecgConfirmed)
            #expect(beat.moving)
        }
    }
}
