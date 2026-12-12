import Foundation
import SentinelCore

/// Append-only text file with a small write buffer. Survives the app being killed: at most
/// a few seconds of data are lost, and every file stays a valid CSV.
final class BufferedFile {
    let url: URL
    private var handle: FileHandle?
    private var buffer = Data()
    private let flushBytes: Int

    init(url: URL, header: String, flushBytes: Int = 32_768) {
        self.url = url
        self.flushBytes = flushBytes
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: header.isEmpty ? Data() : Data((header + "\n").utf8),
                          attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func append(_ line: String) {
        buffer.append(contentsOf: line.utf8)
        buffer.append(0x0A)
        if buffer.count >= flushBytes { flush() }
    }

    func flush() {
        guard !buffer.isEmpty, let handle else { return }
        try? handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func close() {
        flush()
        try? handle?.close()
        handle = nil
    }
}

/// Asleep: alarms sound (inside the alarm hours). Awake: alerts only vibrate, at any time of day.
nonisolated enum SessionMode: String, Codable, Sendable {
    case night, day
}

nonisolated struct SessionInfo: Codable, Identifiable, Hashable, Sendable {
    var id: String               // folder name
    var start: Date
    var end: Date?
    var device: String?
    var appVersion: String
    var timeZone: String
    var beats = 0
    var pacs = 0
    var hiddenBeats = 0
    var alarms = 0
    var afibEpisodes = 0
    var afibSeconds: Double = 0
    var noiseSeconds: Double = 0
    var imported = false
    /// Last time session.json was written (every few seconds while recording).
    var updated: Date?
    /// Asleep or awake: the latest, if it was switched while recording (events.csv logs each switch).
    /// nil: recorded before day mode existed, so a night.
    var mode: SessionMode?

    /// For a night that was cut off (app killed, not resumed) this stops at the last save.
    var duration: TimeInterval { (end ?? updated ?? Date()).timeIntervalSince(start) }
}

/// Writes one night's recording to Documents/Sessions/<yyyy-MM-dd_HHmmss>/:
/// rr.csv, events.csv, alarms.jsonl, ecg/ecg_<yyyy-MM-dd_HH>.csv, acc.csv, session.json.
/// Documents is visible in the Files app (On My iPhone › Sentinel) and included in iCloud backup.
final class Recorder {
    nonisolated static var sessionsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Sessions", isDirectory: true)
    }

    let folder: URL
    private(set) var info: SessionInfo
    private let rr: BufferedFile
    private let events: BufferedFile
    private let alarms: BufferedFile
    private var acc: BufferedFile?
    private var ecg: BufferedFile?
    private var ecgHourKey = ""
    private let iso: ISO8601DateFormatter
    private let hourFormat: DateFormatter
    private let encoder = JSONEncoder()

    nonisolated static let rrHeader = "time_local,t_utc_ms,rr_ms,hr_bpm,contact"
    nonisolated static let eventsHeader = "time_local,t_utc_ms,type,subtype,hr_bpm,detail"

    /// Starts a new session, or reopens an unfinished one (after iOS relaunched the app).
    init(resuming existing: SessionInfo? = nil, device: String?) {
        let tz = TimeZone.current
        iso = ISO8601DateFormatter()
        iso.timeZone = tz
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        hourFormat = DateFormatter()
        hourFormat.timeZone = tz
        hourFormat.dateFormat = "yyyy-MM-dd_HH"
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        if let existing {
            info = existing
        } else {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd_HHmmss"
            let now = Date()
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            info = SessionInfo(id: f.string(from: now), start: now, device: device, appVersion: version, timeZone: tz.identifier)
        }
        folder = Self.sessionsRoot.appendingPathComponent(info.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        rr = BufferedFile(url: folder.appendingPathComponent("rr.csv"), header: Self.rrHeader)
        events = BufferedFile(url: folder.appendingPathComponent("events.csv"), header: Self.eventsHeader, flushBytes: 0)
        alarms = BufferedFile(url: folder.appendingPathComponent("alarms.jsonl"), header: "", flushBytes: 0)
        saveInfo()
    }

    func local(_ t: Double) -> String { iso.string(from: Date(timeIntervalSince1970: t)) }

    func writeRR(_ b: RRInterval, hr: Int?, contact: Bool?) {
        info.beats += 1
        let c = contact.map { $0 ? "1" : "0" } ?? ""
        rr.append("\(local(b.t)),\(String(format: "%.3f", b.t * 1000)),\(String(format: "%.3f", b.ms)),\(hr.map(String.init) ?? ""),\(c)")
    }

    func writeEvent(_ e: EventRecord) {
        let detail = "\"" + e.detail.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        events.append("\(local(e.t)),\(String(format: "%.0f", e.t * 1000)),\(e.type),\(e.subtype),\(e.heartRateBpm.map { String(format: "%.0f", $0) } ?? ""),\(detail)")
    }

    func writeAlarm(_ a: AlarmTrigger) {
        if let data = try? JSONEncoder().encode(a), let s = String(data: data, encoding: .utf8) { alarms.append(s) }
    }

    func writeECG(times: [Double], microvolts: [Int32]) {
        guard let first = times.first else { return }
        let key = hourFormat.string(from: Date(timeIntervalSince1970: first))
        if key != ecgHourKey {
            ecg?.close()
            ecg = BufferedFile(url: folder.appendingPathComponent("ecg/ecg_\(key).csv"), header: "t_utc_ms,uv", flushBytes: 65_536)
            ecgHourKey = key
        }
        for (t, v) in zip(times, microvolts) { ecg?.append(String(format: "%.1f", t * 1000) + ",\(v)") }
    }

    func writeACC(times: [Double], samples: [PolarPMD.ACCSample]) {
        if acc == nil { acc = BufferedFile(url: folder.appendingPathComponent("acc.csv"), header: "t_utc_ms,x_mg,y_mg,z_mg", flushBytes: 65_536) }
        for (t, s) in zip(times, samples) { acc?.append(String(format: "%.0f", t * 1000) + ",\(s.x),\(s.y),\(s.z)") }
    }

    func update(_ change: (inout SessionInfo) -> Void) { change(&info) }

    func flush() {
        rr.flush()
        events.flush()
        ecg?.flush()
        acc?.flush()
        saveInfo()
    }

    func finish() {
        info.end = Date()
        rr.close()
        events.close()
        alarms.close()
        ecg?.close()
        acc?.close()
        saveInfo()
    }

    func saveInfo() {
        info.updated = Date()
        if let data = try? encoder.encode(info) { try? data.write(to: folder.appendingPathComponent("session.json"), options: .atomic) }
    }

    /// Copies the R-R from 30 min before to 10 min after a conversion into its own file.
    func saveConversionRecord(end: Double) {
        let from = end - 1800, to = end + 600
        rr.flush()
        guard let text = try? String(contentsOf: rr.url, encoding: .utf8) else { return }
        var out = Self.rrHeader + "\n"
        for line in text.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: ",", maxSplits: 2)
            guard cols.count > 1, let tms = Double(cols[1]) else { continue }
            if tms / 1000 >= from && tms / 1000 <= to { out += line + "\n" }
        }
        let name = "conversion_\(hourFormat.string(from: Date(timeIntervalSince1970: end))).csv"
        try? out.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}

enum SessionStore {
    static func list() -> [SessionInfo] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Recorder.sessionsRoot, includingPropertiesForKeys: nil) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("session.json")) else { return nil }
            return try? dec.decode(SessionInfo.self, from: data)
        }
        .sorted { $0.start > $1.start }
    }

    static func folder(_ s: SessionInfo) -> URL { Recorder.sessionsRoot.appendingPathComponent(s.id, isDirectory: true) }

    static func files(_ s: SessionInfo) -> [URL] {
        let dir = folder(s)
        let fm = FileManager.default
        var out: [URL] = []
        if let e = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
            for case let u as URL in e where u.pathExtension == "csv" || u.pathExtension == "jsonl" { out.append(u) }
        }
        return out.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func delete(_ s: SessionInfo) {
        try? FileManager.default.removeItem(at: folder(s))
    }
}
