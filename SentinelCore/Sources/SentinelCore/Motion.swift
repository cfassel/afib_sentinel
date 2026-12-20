import Foundation

/// What the strap's accelerometer says the wearer is doing.
public enum Activity: String, Codable, Sendable {
    /// Torso upright and moving like walking for most of the last 12 s.
    case walking
    /// Torso upright (standing or sitting up) but not walking.
    case upright
    /// Lying down: flat, on a side, or propped on pillows.
    case lying
    /// No recent accelerometer data to judge by.
    case unknown
}

/// Posture and walking from the H10's accelerometer (milli-g). Its x axis runs along the torso, so
/// it carries gravity when upright: about −980 mg standing, −250 to −700 lying propped up (Dec 18,
/// Dec 20). The last 12 s are judged in 2 s pieces. A piece is upright when gravity lies within 35°
/// of the torso axis, and active when the total acceleration wobbles by 50 mg or more (walking
/// gave 80–600 mg, standing still 3–25, lying 3–8). Walking takes 5 upright pieces of 6 and 4
/// active ones, so a jolt or a few steps after standing still don't count: at 2:40:15 on Dec 18
/// the wearer had been standing still for 8 s and moved only as the extra beat came.
public struct MotionTracker: Sendable {
    public static let windowSeconds = 12.0
    static let pieceSeconds = 2.0
    static let uprightCos = 0.82
    static let activeWobbleMg = 50.0
    static let uprightPiecesNeeded = 5
    static let activePiecesNeeded = 4
    /// Data older than this before the moment judged counts as none (the stream stopped).
    static let staleSeconds = 5.0

    private var t: [Double] = []
    private var x: [Float] = []
    private var y: [Float] = []
    private var z: [Float] = []

    public init() {}

    public mutating func append(times: [Double], samples: [PolarPMD.ACCSample]) {
        for (time, s) in zip(times, samples) {
            if let last = t.last, time <= last { continue }
            t.append(time)
            x.append(Float(s.x))
            y.append(Float(s.y))
            z.append(Float(s.z))
        }
        // Keep a little more than one window.
        guard let newest = t.last, let first = t.first, newest - first > 3 * Self.windowSeconds else { return }
        let cut = t.firstIndex { $0 >= newest - 2 * Self.windowSeconds } ?? 0
        t.removeFirst(cut)
        x.removeFirst(cut)
        y.removeFirst(cut)
        z.removeFirst(cut)
    }

    public mutating func reset() {
        t = []
        x = []
        y = []
        z = []
    }

    /// The wearer's activity over the 12 s up to `time`.
    public func activity(at time: Double) -> Activity {
        let start = time - Self.windowSeconds
        let lo = firstIndex(atOrAfter: start)
        let hi = firstIndex(atOrAfter: time + 1e-6)
        guard hi - lo >= 60, t[hi - 1] >= time - Self.staleSeconds else { return .unknown }
        var upright = 0, active = 0, judged = 0
        var i = lo
        for piece in 1...Int(Self.windowSeconds / Self.pieceSeconds) {
            let end = start + Double(piece) * Self.pieceSeconds
            let j = Swift.min(hi, firstIndex(atOrAfter: end, from: i))
            defer { i = j }
            let n = j - i
            guard n >= 10 else { continue }
            judged += 1
            var sx: Float = 0, sy: Float = 0, sz: Float = 0, sm: Float = 0, smm: Float = 0
            for k in i..<j {
                sx += x[k]; sy += y[k]; sz += z[k]
                let m = (x[k] * x[k] + y[k] * y[k] + z[k] * z[k]).squareRoot()
                sm += m
                smm += m * m
            }
            let fn = Float(n)
            let (mx, my, mz) = (sx / fn, sy / fn, sz / fn)
            let g = (mx * mx + my * my + mz * mz).squareRoot()
            if g > 0, Double(abs(mx) / g) >= Self.uprightCos { upright += 1 }
            let mean = sm / fn
            let wobble = Swift.max(0, smm / fn - mean * mean).squareRoot()
            if Double(wobble) >= Self.activeWobbleMg { active += 1 }
        }
        guard judged >= 3 else { return .unknown }
        if upright >= Self.uprightPiecesNeeded {
            return active >= Self.activePiecesNeeded ? .walking : .upright
        }
        return .lying
    }

    /// How much the total acceleration wobbles within `seconds` either side of `time` (mg); nil without
    /// data. Still: 2.6–5.4 at the real extra beats on Dec 10; arm movement on a phone call: 10–19.
    public func wobble(around time: Double, seconds: Double = 1) -> Double? {
        let lo = firstIndex(atOrAfter: time - seconds)
        let hi = firstIndex(atOrAfter: time + seconds)
        guard hi - lo >= 10 else { return nil }
        var sm: Double = 0, smm: Double = 0
        for k in lo..<hi {
            let m = Double((x[k] * x[k] + y[k] * y[k] + z[k] * z[k]).squareRoot())
            sm += m
            smm += m * m
        }
        let n = Double(hi - lo)
        return (max(0, smm / n - (sm / n) * (sm / n))).squareRoot()
    }

    /// Mean gravity over the `seconds` up to `time` if the wearer held still (total acceleration
    /// wobbling under 30 mg; lying still gave 3–8), else nil.
    public func stillGravity(at time: Double, seconds: Double = 3) -> Gravity? {
        let lo = firstIndex(atOrAfter: time - seconds)
        let hi = firstIndex(atOrAfter: time + 1e-6)
        guard hi - lo >= 20, t[hi - 1] >= time - 1 else { return nil }
        var sx: Double = 0, sy: Double = 0, sz: Double = 0, sm: Double = 0, smm: Double = 0
        for k in lo..<hi {
            let (a, b, c) = (Double(x[k]), Double(y[k]), Double(z[k]))
            sx += a; sy += b; sz += c
            let m = (a * a + b * b + c * c).squareRoot()
            sm += m
            smm += m * m
        }
        let n = Double(hi - lo)
        let mean = sm / n
        guard (max(0, smm / n - mean * mean)).squareRoot() < 30 else { return nil }
        return Gravity(x: sx / n, y: sy / n, z: sz / n)
    }

    private func firstIndex(atOrAfter time: Double, from: Int = 0) -> Int {
        var lo = from, hi = t.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if t[mid] < time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// Reading Sentinel's acc.csv (`t_utc_ms,x_mg,y_mg,z_mg`).
public enum ACCFiles {
    public static func looksLikeACC(_ text: Substring) -> Bool {
        text.prefix(64).lowercased().hasPrefix("t_utc_ms,x_mg")
    }

    /// Parses a whole file. Hand-rolled like `ECGFiles.parse`: a night is over a million rows.
    public static func parse(_ data: Data) -> (times: [Double], samples: [PolarPMD.ACCSample]) {
        var times: [Double] = [], samples: [PolarPMD.ACCSample] = []
        times.reserveCapacity(data.count / 24)
        samples.reserveCapacity(data.count / 24)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var i = 0
            if n > 0, b[0] >= 0x41 { while i < n, b[i] != 0x0A { i += 1 }; i += 1 }
            func number() -> Double? {
                var neg = false, v = 0.0, digits = 0, scale = 1.0, frac = 0.0
                if i < n, b[i] == 0x2D { neg = true; i += 1 }
                while i < n, b[i] >= 0x30, b[i] <= 0x39 { v = v * 10 + Double(b[i] - 0x30); i += 1; digits += 1 }
                if i < n, b[i] == 0x2E {
                    i += 1
                    while i < n, b[i] >= 0x30, b[i] <= 0x39 { scale /= 10; frac += Double(b[i] - 0x30) * scale; i += 1 }
                }
                guard digits > 0 else { return nil }
                return neg ? -(v + frac) : v + frac
            }
            while i < n {
                var values: [Double] = []
                values.reserveCapacity(4)
                while values.count < 4, let v = number() {
                    values.append(v)
                    if i < n, b[i] == 0x2C { i += 1 } else { break }
                }
                if values.count == 4, i == n || b[i] == 0x0A || b[i] == 0x0D {
                    times.append(values[0] / 1000)
                    samples.append(PolarPMD.ACCSample(x: Int32(values[1]), y: Int32(values[2]), z: Int32(values[3])))
                }
                while i < n, b[i] != 0x0A { i += 1 }
                i += 1
            }
        }
        return (times, samples)
    }
}
