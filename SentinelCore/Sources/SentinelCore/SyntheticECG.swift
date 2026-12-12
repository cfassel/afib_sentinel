import Foundation

/// A cartoon ECG (in µV) for the demo strip: Gaussian P, QRS and T waves. Not physiological detail,
/// just enough to show sinus rhythm (P before every QRS) versus AFib (no P waves, wavy baseline).
public enum SyntheticECG {
    /// QRS complex and T wave of a beat whose R peak is at `dt` = 0 seconds.
    public static func qrst(at dt: Double) -> Double {
        wave(dt, at: -0.035, width: 0.010, height: -110)    // Q
            + wave(dt, at: 0, width: 0.011, height: 1150)    // R
            + wave(dt, at: 0.035, width: 0.012, height: -260) // S
            + wave(dt, at: 0.26, width: 0.045, height: 280)   // T
    }

    /// P wave of a beat whose R peak is at `dt` = 0 seconds (it comes before the R peak).
    public static func pWave(at dt: Double) -> Double {
        wave(dt, at: -0.16, width: 0.022, height: 130)
    }

    /// Fibrillatory baseline seen in AFib instead of P waves.
    public static func fibrillation(at t: Double) -> Double {
        35 * sin(2 * .pi * 6.3 * t) + 22 * sin(2 * .pi * 8.9 * t + 1.3)
    }

    /// Slow breathing drift.
    public static func wander(at t: Double) -> Double {
        40 * sin(2 * .pi * 0.25 * t)
    }

    private static func wave(_ x: Double, at mu: Double, width sigma: Double, height a: Double) -> Double {
        let d = x - mu
        guard abs(d) < 6 * sigma else { return 0 }
        return a * exp(-d * d / (2 * sigma * sigma))
    }
}
