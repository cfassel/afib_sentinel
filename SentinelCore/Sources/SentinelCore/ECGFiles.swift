import Foundation

/// Reading Sentinel's hourly ECG files (ecg/ecg_<yyyy-MM-dd_HH>.csv, `t_utc_ms,uv`) for review.
public enum ECGFiles {
    /// Parses a whole file. Hand-rolled because an hour is ~470,000 rows: splitting strings is
    /// several times slower on the phone.
    public static func parse(_ data: Data) -> (times: [Double], microvolts: [Int32]) {
        var times: [Double] = [], uv: [Int32] = []
        times.reserveCapacity(data.count / 19)
        uv.reserveCapacity(data.count / 19)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var i = 0
            // Header row (starts with a letter).
            if n > 0, b[0] >= 0x41 { while i < n, b[i] != 0x0A { i += 1 }; i += 1 }
            while i < n {
                var ok = true
                // Time in ms, possibly with a fraction.
                var whole = 0.0, frac = 0.0, scale = 1.0, digits = 0
                while i < n, b[i] >= 0x30, b[i] <= 0x39 { whole = whole * 10 + Double(b[i] - 0x30); i += 1; digits += 1 }
                if i < n, b[i] == 0x2E {
                    i += 1
                    while i < n, b[i] >= 0x30, b[i] <= 0x39 { scale /= 10; frac += Double(b[i] - 0x30) * scale; i += 1 }
                }
                if digits == 0 || i >= n || b[i] != 0x2C { ok = false } else { i += 1 }
                // Microvolts, possibly negative.
                var neg = false, v: Int64 = 0, vdigits = 0
                if ok, i < n, b[i] == 0x2D { neg = true; i += 1 }
                while ok, i < n, b[i] >= 0x30, b[i] <= 0x39 { v = v * 10 + Int64(b[i] - 0x30); i += 1; vdigits += 1 }
                if vdigits == 0 { ok = false }
                if ok, i == n || b[i] == 0x0A || b[i] == 0x0D {
                    times.append((whole + frac) / 1000)
                    uv.append(Int32(clamping: neg ? -v : v))
                }
                while i < n, b[i] != 0x0A { i += 1 }
                i += 1
            }
        }
        return (times, uv)
    }

    /// Times of the first and last sample, read from the ends of the file without loading it.
    public static func timeRange(of url: URL) -> ClosedRange<Double>? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 256), let size = try? h.seekToEnd() else { return nil }
        let tailStart = size > 256 ? size - 256 : 0
        try? h.seek(toOffset: tailStart)
        guard let tail = try? h.readToEnd() else { return nil }
        let first = parse(head).times.first
        // The tail starts mid-line: drop everything before the first newline.
        let cut = tailStart == 0 ? tail : (tail.firstIndex(of: 0x0A).map { tail[tail.index(after: $0)...] } ?? Data())
        let last = parse(Data(cut)).times.last
        guard let a = first, let z = last ?? first, z >= a else { return nil }
        return a...z
    }
}

/// Lines up a stretch of a recording's strap beats with its ECG after the fact (for browsing),
/// the same way the detector does live: by matching R-R patterns.
public enum ECGAlignment {
    /// Strap beat time minus ECG time, from `beats` (strap clock, ideally ~30–40 of them) and ECG
    /// samples covering them. `previous` (a neighbouring stretch's shift) settles a steady rhythm
    /// that could match one beat off. Nil when the two can't be lined up.
    public static func offset(beats: [RRInterval], ecgTimes: [Double], ecgMicrovolts: [Int32],
                              previous: Double? = nil) -> Double? {
        var w = ECGWindow(keepSeconds: .infinity)
        w.append(times: ecgTimes, microvolts: ecgMicrovolts)
        let found = w.offsetCandidates(beats: beats)
        guard let best = found.first, Double(best.matched) >= 0.6 * Double(beats.count) else { return nil }
        if let p = previous, let near = found.first(where: { abs($0.offset - p) < 0.15 }),
           Double(near.matched) >= 0.8 * Double(best.matched) {
            return near.offset
        }
        let runnerUp = found.dropFirst().first?.matched ?? 0
        return Double(runnerUp) <= 0.8 * Double(best.matched) ? best.offset : nil
    }
}
