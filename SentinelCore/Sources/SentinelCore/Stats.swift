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
