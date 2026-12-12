import Foundation

/// Bluetooth Heart Rate Measurement characteristic (0x2A37) as sent by the Polar H10.
public struct HeartRateMeasurement: Sendable, Equatable {
    public static let serviceUUID = "180D"
    public static let characteristicUUID = "2A37"
    public static let batteryServiceUUID = "180F"
    public static let batteryLevelUUID = "2A19"

    public var heartRate: Int
    /// nil when the sensor doesn't report contact.
    public var sensorContact: Bool?
    public var energyExpended: Int?
    /// R-R intervals in 1/1024 s units, oldest first.
    public var rrIntervals1024: [UInt16]

    public var rrMs: [Double] { rrIntervals1024.map { Double($0) * 1000 / 1024 } }

    public init(heartRate: Int, sensorContact: Bool?, energyExpended: Int?, rrIntervals1024: [UInt16]) {
        self.heartRate = heartRate
        self.sensorContact = sensorContact
        self.energyExpended = energyExpended
        self.rrIntervals1024 = rrIntervals1024
    }

    public init?(bytes: [UInt8]) {
        guard bytes.count >= 2 else { return nil }
        let flags = bytes[0]
        var i = 1
        func u16() -> UInt16? {
            guard i + 1 < bytes.count else { return nil }
            defer { i += 2 }
            return UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8
        }
        if flags & 0x01 != 0 {
            guard let hr = u16() else { return nil }
            heartRate = Int(hr)
        } else {
            heartRate = Int(bytes[i])
            i += 1
        }
        sensorContact = flags & 0x04 != 0 ? (flags & 0x02 != 0) : nil
        if flags & 0x08 != 0 {
            guard let ee = u16() else { return nil }
            energyExpended = Int(ee)
        } else {
            energyExpended = nil
        }
        var rr: [UInt16] = []
        if flags & 0x10 != 0 {
            while let v = u16() { rr.append(v) }
        }
        rrIntervals1024 = rr
    }

    public init?(data: Data) { self.init(bytes: [UInt8](data)) }
}

/// Turns R-R intervals from notifications (which carry no beat times) into timestamped beats.
///
/// Beats are chained interval by interval, so their spacing is exactly the strap's R-R values.
/// The chain is tied to the receive time only loosely, because Bluetooth delivery is uneven:
/// - Falling behind the receive time usually means a notification arrived late, and the ones
///   after it catch up. Only a lag of more than `maxLagSeconds` that lasts `lagConfirmSeconds`
///   (R-R values really were lost) moves the chain forward. Jumping on the first late packet
///   counted the delay twice (Dec 10: twice ~4.5 s, leaving every later beat ~9 s off its ECG).
/// - Running ahead of the receive time is impossible for real beats, so the chain is eased back
///   by shortening its steps by at most `maxSlew` until it no longer leads by `maxLeadSeconds`.
///   Timestamps always increase; the stored R-R values are never changed.
public struct BeatClock: Sendable {
    public var maxLeadSeconds: Double = 0.25
    public var maxLagSeconds: Double = 3.0
    public var lagConfirmSeconds: Double = 10.0
    public var maxSlew: Double = 0.1
    public private(set) var lastBeat: Double?
    private var lagSince: Double?
    private var smallestLag = Double.infinity

    public init() {}

    public mutating func timestamp(rrMs: [Double], receivedAt now: Double) -> [RRInterval] {
        guard !rrMs.isEmpty else { return [] }
        let total = rrMs.reduce(0, +) / 1000
        var t = now - total
        var scale = 1.0
        if let last = lastBeat {
            t = last
            let lag = now - (last + total)
            if lag > maxLagSeconds {
                if lagSince == nil { lagSince = now }
                smallestLag = min(smallestLag, lag)
                if now - (lagSince ?? now) >= lagConfirmSeconds {
                    // Still behind after all this time: R-R values were lost. Jump over the gap.
                    t = last + smallestLag
                    lagSince = nil
                    smallestLag = .infinity
                }
            } else {
                lagSince = nil
                smallestLag = .infinity
                if -lag > maxLeadSeconds {
                    scale = 1 - min(maxSlew, (-lag - maxLeadSeconds) / total)
                }
            }
        }
        var out: [RRInterval] = []
        out.reserveCapacity(rrMs.count)
        for ms in rrMs {
            t += ms / 1000 * scale
            out.append(RRInterval(t: t, ms: ms))
        }
        lastBeat = t
        return out
    }

    public mutating func reset() {
        lastBeat = nil
        lagSince = nil
        smallestLag = .infinity
    }
}
