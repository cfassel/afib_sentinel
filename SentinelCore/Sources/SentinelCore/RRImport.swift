import Foundation

public enum RRImportError: Error, CustomStringConvertible {
    case missingColumns(String)
    case unreadable(URL)

    public var description: String {
        switch self {
        case .missingColumns(let header): "CSV needs t_utc_ms and rr_ms columns. Header: \(header)"
        case .unreadable(let url): "Can't read \(url.path)"
        }
    }
}

/// Reads R-R CSVs with `t_utc_ms` and `rr_ms` columns: inner tape exports (rr/rr_YYYY-MM-DD.csv)
/// and AFib Sentinel's own recordings.
public enum RRImport {
    public static func read(url: URL) throws -> [RRInterval] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw RRImportError.unreadable(url) }
        return try parse(text)
    }

    public static func parse(_ text: String) throws -> [RRInterval] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).makeIterator()
        guard let headerLine = lines.next() else { return [] }
        let header = headerLine.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let ti = header.firstIndex(of: "t_utc_ms"), let ri = header.firstIndex(of: "rr_ms") else {
            throw RRImportError.missingColumns(String(headerLine))
        }
        let needed = max(ti, ri)
        var out: [RRInterval] = []
        while let line = lines.next() {
            let cols = line.split(separator: ",", maxSplits: needed + 1, omittingEmptySubsequences: false)
            guard cols.count > needed, let tms = Double(cols[ti]), let rr = Double(cols[ri]) else { continue }
            out.append(RRInterval(t: tms / 1000, ms: rr))
        }
        out.sort { $0.t < $1.t }
        return out
    }

    /// The UTC offset written in the first row's `time_local` column (e.g. 2026-12-06T16:20:16.521-08:00).
    public static func timeZone(ofFirstRowIn text: String) -> TimeZone? {
        let lines = text.split(separator: "\n", maxSplits: 2)
        guard lines.count >= 2 else { return nil }
        let header = lines[0].split(separator: ",").map(String.init)
        guard let li = header.firstIndex(of: "time_local") else { return nil }
        let cols = lines[1].split(separator: ",", omittingEmptySubsequences: false)
        guard cols.count > li else { return nil }
        let stamp = cols[li]
        guard stamp.count >= 6 else { return nil }
        let suffix = stamp.suffix(6) // ±HH:MM
        guard let sign = suffix.first, sign == "+" || sign == "-",
              let h = Int(suffix.dropFirst().prefix(2)), let m = Int(suffix.suffix(2)) else { return nil }
        let seconds = (h * 3600 + m * 60) * (sign == "-" ? -1 : 1)
        return TimeZone(secondsFromGMT: seconds)
    }
}
