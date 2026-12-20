import Foundation
import Testing
@testable import SentinelCore

@Suite("Entropy of R-R intervals (COSEn)")
struct COSEnTests {
    func intervals(_ build: (inout SyntheticRR) -> Void) -> [Double] {
        var g = SyntheticRR(seed: 11)
        build(&g)
        return g.samples.map(\.ms)
    }

    @Test("Sinus scores low and AFib high, at a slow and a fast rate alike")
    func rateInvariant() throws {
        for bpm in [60.0, 150.0] {
            let sinus = try #require(Stats.cosen(intervals { $0.sinus(bpm: bpm, seconds: 30) }))
            let af = try #require(Stats.cosen(intervals { $0.afib(meanBpm: bpm, seconds: 30, spread: 0.2) }))
            #expect(sinus < -1.7, "sinus at \(bpm) bpm: \(sinus)")
            #expect(af > -1.3, "AFib at \(bpm) bpm: \(af)")
        }
    }

    @Test("Under 10 intervals there's nothing to judge")
    func tooFew() {
        #expect(Stats.cosen([800, 810, 790]) == nil)
    }
}

@Suite("Fast AFib")
struct FastAFibTests {
    @Test("AFib at 150 bpm is AFib, not regular rhythm and not noise (Dec 16, 10:14 pm)")
    func fast() {
        var g = SyntheticRR(seed: 5)
        g.sinus(bpm: 70, seconds: 300)
        // ±20% around 400 ms: RMSSD about 65 ms, under the old fixed 100 ms, and 1 in 5 beats under 350 ms.
        g.afib(meanBpm: 150, seconds: 600, spread: 0.2)
        g.sinus(bpm: 70, seconds: 300)
        let ev = run(g.samples)
        #expect(ev.onsets.count == 1)
        #expect(ev.ends.count == 1)
        #expect(!ev.contains { if case .noise = $0 { true } else { false } })
        if let onset = ev.onsets.first { #expect(abs(onset.start - (g.samples.first!.t + 300)) < 30) }
    }

    @Test("Strap noise in the middle of an episode doesn't end it")
    func noiseInsideEpisode() {
        var g = SyntheticRR(seed: 6)
        g.sinus(bpm: 70, seconds: 300)
        g.afib(meanBpm: 85, seconds: 300)
        var rng = SplitMix64(seed: 3)
        for _ in 0..<200 { g.beat([270, 300, 330, 360, 420, 510, 540, 600].randomElement(using: &rng)!) }
        let resume = g.samples.last!.t
        g.afib(meanBpm: 85, seconds: 300)
        g.sinus(bpm: 70, seconds: 300)
        let ev = run(g.samples)
        #expect(ev.contains { if case .noise = $0 { true } else { false } })
        #expect(ev.onsets.count == 1)
        #expect(ev.ends.count == 1)
        #expect((ev.ends.first?.end ?? 0) > resume + 290)
    }

    @Test("A saved old default moves to the new one; a value the user chose is kept")
    func settingsUpgrade() {
        let untouched = #"{"afibIrregularFraction":0.5,"earlyWarningCount":2}"#.data(using: .utf8)!
        let c = DetectorConfig.decodeMerged(from: untouched)
        #expect(c.afibIrregularFraction == 0.4)
        #expect(c.earlyWarningCount == 2)
        let chosen = #"{"afibIrregularFraction":0.45}"#.data(using: .utf8)!
        #expect(DetectorConfig.decodeMerged(from: chosen).afibIrregularFraction == 0.45)
    }
}

@Suite("Real recordings: fast AFib")
struct RealFastAFibTests {
    static let night16 = "2026-12-16_214824"
    static let night15 = "2026-12-15_224616"
    static let night13 = "2026-12-12_225350"

    func replay(_ id: String) throws -> [DetectorEvent] {
        let beats = try RRImport.read(url: Recordings.phone(id).appendingPathComponent("rr.csv"))
        var d = Recordings.detector()
        return beats.flatMap { d.process($0) }
    }

    @Test("Dec 16: AFib from 9:58 pm to 7:22 am, no \"normal\" gap at 10:14 pm or 6 am",
          .enabled(if: Recordings.phoneAvailable(night16)))
    func dec16() throws {
        let ev = try replay(Self.night16)
        #expect(ev.onsets.count == 1)
        let onset = try #require(ev.onsets.first)
        // The first irregular beat, not the confirmation (the banner once said 10:16 for a 9:58 onset).
        #expect(abs(onset.start - Recordings.at(16, "21:58:39")) < 20)
        #expect(onset.confirmedAt - onset.start < 90)
        #expect(ev.ends.count == 1)
        let end = try #require(ev.ends.first?.end)
        #expect(abs(end - Recordings.at(17, "07:22:41")) < 120)
        // At about 150 bpm the old noise rule took over for minutes at a time.
        #expect(!ev.contains { if case .noise = $0 { true } else { false } })
    }

    @Test("Dec 15–16, a sinus night: no possible AFib", .enabled(if: Recordings.phoneAvailable(night15)))
    func dec15() throws {
        let ev = try replay(Self.night15)
        #expect(ev.onsets.isEmpty)
        #expect(!ev.alarms.contains { $0.kind == .afibOnset })
    }

    @Test("Dec 13: AFib starting straight at 120–130 bpm is caught at 2:18, not 2:20",
          .enabled(if: Recordings.phoneAvailable(night13)))
    func dec13() throws {
        let ev = try replay(Self.night13)
        let onset = try #require(ev.onsets.first)
        #expect(abs(onset.start - Recordings.at(13, "02:17:18")) < 30)
        // The phone confirmed it at 2:20:20: its RMSSD was 77–81 ms at 125–135 bpm, under the old 100 ms.
        #expect(onset.confirmedAt < Recordings.at(13, "02:18:40"))
    }
}
