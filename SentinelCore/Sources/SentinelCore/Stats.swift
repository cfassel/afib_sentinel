import Foundation

public enum Stats {
    public static func mean<C: Collection>(_ xs: C) -> Double where C.Element == Double {
        guard !xs.isEmpty else { return .nan }
        return xs.reduce(0, +) / Double(xs.count)
    }

    public static func median<C: Collection>(_ xs: C) -> Double where C.Element == Double {
        guard !xs.isEmpty else { return .nan }
        let s = xs.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    /// Sample standard deviation.
    public static func standardDeviation<C: Collection>(_ xs: C) -> Double where C.Element == Double {
        let n = xs.count
        guard n > 1 else { return 0 }
        let m = mean(xs)
        let ss = xs.reduce(0) { $0 + ($1 - m) * ($1 - m) }
        return (ss / Double(n - 1)).squareRoot()
    }

    /// Coefficient of variation (SD / mean).
    public static func cv<C: Collection>(_ xs: C) -> Double where C.Element == Double {
        let m = mean(xs)
        guard m > 0 else { return 0 }
        return standardDeviation(xs) / m
    }

    /// Root mean square of successive differences.
    public static func rmssd<C: Collection>(_ xs: C) -> Double where C.Element == Double {
        var prev: Double?
        var sum = 0.0
        var n = 0
        for x in xs {
            if let p = prev {
                sum += (x - p) * (x - p)
                n += 1
            }
            prev = x
        }
        return n > 0 ? (sum / Double(n)).squareRoot() : 0
    }

    /// Percent of successive differences greater than 50 ms.
    public static func pnn50<C: Collection>(_ xs: C) -> Double where C.Element == Double {
        var prev: Double?
        var over = 0
        var n = 0
        for x in xs {
            if let p = prev {
                if abs(x - p) > 50 { over += 1 }
                n += 1
            }
            prev = x
        }
        return n > 0 ? 100 * Double(over) / Double(n) : 0
    }

    public static func median3(_ a: Double, _ b: Double, _ c: Double) -> Double {
        max(min(a, b), min(max(a, b), c))
    }

    /// Pearson correlation of two equal-length series (0 if either is flat).
    public static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, a.count >= 2 else { return 0 }
        let ma = mean(a), mb = mean(b)
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for (x, y) in zip(a, b) {
            sab += (x - ma) * (y - mb)
            saa += (x - ma) * (x - ma)
            sbb += (y - mb) * (y - mb)
        }
        return saa > 0 && sbb > 0 ? sab / (saa * sbb).squareRoot() : 0
    }

    /// Coefficient of sample entropy, COSEn (Lake and Moorman, Am J Physiol Heart 2011), of R-R intervals
    /// in ms: sample entropy with templates of one beat, plus ln(2r / mean interval). The last term makes
    /// it read the same at any rate. The tolerance r starts at 30 ms and widens by 10 ms until at least
    /// 5 pairs of beats match for two beats running (up to 200 ms; no match even then is +∞). Irregular
    /// rhythm (AFib) scores high, regular rhythm low. Nil under 10 intervals.
    public static func cosen(_ ms: [Double]) -> Double? {
        let n = ms.count
        guard n >= 10 else { return nil }
        var r = 30.0
        var a = 0, b = 0
        while true {
            a = 0
            b = 0
            for i in 0..<(n - 1) {
                let x = ms[i], next = ms[i + 1]
                for j in (i + 1)..<(n - 1) where abs(x - ms[j]) <= r {
                    b += 1
                    if abs(next - ms[j + 1]) <= r { a += 1 }
                }
            }
            if a >= 5 || r >= 200 { break }
            r += 10
        }
        guard a > 0, b > 0 else { return .infinity }
        return -log(Double(a) / Double(b)) + log(2 * r / mean(ms))
    }
}

/// Median of the last `capacity` values added.
struct RollingMedian: Sendable {
    let capacity: Int
    private(set) var values: [Double] = []

    init(capacity: Int) { self.capacity = capacity }

    var count: Int { values.count }
    var median: Double? { values.isEmpty ? nil : Stats.median(values) }

    mutating func add(_ v: Double) {
        values.append(v)
        if values.count > capacity { values.removeFirst(values.count - capacity) }
    }

    mutating func reset(with seed: [Double] = []) {
        values = Array(seed.suffix(capacity))
    }
}

/// R-R intervals within the last `span` seconds.
struct TimeWindow: Sendable {
    let span: Double
    private var items: [RRInterval] = []
    private var head = 0

    init(span: Double) { self.span = span }

    var active: ArraySlice<RRInterval> { items[head...] }
    var isEmpty: Bool { head >= items.count }

    mutating func append(_ s: RRInterval) {
        items.append(s)
        trim(now: s.t)
    }

    mutating func trim(now: Double) {
        while head < items.count, items[head].t < now - span { head += 1 }
        if head > 512, head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
    }

    mutating func removeAll() {
        items.removeAll(keepingCapacity: true)
        head = 0
    }
}

/// HRV over a stretch, from clean intervals only (no extra beats, the interval after each, noise or AFib).
public struct HRVReading: Sendable, Equatable {
    public var start: Double
    public var end: Double
    /// Clean intervals it's worked out from, and those left out.
    public var beats: Int
    public var excluded: Int
    public var meanBpm: Double?
    public var rmssdMs: Double?
    public var sdnnMs: Double?
    /// Share of successive differences over 50 ms.
    public var pnn50: Double?
    /// Possible AFib during it: no HRV then.
    public var duringAFib: Bool
}
