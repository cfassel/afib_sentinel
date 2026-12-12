import Foundation

/// Polar Measurement Data (PMD) protocol, enough to stream ECG (130 Hz) and accelerometer
/// data from a Polar H10 over plain CoreBluetooth, without the Polar SDK.
///
/// Write commands to the control point (with indications enabled) and subscribe to the data
/// characteristic. Frames: [type][sensor timestamp, 8 bytes LE, ns][frame type][samples].
/// The timestamp belongs to the last sample in the frame.
public enum PolarPMD {
    public static let serviceUUID = "FB005C80-02E7-F387-1CAD-8ACD2D8DF0C8"
    public static let controlPointUUID = "FB005C81-02E7-F387-1CAD-8ACD2D8DF0C8"
    public static let dataUUID = "FB005C82-02E7-F387-1CAD-8ACD2D8DF0C8"

    public enum Measurement: UInt8, Sendable {
        case ecg = 0
        case ppg = 1
        case acc = 2
        case ppi = 3
        case gyro = 5
        case mag = 6
    }

    public enum OpCode: UInt8, Sendable {
        case getSettings = 0x01
        case start = 0x02
        case stop = 0x03
    }

    enum Setting: UInt8 {
        case sampleRate = 0x00
        case resolution = 0x01
        case range = 0x02
    }

    private static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }

    public static func getSettingsCommand(_ m: Measurement) -> [UInt8] { [OpCode.getSettings.rawValue, m.rawValue] }

    public static func startECGCommand(sampleRate: UInt16 = 130, resolution: UInt16 = 14) -> [UInt8] {
        [OpCode.start.rawValue, Measurement.ecg.rawValue]
            + [Setting.sampleRate.rawValue, 1] + le16(sampleRate)
            + [Setting.resolution.rawValue, 1] + le16(resolution)
    }

    public static func startACCCommand(sampleRate: UInt16 = 200, resolution: UInt16 = 16, rangeG: UInt16 = 8) -> [UInt8] {
        [OpCode.start.rawValue, Measurement.acc.rawValue]
            + [Setting.sampleRate.rawValue, 1] + le16(sampleRate)
            + [Setting.resolution.rawValue, 1] + le16(resolution)
            + [Setting.range.rawValue, 1] + le16(rangeG)
    }

    public static func stopCommand(_ m: Measurement) -> [UInt8] { [OpCode.stop.rawValue, m.rawValue] }

    public struct ControlPointResponse: Sendable, Equatable {
        public var opCode: UInt8
        public var measurement: UInt8
        /// 0 = success. 6 = already in state, 5 = invalid state, 7 = invalid measurement type...
        public var errorCode: UInt8
        public var parameters: [UInt8]

        public var succeeded: Bool { errorCode == 0 || errorCode == 6 }

        public init?(bytes: [UInt8]) {
            guard bytes.count >= 4, bytes[0] == 0xF0 else { return nil }
            opCode = bytes[1]
            measurement = bytes[2]
            errorCode = bytes[3]
            parameters = Array(bytes.dropFirst(4))
        }
    }

    public struct ECGFrame: Sendable, Equatable {
        public var sensorTimestampNs: UInt64
        public var microvolts: [Int32]
    }

    public struct ACCSample: Sendable, Equatable {
        public var x: Int32
        public var y: Int32
        public var z: Int32
    }

    public struct ACCFrame: Sendable, Equatable {
        public var sensorTimestampNs: UInt64
        /// Milli-g.
        public var samples: [ACCSample]
    }

    public enum Frame: Sendable, Equatable {
        case ecg(ECGFrame)
        case acc(ACCFrame)
        case unsupported(measurement: UInt8, frameType: UInt8)
    }

    public static func parseFrame(_ bytes: [UInt8]) -> Frame? {
        guard bytes.count >= 10 else { return nil }
        var ts: UInt64 = 0
        for k in 0..<8 { ts |= UInt64(bytes[1 + k]) << (8 * UInt64(k)) }
        let measurement = bytes[0]
        let frameType = bytes[9]
        let payload = Array(bytes[10...])

        switch (measurement, frameType) {
        case (Measurement.ecg.rawValue, 0x00):
            return .ecg(ECGFrame(sensorTimestampNs: ts, microvolts: signedSamples(payload, width: 3)))
        case (Measurement.acc.rawValue, 0x00), (Measurement.acc.rawValue, 0x01), (Measurement.acc.rawValue, 0x02):
            let width = Int(frameType) + 1
            let v = signedSamples(payload, width: width)
            let samples = stride(from: 0, to: v.count - 2, by: 3).map { ACCSample(x: v[$0], y: v[$0 + 1], z: v[$0 + 2]) }
            return .acc(ACCFrame(sensorTimestampNs: ts, samples: samples))
        default:
            return .unsupported(measurement: measurement, frameType: frameType)
        }
    }

    /// Little-endian signed integers of `width` bytes.
    static func signedSamples(_ b: [UInt8], width: Int) -> [Int32] {
        var out: [Int32] = []
        out.reserveCapacity(b.count / width)
        var i = 0
        while i + width <= b.count {
            var u: UInt32 = 0
            for k in 0..<width { u |= UInt32(b[i + k]) << (8 * UInt32(k)) }
            let shift = UInt32(32 - 8 * width)
            out.append(Int32(bitPattern: u << shift) >> shift)
            i += width
        }
        return out
    }
}

/// Maps the strap's sensor clock (ns) to Unix time. Tracks the lower envelope of
/// (receive time - sensor time), which is the offset plus the smallest Bluetooth latency,
/// and lets it creep upward slowly to follow clock drift.
public struct SensorClockMapper: Sendable {
    public private(set) var offset: Double?
    /// Seconds per frame the offset may rise (drift allowance).
    public var creepPerFrame: Double = 0.001

    public init() {}

    public mutating func update(sensorNs: UInt64, receivedAt now: Double) {
        let candidate = now - Double(sensorNs) / 1e9
        if let o = offset {
            offset = min(candidate, o + creepPerFrame)
        } else {
            offset = candidate
        }
    }

    public func unixTime(sensorNs: UInt64) -> Double? {
        offset.map { Double(sensorNs) / 1e9 + $0 }
    }

    /// Unix times for `count` samples whose last sample is at `sensorNs`.
    public func sampleTimes(lastSensorNs: UInt64, count: Int, sampleRate: Double) -> [Double] {
        guard let last = unixTime(sensorNs: lastSensorNs), count > 0 else { return [] }
        let dt = 1 / sampleRate
        return (0..<count).map { last - Double(count - 1 - $0) * dt }
    }

    public mutating func reset() { offset = nil }
}
