import Foundation
import Testing
@testable import SentinelCore

@Suite("Bluetooth parsing")
struct ProtocolTests {
    @Test("Heart rate measurement with 8-bit HR, contact and two R-R values")
    func hrm8bit() throws {
        // flags: RR present (0x10) + contact supported (0x04) + contact detected (0x02)
        let m = try #require(HeartRateMeasurement(bytes: [0x16, 60, 0x00, 0x04, 0xC0, 0x03]))
        #expect(m.heartRate == 60)
        #expect(m.sensorContact == true)
        #expect(m.rrIntervals1024 == [1024, 960])
        #expect(m.rrMs == [1000, 937.5])
    }

    @Test("Heart rate measurement with 16-bit HR and energy expended")
    func hrm16bit() throws {
        let m = try #require(HeartRateMeasurement(bytes: [0x19, 0x2C, 0x01, 0x10, 0x00, 0x00, 0x02]))
        #expect(m.heartRate == 300)
        #expect(m.sensorContact == nil)
        #expect(m.energyExpended == 16)
        #expect(m.rrIntervals1024 == [512])
    }

    @Test("Heart rate measurement without R-R")
    func hrmNoRR() throws {
        let m = try #require(HeartRateMeasurement(bytes: [0x00, 72]))
        #expect(m.heartRate == 72)
        #expect(m.rrIntervals1024.isEmpty)
        #expect(HeartRateMeasurement(bytes: [0x00]) == nil)
    }

    @Test("Beat clock chains intervals and jumps only over a lasting gap")
    func beatClock() {
        var c = BeatClock()
        let a = c.timestamp(rrMs: [1000], receivedAt: 100.0)
        #expect(a.map(\.t) == [100.0])
        let b = c.timestamp(rrMs: [1000, 1000], receivedAt: 102.1)
        #expect(b.map(\.t) == [101.0, 102.0])
        // R-R values lost for ~30 s: the chain stays put until the lag has lasted 10 s, then jumps.
        #expect(c.timestamp(rrMs: [1000], receivedAt: 133.0).map(\.t) == [103.0])
        var t = 133.0
        var last = 103.0
        for _ in 0..<12 {
            t += 1
            last = c.timestamp(rrMs: [1000], receivedAt: t)[0].t
        }
        #expect(abs(last - t) < 0.01)
        #expect(c.timestamp(rrMs: [], receivedAt: 150).isEmpty)
    }

    @Test("Beat clock: a late notification doesn't push later beats ahead (Dec 10, 03:09)")
    func beatClockLateDelivery() {
        var c = BeatClock()
        var t = 0.0
        var beats: [RRInterval] = []
        for _ in 0..<10 { t += 1; beats += c.timestamp(rrMs: [1000], receivedAt: t) }
        // One notification held up 4.7 s by Bluetooth, then the queue drains on time.
        beats += c.timestamp(rrMs: [1000], receivedAt: t + 1 + 4.7)
        for k in 2...40 { beats += c.timestamp(rrMs: [1000], receivedAt: t + Double(k)) }
        // Every beat keeps its true time.
        for (i, b) in beats.enumerated() { #expect(abs(b.t - Double(i + 1)) < 0.01) }
    }

    @Test("Beat clock: silence then a spanning interval isn't counted twice (Dec 10, 02:36)")
    func beatClockSpanningInterval() {
        var c = BeatClock()
        var beats: [RRInterval] = []
        for k in 1...10 { beats += c.timestamp(rrMs: [1000], receivedAt: Double(k)) }
        // The strap loses track for ~5 s, then reports one beat, then the interval it missed.
        beats += c.timestamp(rrMs: [900], receivedAt: 15.0)
        beats += c.timestamp(rrMs: [5000], receivedAt: 15.9)
        for k in 1...20 { beats += c.timestamp(rrMs: [1000], receivedAt: 15.9 + Double(k)) }
        // The chain never runs ahead of the receive time, and settles back on it.
        #expect(abs(beats.last!.t - (15.9 + 20)) < 0.3)
        #expect(zip(beats, beats.dropFirst()).allSatisfy { $0.t < $1.t })
    }

    @Test("Beat clock eases back when it runs ahead, keeping order")
    func beatClockLead() {
        var c = BeatClock()
        // First packet arrived late (anchor too late); later ones arrive on time.
        _ = c.timestamp(rrMs: [1000], receivedAt: 102.0)
        var beats: [RRInterval] = []
        for k in 1...60 { beats += c.timestamp(rrMs: [1000], receivedAt: 100.0 + Double(k)) }
        #expect(zip(beats, beats.dropFirst()).allSatisfy { $0.t < $1.t })
        #expect(abs(beats.last!.t - 160.0) <= 0.26)
        #expect(beats.allSatisfy { $0.ms == 1000 })
    }

    @Test("PMD start commands match the Polar protocol")
    func pmdCommands() {
        #expect(PolarPMD.startECGCommand() == [0x02, 0x00, 0x00, 0x01, 0x82, 0x00, 0x01, 0x01, 0x0E, 0x00])
        #expect(PolarPMD.startACCCommand() == [0x02, 0x02, 0x00, 0x01, 0xC8, 0x00, 0x01, 0x01, 0x10, 0x00, 0x02, 0x01, 0x08, 0x00])
        #expect(PolarPMD.stopCommand(.ecg) == [0x03, 0x00])
    }

    @Test("PMD ECG frame: 24-bit signed microvolt samples")
    func ecgFrame() throws {
        let ts: [UInt8] = [0x00, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x07]
        let samples: [UInt8] = [0x64, 0x00, 0x00, /* 100 */ 0x9C, 0xFF, 0xFF, /* -100 */ 0xFF, 0xFF, 0x7F /* 8388607 */]
        let frame = try #require(PolarPMD.parseFrame([0x00] + ts + [0x00] + samples))
        guard case .ecg(let ecg) = frame else { Issue.record("not ECG"); return }
        #expect(ecg.microvolts == [100, -100, 8_388_607])
        #expect(ecg.sensorTimestampNs == 0x0760_5040_3020_1000)
    }

    @Test("PMD accelerometer frame: 16-bit x/y/z")
    func accFrame() throws {
        let bytes: [UInt8] = [0x02] + [UInt8](repeating: 0, count: 8) + [0x01] + [0xE8, 0x03, 0x18, 0xFC, 0x00, 0x00]
        guard case .acc(let acc) = try #require(PolarPMD.parseFrame(bytes)) else { Issue.record("not ACC"); return }
        #expect(acc.samples == [PolarPMD.ACCSample(x: 1000, y: -1000, z: 0)])
    }

    @Test("Control point response")
    func controlPoint() throws {
        let r = try #require(PolarPMD.ControlPointResponse(bytes: [0xF0, 0x02, 0x00, 0x00, 0x00]))
        #expect(r.succeeded)
        #expect(PolarPMD.ControlPointResponse(bytes: [0x0F, 0x01]) == nil)
    }

    @Test("Sensor clock maps sample times to wall time")
    func sensorClock() {
        var m = SensorClockMapper()
        m.update(sensorNs: 5_000_000_000, receivedAt: 1000.05)
        m.update(sensorNs: 6_000_000_000, receivedAt: 1001.02) // lower latency wins
        let times = m.sampleTimes(lastSensorNs: 6_000_000_000, count: 3, sampleRate: 130)
        #expect(abs(times[2] - 1001.02) < 1e-9)
        #expect(abs(times[0] - (1001.02 - 2.0 / 130)) < 1e-9)
    }

    @Test("Quiet window wraps past midnight")
    func dailyWindow() {
        let w = DailyWindow(startMinute: 22 * 60, endMinute: 8 * 60)
        #expect(w.contains(minuteOfDay: 23 * 60))
        #expect(w.contains(minuteOfDay: 3 * 60))
        #expect(!w.contains(minuteOfDay: 12 * 60))
        // 2026-12-06 22:25 Pacific
        #expect(w.contains(1_796_624_700, timeZone: pacific))
    }

    @Test("Saved settings missing newer keys fall back to defaults")
    func configMerge() throws {
        let partial = #"{"prematurity":0.25,"burstCount":5}"#.data(using: .utf8)!
        let c = DetectorConfig.decodeMerged(from: partial)
        #expect(c.prematurity == 0.25)
        #expect(c.burstCount == 5)
        #expect(c.earlyWarningCount == 3)
    }

    @Test("Saved settings from before the cooldown was removed still load")
    func configWithRemovedKey() throws {
        let old = #"{"prematurity":0.22,"cooldownSeconds":600}"#.data(using: .utf8)!
        #expect(DetectorConfig.decodeMerged(from: old).prematurity == 0.22)
    }

    @Test("Reads inner tape R-R exports")
    func importCSV() throws {
        let csv = """
        time_local,t_utc_ms,rr_ms,hr_bpm,contact
        2026-12-06T16:20:16.521-08:00,1796602816521.243,937.500000000,63,
        2026-12-06T16:20:17.478-08:00,1796602817478.274,957.031250000,63,
        """
        let rr = try RRImport.parse(csv)
        #expect(rr.count == 2)
        #expect(abs(rr[0].t - 1_796_602_816.521243) < 1e-6)
        #expect(rr[1].ms == 957.03125)
        #expect(RRImport.timeZone(ofFirstRowIn: csv)?.secondsFromGMT() == -8 * 3600)
    }
}

@Suite("Synthetic ECG")
struct SyntheticECGTests {
    @Test("R peak dominates, P wave sits before it, AFib baseline stays small")
    func shape() {
        #expect(SyntheticECG.qrst(at: 0) > 1000)
        #expect(abs(SyntheticECG.qrst(at: 0.6)) < 1)
        #expect(SyntheticECG.pWave(at: -0.16) > 100)
        #expect(abs(SyntheticECG.pWave(at: 0)) < 5)
        let f = (0..<130).map { abs(SyntheticECG.fibrillation(at: Double($0) / 130)) }.max() ?? 0
        #expect(f < 100)
    }
}
