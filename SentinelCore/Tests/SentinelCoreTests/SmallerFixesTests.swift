import Foundation
import Testing
@testable import SentinelCore

@Suite("Smaller fixes")
struct SmallerFixesTests {
    func earlyBeats(coupling: Double) -> [DetectorEvent] {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        for _ in 0..<2 { g.pac(bpm: 60, coupling: coupling); g.sinus(bpm: 60, seconds: 30) }
        return run(g.samples)
    }

    @Test("Each extra beat logs its coupling; two very early ones (under 55%) count as three")
    func veryEarly() throws {
        let early = earlyBeats(coupling: 0.45)
        let alarm = try #require(early.alarms.first { $0.kind == .earlyWarning })
        #expect(alarm.reason.contains("2 very early"))
        #expect(alarm.rule?.contains("55%") == true)
        #expect(alarm.beats?.count == 2)
        #expect(alarm.beats?.allSatisfy { abs(($0.couplingPercent ?? 0) - 45) < 3 } == true)
        let pac = try #require(early.ectopics.first)
        #expect(DetectorEvent.ectopic(pac).record.detail.contains("coupling_pct=45"))
        #expect(earlyBeats(coupling: 0.65).alarms.isEmpty)
    }

    @Test("Asleep, no data for 60 s sounds the lost-signal alarm; before the first beat it waits 3 minutes")
    func dropout() {
        var d = RhythmDetector(timeZone: pacific)
        d.arm(at: 0)
        #expect(d.tick(now: 120).isEmpty)
        #expect(d.tick(now: 181).alarms.first?.kind == .signalLost)
        var e = RhythmDetector(timeZone: pacific)
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 60)
        for s in g.samples { _ = e.process(s) }
        #expect(e.tick(now: g.t + 50).isEmpty)
        let lost = e.tick(now: g.t + 61)
        #expect(lost.alarms.first?.kind == .signalLost)
        #expect(lost.alarms.first?.reason == "No data for 61 s")
    }

    @Test("HRV leaves out extra beats and the beat after each, and doesn't count AFib")
    func hrv() {
        var g = SyntheticRR()
        g.breathingAmplitude = 0.05
        g.sinus(bpm: 60, seconds: 300)
        let a = g.t
        for _ in 0..<4 { g.sinus(bpm: 60, seconds: 20); g.pac(bpm: 60, coupling: 0.6) }
        g.sinus(bpm: 60, seconds: 40)
        let b = g.t
        g.afib(meanBpm: 90, seconds: 300)
        let c = g.t
        var d = RhythmDetector(timeZone: pacific)
        for s in g.samples { _ = d.process(s) }
        let sinus = d.hrv(from: a, to: b)
        #expect(!sinus.duringAFib)
        #expect(sinus.excluded >= 8)
        #expect((sinus.rmssdMs ?? 0) > 5 && (sinus.rmssdMs ?? 999) < 80)
        #expect(d.hrv(from: c - 120, to: c).duringAFib)
    }

    @Test("A rate surge then a sharp drop is logged (not alarmed)")
    func surgeRebound() throws {
        var g = SyntheticRR()
        g.sinus(bpm: 60, seconds: 300)
        g.sinus(bpm: 82, seconds: 10)
        g.sinus(bpm: 48, seconds: 15)
        g.sinus(bpm: 60, seconds: 120)
        let ev = run(g.samples)
        let s = try #require(ev.compactMap { e -> (Double, Double, Double)? in
            if case .surgeRebound(_, let base, let peak, let low) = e { (base, peak, low) } else { nil }
        }.first)
        #expect(abs(s.0 - 60) < 4 && s.1 > 75 && s.2 < 54)
        #expect(ev.alarms.isEmpty)
    }
}

@Suite("Real recordings: conversion cue")
struct RealConversionCueTests {
    @Test("Rate climbing, intervals tighter: the cue came before the Dec 13, 15 and 19 conversions",
          arguments: [("2026-12-12_225350", 13, "10:12:25"), ("2026-12-15_020959", 15, "09:27:17"), ("2026-12-18_221759", 19, "06:07:57")])
    func cue(id: String, day: Int, end: String) throws {
        try #require(Recordings.phoneAvailable(id))
        var beats = try RRImport.read(url: Recordings.phone(id).appendingPathComponent("rr.csv"))
        beats = beats.filter { $0.t <= Recordings.at(day, end) + 600 }
        var d = Recordings.detector()
        let ev = beats.flatMap { d.process($0) }
        let endT = try #require(ev.ends.first { abs($0.end! - Recordings.at(day, end)) < 120 }?.end)
        let cues = ev.compactMap { if case .conversionCue(let t, _, _) = $0 { t } else { nil } }
        #expect(cues.contains { endT - $0 >= 0 && endT - $0 <= 45 * 60 })
    }
}
