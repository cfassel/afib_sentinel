import Foundation

/// Mean acceleration over a few still seconds: gravity as the strap sees it (milli-g). The H10's x
/// axis runs along the torso and z out of the chest.
public struct Gravity: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    public var magnitude: Double { (x * x + y * y + z * z).squareRoot() }
    /// How far the torso is raised from lying flat, in degrees (90 upright).
    public var incline: Double { magnitude > 0 ? asin(min(1, abs(x) / magnitude)) * 180 / .pi : 0 }
    /// Rotation about the torso axis, in degrees: 0 with the chest up, about ±90 on a side.
    public var roll: Double { atan2(y, z) * 180 / .pi }
}

public enum Posture: String, Codable, Sendable {
    case upright, back, left, right, front
    /// On a side, without a calibration to say which.
    case side
}

/// A posture as it holds over a few still seconds.
public struct PostureReading: Sendable, Hashable {
    public var posture: Posture
    /// Torso raised from flat, degrees.
    public var incline: Double
    /// Rotation about the torso, degrees.
    public var roll: Double
    /// Lower than halfway between the calibrated flat and propped angles; nil without a calibration
    /// that can tell them apart.
    public var flat: Bool?
    /// The reading went by a calibration the strap still matches.
    public var calibrated: Bool
}

/// Where gravity points with the wearer propped up as they sleep, flat on their back, and on each
/// side, recorded at bedtime (`PostureCalibrator`). It says which way round the strap sits, which
/// side is which, and how propped counts as propped.
public struct PostureCalibration: Codable, Sendable, Hashable {
    public var propped: Gravity
    public var flat: Gravity
    public var left: Gravity
    public var right: Gravity
    /// When it was recorded (Unix time).
    public var t: Double

    public init(propped: Gravity, flat: Gravity, left: Gravity, right: Gravity, t: Double) {
        self.propped = propped
        self.flat = flat
        self.left = left
        self.right = right
        self.t = t
    }

    /// Torso angles under this count as flat: halfway between the two lying-on-the-back angles. Nil
    /// when they're under 10° apart (no lying-flat alarm then).
    public var flatBelow: Double? {
        let p = propped.incline, f = flat.incline
        return p - f >= 10 ? (p + f) / 2 : nil
    }

    /// The x axis points the same way now as at calibration (reads negative upright when worn the
    /// usual way). Only judged when the torso is raised enough to tell.
    func strapMatches(_ g: Gravity) -> Bool {
        guard g.incline > 12, propped.incline > 12 else { return true }
        return (g.x < 0) == (propped.x < 0)
    }

    /// Event-log form: "propped=-250,22,952 flat=… left=… right=…".
    public var eventDetail: String {
        func f(_ g: Gravity) -> String { String(format: "%.0f,%.0f,%.0f", g.x, g.y, g.z) }
        return "propped=\(f(propped)) flat=\(f(flat)) left=\(f(left)) right=\(f(right))"
    }

    public init?(eventDetail: String, t: Double) {
        var found: [String: Gravity] = [:]
        for part in eventDetail.split(separator: " ") {
            let kv = part.split(separator: "=")
            guard kv.count == 2 else { continue }
            let v = kv[1].split(separator: ",").compactMap { Double($0) }
            guard v.count == 3 else { continue }
            found[String(kv[0])] = Gravity(x: v[0], y: v[1], z: v[2])
        }
        guard let p = found["propped"], let f = found["flat"], let l = found["left"], let r = found["right"] else { return nil }
        self.init(propped: p, flat: f, left: l, right: r, t: t)
    }
}

public enum PostureMath {
    /// At least this far raised is upright (sitting or standing), as for walking (`MotionTracker`).
    public static let uprightIncline = 55.0

    /// Smallest difference between two angles, in degrees (0–180).
    static func angleBetween(_ a: Double, _ b: Double) -> Double {
        let d = abs((a - b).truncatingRemainder(dividingBy: 360))
        return d > 180 ? 360 - d : d
    }

    /// The posture `g` shows. `wasFlat` (the last posture was flat) moves the flat line 2.5° up, and
    /// otherwise 2.5° down, so lying right at it doesn't flip back and forth.
    public static func reading(_ g: Gravity, calibration: PostureCalibration?, wasFlat: Bool = false) -> PostureReading {
        let incline = g.incline, roll = g.roll
        // Chest down with the torso raised 30° or more is sitting or standing bent forward, not lying face down.
        let bentForward = incline >= 30 && angleBetween(roll, (calibration?.propped.roll ?? 0) + 180) < 45
        guard incline < uprightIncline, !bentForward else {
            return PostureReading(posture: .upright, incline: incline, roll: roll, flat: false,
                                  calibrated: calibration.map { $0.strapMatches(g) } ?? false)
        }
        guard let c = calibration, c.strapMatches(g) else {
            let off = abs(roll)
            let p: Posture = off < 45 ? .back : (off > 135 ? .front : .side)
            return PostureReading(posture: p, incline: incline, roll: roll, flat: nil, calibrated: false)
        }
        let back = c.propped.roll
        let options: [(Posture, Double)] = [(.back, back), (.left, c.left.roll), (.right, c.right.roll), (.front, back + 180)]
        let p = options.min { angleBetween(roll, $0.1) < angleBetween(roll, $1.1) }!.0
        return PostureReading(posture: p, incline: incline, roll: roll,
                              flat: c.flatBelow.map { incline < $0 + (wasFlat ? 2.5 : -2.5) }, calibrated: true)
    }
}

/// Guides a bedtime calibration: propped up as you sleep, flat on your back, on your left side, on
/// your right side. Each step waits 3 s for you to settle, then takes 3 still seconds. Sides must be
/// at least 45° round from your back and from each other.
public struct PostureCalibrator: Sendable {
    public enum Step: Int, CaseIterable, Sendable { case propped, flat, left, right }

    public static let settleSeconds = 3.0
    public static let holdSeconds = 3.0
    /// Giving up on a step after this long.
    public static let timeoutSeconds = 40.0
    /// Total wobble allowed while holding still (mg).
    static let stillWobble = 30.0

    /// The step under way; nil once finished or failed.
    public private(set) var step: Step? = .propped
    public private(set) var recorded: [Step: Gravity] = [:]
    /// Why it stopped without a calibration.
    public private(set) var problem: String?
    public private(set) var calibration: PostureCalibration?
    /// The current step is waiting for this (shown while it waits too long).
    public private(set) var waitingFor: String?
    private var stepStart: Double?
    private var window: [(t: Double, g: Gravity)] = []
    private var lastT: Double = 0

    public init() {}

    /// How far the current step is, 0–1.
    public var stepProgress: Double {
        guard let s = stepStart else { return 0 }
        return min(1, (lastT - s) / (Self.settleSeconds + Self.holdSeconds))
    }

    public mutating func append(times: [Double], samples: [PolarPMD.ACCSample]) {
        for (t, s) in zip(times, samples) where step != nil {
            lastT = t
            if stepStart == nil { stepStart = t }
            window.append((t, Gravity(x: Double(s.x), y: Double(s.y), z: Double(s.z))))
            window.removeAll { $0.t < t - Self.holdSeconds }
            evaluate(at: t)
        }
    }

    private mutating func evaluate(at t: Double) {
        guard let step, let start = stepStart else { return }
        if t - start > Self.timeoutSeconds {
            problem = waitingFor ?? "Couldn't hold still long enough."
            self.step = nil
            return
        }
        guard t - start >= Self.settleSeconds + Self.holdSeconds, window.count >= 20 else { return }
        let n = Double(window.count)
        let mean = Gravity(x: window.reduce(0) { $0 + $1.g.x } / n, y: window.reduce(0) { $0 + $1.g.y } / n,
                           z: window.reduce(0) { $0 + $1.g.z } / n)
        let wobble = (window.reduce(0) { $0 + pow($1.g.magnitude - mean.magnitude, 2) } / n).squareRoot()
        let spread = window.map { PostureMath.angleBetween($0.g.roll, mean.roll) }.max() ?? 0
        guard wobble < Self.stillWobble, spread < 15 else {
            waitingFor = "Hold still for 3 seconds."
            return
        }
        guard mean.incline < PostureMath.uprightIncline else {
            waitingFor = "Lie down for this step."
            return
        }
        if let problem = mismatch(step, mean) {
            waitingFor = problem
            return
        }
        recorded[step] = mean
        waitingFor = nil
        stepStart = nil
        window = []
        if let next = Step(rawValue: step.rawValue + 1) {
            self.step = next
        } else {
            self.step = nil
            calibration = PostureCalibration(propped: recorded[.propped]!, flat: recorded[.flat]!,
                                             left: recorded[.left]!, right: recorded[.right]!, t: t)
        }
    }

    /// What's wrong with `g` for `step`, or nil.
    private func mismatch(_ step: Step, _ g: Gravity) -> String? {
        guard let back = recorded[.propped] else { return nil }
        switch step {
        case .propped, .flat:
            return nil
        case .left:
            return PostureMath.angleBetween(g.roll, back.roll) < 45 ? "Roll further onto your left side." : nil
        case .right:
            if PostureMath.angleBetween(g.roll, back.roll) < 45 { return "Roll further onto your right side." }
            if let left = recorded[.left], PostureMath.angleBetween(g.roll, left.roll) < 45 {
                return "That looks like your left side. Roll onto your right."
            }
            return nil
        }
    }
}

/// Follows the posture through the night: a new one counts once it has held for 5 still seconds,
/// dated from when it began. Movement in between keeps the last one.
struct PostureWatch: Sendable {
    static let stableSeconds = 5.0
    private(set) var current: PostureReading?
    /// When `current` began.
    private(set) var since: Double = 0
    /// When the wearer last went flat, while they still are.
    private(set) var flatSince: Double?
    /// The last still reading that matched `current`, and the last that was flat: only still seconds
    /// confirmed in a posture count towards its alarm, not the 5 s it takes the next one to count.
    private(set) var confirmedAt: Double = 0
    private(set) var flatConfirmedAt: Double = 0
    private var candidate: (reading: PostureReading, since: Double)?

    /// Feed the reading of the last few seconds (nil while moving). Returns the new posture when it changes.
    mutating func update(t: Double, reading: PostureReading?) -> PostureReading? {
        guard let r = reading else { return nil }
        if Self.isFlat(r) { flatConfirmedAt = t }
        if let c = current, Self.same(c, r) {
            candidate = nil
            current = r
            confirmedAt = t
            return nil
        }
        if let cand = candidate, Self.same(cand.reading, r) {
            guard t - cand.since >= Self.stableSeconds else { return nil }
            let wasFlat = current.map(Self.isFlat) ?? false
            current = r
            since = cand.since
            confirmedAt = t
            // Rolling from back to side while flat keeps the flat clock running.
            if !Self.isFlat(r) { flatSince = nil } else if !wasFlat { flatSince = cand.since }
            candidate = nil
            return r
        }
        candidate = (r, t)
        return nil
    }

    mutating func reset() {
        current = nil
        candidate = nil
        flatSince = nil
    }

    /// Flat on the back or a side. Face down is left out: bending over reads like it.
    static func isFlat(_ r: PostureReading) -> Bool { r.flat == true && r.posture != .upright && r.posture != .front }

    private static func same(_ a: PostureReading, _ b: PostureReading) -> Bool {
        a.posture == b.posture && a.flat == b.flat && a.calibrated == b.calibrated
    }
}
