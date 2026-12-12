import Foundation
import Testing
@testable import SentinelCore

@Suite("ECG files for browsing")
struct ECGFilesTests {
    @Test("Reads Sentinel's ECG CSV: header, fractions, negatives, CRLF, bad rows skipped")
    func parse() {
        let text = "t_utc_ms,uv\n1796898776921.5,105\n1796898776929.2,-38\r\nbad,row\n1796898776937.0,0\n1796898776944"
        let p = ECGFiles.parse(Data(text.utf8))
        #expect(p.microvolts == [105, -38, 0])
        #expect(p.times.count == 3)
        #expect(abs(p.times[0] - 1_796_898_776.9215) < 1e-6)
        #expect(abs(p.times[1] - 1_796_898_776.9292) < 1e-6)
        // Same result as the general importer.
        let general = ECGImport.parse("t_utc_ms,uv\n1796898776921.5,105\n1796898776929.2,-38\n")
        #expect(general.microvolts == [105, -38])
    }

    @Test("Finds a file's time range from its ends")
    func timeRange() throws {
        var text = "t_utc_ms,uv\n"
        for k in 0..<5000 { text += String(format: "%.1f", 1_000_000.0 + Double(k) * 7.7) + ",\(k % 300 - 150)\n" }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ecg_test_\(UUID().uuidString).csv")
        try text.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let r = try #require(ECGFiles.timeRange(of: url))
        #expect(abs(r.lowerBound - 1000.0) < 1e-6)
        #expect(abs(r.upperBound - (1_000_000.0 + 4999 * 7.7) / 1000) < 1e-6)
    }

    @Test("Lines a stretch of strap beats up with its ECG")
    func alignment() throws {
        var s = PauseScenario()
        s.regular(120)
        s.makeStrap()
        let (t, v) = s.ecg()
        let beats = Array(s.strap[40..<80])
        let off = try #require(ECGAlignment.offset(beats: beats, ecgTimes: t, ecgMicrovolts: v))
        #expect(abs(off - PauseScenario.strapDelay) < 0.03)
    }

    @Test("Dec 10: browsing shifts match the detector's (2.65 s early on, 7.5 s after 3:09)",
          .enabled(if: Recordings.phoneAvailable("2026-12-10_023257")))
    func dec10() throws {
        let folder = Recordings.phone("2026-12-10_023257")
        let beats = try RRImport.read(url: folder.appendingPathComponent("rr.csv"))
        for (hour, clock, expected) in [("02", "02:35:00", 2.65), ("05", "05:17:30", 7.48)] {
            let url = folder.appendingPathComponent("ecg/ecg_2026-12-10_\(hour).csv")
            let range = try #require(ECGFiles.timeRange(of: url))
            let ecg = ECGFiles.parse(try Data(contentsOf: url))
            #expect(abs(ecg.times.first! - range.lowerBound) < 1e-6 && abs(ecg.times.last! - range.upperBound) < 1e-6)
            let c = Recordings.at(10, clock)
            let near = beats.filter { abs($0.t - c) <= 20 }
            let i = ecg.times.firstIndex { $0 >= c - 40 }!, j = ecg.times.firstIndex { $0 >= c + 25 }!
            let off = try #require(ECGAlignment.offset(beats: near, ecgTimes: Array(ecg.times[i..<j]),
                                                       ecgMicrovolts: Array(ecg.microvolts[i..<j])))
            #expect(abs(off - expected) < 0.1)
        }
    }
}
