import Foundation

/// One R-R interval: the time between two heartbeats.
public struct RRInterval: Sendable, Hashable, Codable {
    /// Time of the R peak that ends this interval, in Unix seconds.
    public var t: Double
    /// Interval length in milliseconds.
    public var ms: Double

    public init(t: Double, ms: Double) {
        self.t = t
        self.ms = ms
    }

    public var bpm: Double { 60_000 / ms }
    public var date: Date { Date(timeIntervalSince1970: t) }
    /// Time of the R peak that starts this interval.
    public var startT: Double { t - ms / 1000 }
}

/// A daily time-of-day window, such as 22:00–08:00. Wraps past midnight when start > end.
public struct DailyWindow: Codable, Sendable, Equatable {
    /// Minutes after local midnight.
    public var startMinute: Int
    public var endMinute: Int

    public init(startMinute: Int, endMinute: Int) {
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    public static let allDay = DailyWindow(startMinute: 0, endMinute: 0)

    public func contains(minuteOfDay m: Int) -> Bool {
        if startMinute == endMinute { return true }
        if startMinute < endMinute { return m >= startMinute && m < endMinute }
        return m >= startMinute || m < endMinute
    }

    public func contains(_ t: Double, timeZone: TimeZone) -> Bool {
        contains(minuteOfDay: Self.minuteOfDay(t, timeZone: timeZone))
    }

    public static func minuteOfDay(_ t: Double, timeZone: TimeZone) -> Int {
        let local = t + Double(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: t)))
        let secondsIntoDay = local.truncatingRemainder(dividingBy: 86_400)
        let positive = secondsIntoDay < 0 ? secondsIntoDay + 86_400 : secondsIntoDay
        return Int(positive / 60)
    }
}
