import Foundation
import Observation
import SentinelCore

struct AppSettings: Codable, Equatable {
    var recordECG = true
    var recordACC = true
    /// Night-screen ECG strip on paper scale (25 mm/s, 10 mm/mV, 1 mm grid); off fits the trace to the strip.
    var ecgPaperScale = true
    /// Backup system alarm (AlarmKit, iOS 26) if the in-app alarm isn't dismissed, and for the dead-man's switch.
    var useAlarmKit = true
    /// Alarms take the media volume to maximum (it's put back afterwards).
    var overrideVolume = true
    /// Turn the media volume to 100% when the night starts (iOS only lets the app change it while
    /// it's open, so a locked phone at 3 am can't). Put back when the night is stopped.
    var bedtimeVolume = true
    /// Seconds from the soft start to full loudness.
    var alarmRampSeconds: Double = 45
    /// Asleep, a heart alarm stops only after this many steps with the phone (0: a tap stops it).
    var walkStepsToStop = 40
    /// Soft chime when the low-rate rule trips (it's always logged).
    var chimeOnLowRate = false
    /// Where gravity points propped up, flat and on each side (Record tab › Calibrate positions).
    /// Without it there's no position alarm.
    var postureCalibration: PostureCalibration?
    /// One-tap notes on the Notes tab, in display order.
    var quickNotes = ["Felt flutter", "Ate", "Coffee", "Alcohol", "Rolled over", "Woke up", "Shower", "Got up"]
}

/// Detector thresholds and app options, saved to UserDefaults on every change.
@Observable
final class SettingsStore {
    var detector: DetectorConfig { didSet { save() } }
    var app: AppSettings { didSet { save() } }

    private static let detectorKey = "detectorConfig.v1"
    private static let appKey = "appSettings.v1"

    init() {
        let d = UserDefaults.standard
        detector = d.data(forKey: Self.detectorKey).map(DetectorConfig.decodeMerged(from:)) ?? DetectorConfig()
        app = d.data(forKey: Self.appKey).map { decodeWithDefaults(AppSettings.self, from: $0, defaults: AppSettings()) } ?? AppSettings()
    }

    func resetDetector() { detector = DetectorConfig() }

    private func save() {
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(detector) { d.set(data, forKey: Self.detectorKey) }
        if let data = try? JSONEncoder().encode(app) { d.set(data, forKey: Self.appKey) }
    }
}
