import Foundation
import SentinelCore

/// A recording loaded for review.
nonisolated struct SessionData: Sendable {
    struct MinutePoint: Sendable, Identifiable {
        var t: Double
        var bpm: Double
        var id: Double { t }
    }
    struct Episode: Sendable, Identifiable {
        var start: Double
        var end: Double
        /// Still irregular when the recording stopped: `end` is just the last beat.
        var ongoing = false
        var id: Double { start }
    }

    var heartRate: [MinutePoint] = []
    var events: [EventRecord] = []
    var episodes: [Episode] = []
    var beats = 0
    var first: Double?
    var last: Double?
}

nonisolated enum SessionLoader {
    static func load(folder: URL) -> SessionData {
        var data = SessionData()
        if let rr = try? RRImport.read(url: folder.appendingPathComponent("rr.csv")) {
            data.beats = rr.count
            data.first = rr.first?.t
            data.last = rr.last?.t
            var bins: [Int: (sum: Double, n: Int)] = [:]
            for b in rr where b.ms >= 300 && b.ms <= 2500 {
                let m = Int(b.t / 60)
                bins[m, default: (0, 0)].sum += b.ms
                bins[m, default: (0, 0)].n += 1
            }
            data.heartRate = bins.filter { $0.value.n >= 10 }.map { SessionData.MinutePoint(t: Double($0.key * 60), bpm: 60_000 * Double($0.value.n) / $0.value.sum) }
                .sorted { $0.t < $1.t }
        }
        data.events = readEvents(folder.appendingPathComponent("events.csv"))
        var openStart: Double?
        for e in data.events {
            if e.type == "afib_onset" { openStart = e.t }
            if e.type == "afib_end", let detail = value("start", in: e.detail) {
                data.episodes.append(.init(start: detail, end: e.t))
                openStart = nil
            }
        }
        if let s = openStart, let last = data.last { data.episodes.append(.init(start: s, end: last, ongoing: true)) }
        return data
    }

    static func readEvents(_ url: URL) -> [EventRecord] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [EventRecord] = []
        for line in text.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: ",", maxSplits: 5, omittingEmptySubsequences: false)
            guard cols.count >= 6, let tms = Double(cols[1]) else { continue }
            var detail = String(cols[5])
            if detail.hasPrefix("\""), detail.hasSuffix("\""), detail.count >= 2 {
                detail = String(detail.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
            }
            out.append(EventRecord(t: tms / 1000, type: String(cols[2]), subtype: String(cols[3]),
                                   heartRateBpm: Double(cols[4]), detail: detail))
        }
        return out.sorted { $0.t < $1.t }
    }

    static func value(_ key: String, in detail: String) -> Double? {
        for part in detail.split(separator: " ") where part.hasPrefix("\(key)=") {
            return Double(part.dropFirst(key.count + 1))
        }
        return nil
    }

    /// Imports an R-R CSV (inner tape rr_YYYY-MM-DD.csv or a Sentinel rr.csv) as a new session
    /// and runs the detector over it. Returns the session folder name.
    static func importRR(from source: URL, config: DetectorConfig) throws -> String {
        let text = try String(contentsOf: source, encoding: .utf8)
        let beats = try RRImport.parse(text)
        guard let first = beats.first, let last = beats.last else { throw RRImportError.unreadable(source) }
        let tz = RRImport.timeZone(ofFirstRowIn: text) ?? .current

        let name = "import_" + source.deletingPathExtension().lastPathComponent
        let folder = Recorder.sessionsRoot.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let iso = ISO8601DateFormatter()
        iso.timeZone = tz
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func local(_ t: Double) -> String { iso.string(from: Date(timeIntervalSince1970: t)) }

        var rr = Recorder.rrHeader + "\n"
        rr.reserveCapacity(beats.count * 64)
        for b in beats { rr += "\(local(b.t)),\(String(format: "%.3f", b.t * 1000)),\(String(format: "%.3f", b.ms)),,\n" }
        try rr.write(to: folder.appendingPathComponent("rr.csv"), atomically: true, encoding: .utf8)

        var detector = RhythmDetector(config: config, timeZone: tz)
        // Same as the replay tool: each alarm taken to be walked off after 45 s.
        detector.assumedAlarmSeconds = 45
        // Same path as the replay tool, including the final check of pauses still being held.
        let events = detector.replay(beats: beats)

        var info = SessionInfo(id: name, start: first.date, end: last.date, device: "Imported: \(source.lastPathComponent)",
                               appVersion: "import", timeZone: tz.identifier, beats: beats.count, imported: true)
        var csv = Recorder.eventsHeader + "\n"
        for e in events {
            let r = e.record
            switch e {
            case .ectopic(let b) where b.check != .ecgUnreadable: b.kind == .pac ? (info.pacs += 1) : (info.hiddenBeats += 1)
            case .alarm: info.alarms += 1
            case .afibOnset: info.afibEpisodes += 1
            case .afibEnd(let ep): info.afibSeconds += (ep.end ?? ep.start) - ep.start
            case .noise(let s, let end): info.noiseSeconds += end - s
            default: break
            }
            let detail = "\"" + r.detail.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            csv += "\(local(r.t)),\(String(format: "%.0f", r.t * 1000)),\(r.type),\(r.subtype),\(r.heartRateBpm.map { String(format: "%.0f", $0) } ?? ""),\(detail)\n"
        }
        try csv.write(to: folder.appendingPathComponent("events.csv"), atomically: true, encoding: .utf8)

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(info).write(to: folder.appendingPathComponent("session.json"))
        return name
    }
}
