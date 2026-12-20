import AudioToolbox
import AVFoundation
import Foundation
import Observation
import SentinelCore
import UserNotifications
#if canImport(AlarmKit)
import AlarmKit
#endif

/// Sounds alarms that work with the phone locked:
/// - In-app audio is the main alarm. The playback category ignores the Silent switch, and app audio
///   isn't touched by Do Not Disturb or Sleep Focus. It takes the media volume to maximum and ramps
///   the sound itself from soft to full, re-asserting the volume if it is turned down, plus vibration.
///   Background playback is only allowed because a silent keep-alive loop starts in the foreground.
/// - A silent time-sensitive notification puts "Get up and walk" on the lock screen at once.
/// - A backup after `backupDelay` if the alarm hasn't been dismissed (or at once if in-app audio
///   failed): an AlarmKit alarm on iOS 26, else a time-sensitive notification with sound. It's
///   delayed because a system alarm interrupts app audio and plays at the (often low) ringer volume.
/// Also runs a dead-man's switch: a system alarm/notification ~3.5 min ahead that is pushed back
/// while data keeps arriving, so a frozen or killed app still wakes you.
/// Awake (`hapticOnly`): none of the sound. Alarms vibrate and show a lock-screen notice, and the
/// dead-man's switch is a vibrating notice instead of a system alarm.
/// Walk to stop (`walkGoal` > 0): the alarm only stops once you've walked (see WalkCheck). Until
/// you're up, Apple's backup alarm comes back every `backupRepeat` seconds, and at once if the
/// volume is turned down with the phone locked (where the app can't turn it back up).
@Observable
final class AlarmController {
    private(set) var isSounding = false
    private(set) var alarmKitState = "unavailable"
    private(set) var notificationsAllowed = false
    private(set) var keepAliveRunning = false
    /// The phone's media volume, 0–1, kept up to date.
    private(set) var volume: Float = AVAudioSession.sharedInstance().outputVolume

    var useAlarmKit = true
    /// Awake: alarms only vibrate and show on the lock screen. No sound, the volume is left alone,
    /// and no system alarm (AlarmKit alarms always ring).
    var hapticOnly = false
    /// Take the media volume to maximum while an alarm sounds (and put it back afterwards).
    var overrideVolume = true
    /// Seconds from the soft start to full loudness.
    var rampSeconds: TimeInterval = 45
    /// Steps needed to stop the alarm now sounding; 0 when a tap stops it. Set before `sound(_:)`.
    var walkGoal = 0
    /// Called ~2 s into an alarm with the media volume before the alarm and now, for the log.
    var onVolumeCheck: ((_ before: Float, _ now: Float) -> Void)?
    /// Called when the media volume drops below `lowVolume` while a night is running.
    var onVolumeLowered: ((Float) -> Void)?
    /// Below this the alarm may be too quiet to wake you if it can't turn the volume up.
    static let lowVolume: Float = 0.7
    /// How soon Apple's alarm joins in when the in-app alarm couldn't turn the volume up.
    static let quietBackupDelay: TimeInterval = 20

    static let backupDelay: TimeInterval = 90
    /// Walk to stop: Apple's alarm rings again this often until you're up and walking.
    static let backupRepeat: TimeInterval = 120
    /// Awake alerts: three taps, repeated this often...
    static let buzzEvery: TimeInterval = 10
    /// ...for this long, or until dismissed. The alert stays on screen afterwards.
    static let buzzFor: TimeInterval = 120
    /// A silent sound, so the lock-screen notice vibrates the phone (and a paired Apple Watch)
    /// like any notification with sound, without making one.
    static let buzzSound = UNNotificationSound(named: UNNotificationSoundName("silence.wav"))

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var keepAlive: AVAudioPlayer?
    @ObservationIgnored private var chimePlayer: AVAudioPlayer?
    @ObservationIgnored private var vibrateTimer: Timer?
    @ObservationIgnored private var systemAlarmID: UUID?
    @ObservationIgnored private var deadMansID: UUID?
    @ObservationIgnored private var deadMansArmedAt: Date?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private let systemVolume = SystemVolume()
    @ObservationIgnored private var rampTimer: Timer?
    @ObservationIgnored private var backupTimer: Timer?
    @ObservationIgnored private var alarmStartedAt: Date?
    @ObservationIgnored private var volumeBeforeAlarm: Float?
    @ObservationIgnored private var playingFile: String?
    @ObservationIgnored private var escalationFile: String?
    @ObservationIgnored private var lastVolumeAssert = Date.distantPast
    @ObservationIgnored private var alarmText = (title: "", body: "", file: "alarm")
    @ObservationIgnored private var volumeObservation: NSKeyValueObservation?
    @ObservationIgnored private var volumeWasLow = false
    /// Steps are being counted: you're awake, so the backup alarm stands down.
    @ObservationIgnored private var userIsUp = false
    private static let volumeBeforeNightKey = "volumeBeforeNight"

    static let deadMansDelay: TimeInterval = 210

    init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                if raw == AVAudioSession.InterruptionType.ended.rawValue { self?.resumeAfterInterruption() }
            }
        }
        refreshAlarmKitState()
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let v = change.newValue else { return }
            DispatchQueue.main.async { self?.volumeChanged(v) }
        }
    }

    var systemAlarmsAvailable: Bool {
        if #available(iOS 26.0, *) { return alarmKitState == "authorized" }
        return false
    }

    // MARK: - Permissions

    func requestPermissions() async {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        notificationsAllowed = granted
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            if AlarmManager.shared.authorizationState == .notDetermined {
                _ = try? await AlarmManager.shared.requestAuthorization()
            }
        }
        #endif
        refreshAlarmKitState()
    }

    /// Asks for anything not yet decided; otherwise just reads the current state.
    func preparePermissions() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        var needsAsk = status == .notDetermined
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *), AlarmManager.shared.authorizationState == .notDetermined { needsAsk = true }
        #endif
        if needsAsk {
            await requestPermissions()
        } else {
            notificationsAllowed = status == .authorized || status == .provisional
            refreshAlarmKitState()
        }
    }

    func refreshAlarmKitState() {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            switch AlarmManager.shared.authorizationState {
            case .authorized: alarmKitState = "authorized"
            case .denied: alarmKitState = "denied"
            case .notDetermined: alarmKitState = "not asked"
            @unknown default: alarmKitState = "unknown"
            }
        }
        #endif
    }

    // MARK: - Audio session

    /// Must be called while the app is in the foreground (night start).
    func startKeepAlive() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? s.setActive(true)
        if keepAlive == nil, let url = Bundle.main.url(forResource: "silence", withExtension: "wav") {
            keepAlive = try? AVAudioPlayer(contentsOf: url)
            keepAlive?.numberOfLoops = -1
            keepAlive?.volume = 0.0
        }
        keepAliveRunning = keepAlive?.play() ?? false
        systemVolume.prepare()
    }

    func stopKeepAlive() {
        keepAlive?.stop()
        keepAliveRunning = false
        if !isSounding { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func resumeAfterInterruption() {
        try? AVAudioSession.sharedInstance().setActive(true)
        if keepAlive != nil { keepAliveRunning = keepAlive?.play() ?? false }
        if isSounding { player?.play() }
    }

    /// Media volume 0–1; in-app alarm audio follows it (AlarmKit alarms don't).
    var mediaVolume: Float { AVAudioSession.sharedInstance().outputVolume }

    // MARK: - Night volume

    /// iOS lets the app change the volume only while it's open: with the phone locked the takeover
    /// silently fails (Dec 10: every alarm logged "before=40% now=40%"). So the volume goes to 100%
    /// at bedtime, while the app is in front. Alarms still start soft: the sound itself ramps up.
    /// Call in the foreground; `restoreVolumeAfterNight()` puts the user's volume back.
    func raiseVolumeForNight() {
        let d = UserDefaults.standard
        if d.object(forKey: Self.volumeBeforeNightKey) == nil { d.set(systemVolume.current, forKey: Self.volumeBeforeNightKey) }
        systemVolume.set(1.0)
        volumeWasLow = false
    }

    /// Puts back the volume from before the night (kept across app relaunches).
    func restoreVolumeAfterNight() {
        let d = UserDefaults.standard
        guard d.object(forKey: Self.volumeBeforeNightKey) != nil else { return }
        systemVolume.set(d.float(forKey: Self.volumeBeforeNightKey))
        d.removeObject(forKey: Self.volumeBeforeNightKey)
    }

    private func volumeChanged(_ v: Float) {
        volume = v
        // While an alarm sounds the ramp keeps re-asserting full volume; don't report that fight.
        guard !isSounding else {
            // Turned down with the phone locked, before walking: Apple's alarm, which doesn't
            // follow the media volume, rings now. In front, the ramp has turned it back up by then.
            if walkGoal > 0, !userIsUp, v < Self.lowVolume {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.isSounding, self.walkGoal > 0, !self.userIsUp, self.systemAlarmID == nil,
                          self.systemVolume.current < Self.lowVolume else { return }
                    self.raiseBackup()
                }
            }
            return
        }
        if v < Self.lowVolume, !volumeWasLow {
            volumeWasLow = true
            onVolumeLowered?(v)
        } else if v >= Self.lowVolume {
            volumeWasLow = false
        }
    }

    // MARK: - Alarms

    func sound(_ trigger: AlarmTrigger) {
        if hapticOnly { buzz(trigger); return }
        // Heart alarms start with the gentler pattern; the early warning turns into the urgent
        // pattern halfway up the ramp. Lost signal keeps its own sound so it's recognisable.
        let (startFile, laterFile): (String, String) = switch trigger.kind {
        case .signalLost: ("signal_lost", "signal_lost")
        case .position: ("warning", "warning")
        case .burst, .afibOnset: ("alarm", "alarm")
        default: ("warning", "alarm")
        }
        let title = switch trigger.kind {
        case .signalLost: "Strap signal lost"
        case .position: "Change position"
        default: "Get up and walk"
        }
        let body = switch trigger.kind {
        case .signalLost: "No heartbeat data for 3 minutes. Check the strap."
        case .position: trigger.reason
        default: "\(trigger.kind.title): \(trigger.reason)"
        }
        alarmText = (title, body, laterFile)
        let howToStop = walkGoal > 0 ? "Walk \(walkGoal) steps with your phone to stop it."
            : trigger.kind == .position ? "Roll over to stop it." : "Tap to open."

        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default, options: [])
        try? s.setActive(true)

        // An escalation while already sounding keeps the ramp where it is (never back to soft).
        let escalating = isSounding
        if !escalating {
            alarmStartedAt = Date()
            lastVolumeAssert = .distantPast
            let before = systemVolume.current
            volumeBeforeAlarm = overrideVolume ? before : nil
            if overrideVolume { systemVolume.set(1.0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.isSounding else { return }
                let now = self.systemVolume.current
                self.onVolumeCheck?(before, now)
                // The volume couldn't be raised (phone locked): bring Apple's alarm in sooner.
                if now < Self.lowVolume, self.backupTimer != nil {
                    self.backupTimer?.invalidate()
                    self.backupTimer = Timer.scheduledTimer(withTimeInterval: Self.quietBackupDelay - 2, repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated { self?.raiseBackup() }
                    }
                }
            }
        }
        escalationFile = laterFile
        let elapsed = Date().timeIntervalSince(alarmStartedAt ?? Date())
        let playing = play(elapsed >= rampSeconds / 2 ? laterFile : startFile)
        applyRamp()

        rampTimer?.invalidate()
        rampTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyRamp() }
        }
        if !escalating {
            vibrateTimer?.invalidate()
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            vibrateTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
        }
        isSounding = true

        // Lock-screen text straight away, without a sound that would compete with the alarm.
        notify(id: "alarm", title: title, body: "\(body). \(howToStop)", level: .timeSensitive, sound: nil)

        if !playing {
            raiseBackup()
        } else if backupTimer == nil, systemAlarmID == nil, !userIsUp {
            backupTimer = Timer.scheduledTimer(withTimeInterval: Self.backupDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.raiseBackup() }
            }
        }
    }

    /// Asleep but already up and walking: one buzz and a lock-screen notice instead of the alarm.
    /// The notice's silent sound makes it vibrate the locked phone (and a paired Apple Watch) too.
    func nudge(_ trigger: AlarmTrigger) {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        notify(id: "walking", title: trigger.kind.title,
               body: "\(trigger.reason). You're up and walking, so no alarm.", level: .timeSensitive, sound: Self.buzzSound)
    }

    /// Awake: vibration and a lock-screen notice only. The audio session, volume and other apps'
    /// sound are left alone, and no system alarm is raised.
    private func buzz(_ trigger: AlarmTrigger) {
        let title = trigger.kind == .signalLost ? "Strap signal lost" : trigger.kind.title
        let body = trigger.kind == .signalLost ? "No heartbeat data for 3 minutes. Check the strap." : trigger.reason
        // An escalation while already buzzing taps again at once and restarts the 2 minutes.
        alarmStartedAt = Date()
        isSounding = true
        vibrateTimer?.invalidate()
        tapThreeTimes()
        vibrateTimer = Timer.scheduledTimer(withTimeInterval: Self.buzzEvery, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let start = self.alarmStartedAt, Date().timeIntervalSince(start) < Self.buzzFor - 1 {
                    self.tapThreeTimes()
                } else {
                    self.vibrateTimer?.invalidate()
                    self.vibrateTimer = nil
                }
            }
        }
        notify(id: "alarm", title: title, body: "\(body). Tap to open.", level: .timeSensitive, sound: Self.buzzSound)
    }

    private func tapThreeTimes() {
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.6) {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
        }
    }

    /// Starts looping `file` unless it's already playing. Returns whether audio is playing.
    @discardableResult
    private func play(_ file: String) -> Bool {
        if playingFile == file, player?.isPlaying == true { return true }
        guard let url = Bundle.main.url(forResource: file, withExtension: "wav"),
              let p = try? AVAudioPlayer(contentsOf: url) else { return false }
        player?.stop()
        p.numberOfLoops = -1
        p.volume = player?.volume ?? 0.05
        player = p
        playingFile = file
        return p.play()
    }

    /// Loudness rises evenly in decibels from soft to full over `rampSeconds`.
    private func applyRamp() {
        guard let start = alarmStartedAt else { return }
        let elapsed = Date().timeIntervalSince(start)
        let progress = min(1, elapsed / max(1, rampSeconds))
        // With the volume taken over, start well below full; otherwise the user's volume is already low.
        let softDB = overrideVolume ? -26.0 : -10.0
        player?.volume = Float(pow(10, softDB * (1 - progress) / 20))
        if progress >= 0.5, let later = escalationFile, later != playingFile { play(later) }
        if overrideVolume, Date().timeIntervalSince(lastVolumeAssert) >= 1, systemVolume.current < 0.99 {
            lastVolumeAssert = Date()
            systemVolume.set(1.0)
        }
    }

    /// You're up and walking: Apple's backup alarm isn't needed any more (one already ringing is
    /// left to you to dismiss). The in-app alarm keeps going until you reach the step goal.
    func userIsWalking() {
        guard isSounding else { return }
        userIsUp = true
        backupTimer?.invalidate()
        backupTimer = nil
    }

    /// The system alarm (or a notification with sound) when the in-app alarm hasn't worked.
    private func raiseBackup() {
        backupTimer?.invalidate()
        backupTimer = nil
        guard isSounding else { return }
        // Walk to stop: dismissing Apple's alarm on the lock screen doesn't end it; it comes back
        // until you're walking.
        if walkGoal > 0, !userIsUp {
            backupTimer = Timer.scheduledTimer(withTimeInterval: Self.backupRepeat, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.raiseBackup() }
            }
        }
        if useAlarmKit, systemAlarmsAvailable {
            if let old = systemAlarmID { cancelSystemAlarm(old); systemAlarmID = nil }
            scheduleSystemAlarm(in: 1, title: alarmText.title) { [weak self] id in
                guard let self else { return }
                // Dismissed while it was being scheduled: take it straight back down.
                if self.isSounding { self.systemAlarmID = id } else { self.cancelSystemAlarm(id) }
            }
        } else {
            notify(id: "alarm_backup", title: alarmText.title, body: alarmText.body, level: .timeSensitive,
                   sound: UNNotificationSound(named: UNNotificationSoundName("\(alarmText.file).wav")))
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingFile = nil
        escalationFile = nil
        rampTimer?.invalidate()
        rampTimer = nil
        backupTimer?.invalidate()
        backupTimer = nil
        vibrateTimer?.invalidate()
        vibrateTimer = nil
        alarmStartedAt = nil
        isSounding = false
        userIsUp = false
        walkGoal = 0
        if let id = systemAlarmID { cancelSystemAlarm(id) }
        systemAlarmID = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["alarm", "alarm_backup"])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["alarm", "alarm_backup"])
        if let v = volumeBeforeAlarm { systemVolume.set(v) }
        volumeBeforeAlarm = nil
        if keepAlive != nil { startKeepAlive() } else { try? AVAudioSession.sharedInstance().setActive(false) }
    }

    /// Soft one-off sound (low rate, position) that doesn't take over other audio.
    func chime() {
        if hapticOnly { AudioServicesPlaySystemSound(kSystemSoundID_Vibrate); return }
        guard let url = Bundle.main.url(forResource: "chime", withExtension: "wav") else { return }
        chimePlayer = try? AVAudioPlayer(contentsOf: url)
        // Keep it as soft as it was at the user's own volume, not at the raised night volume.
        let own = UserDefaults.standard.object(forKey: Self.volumeBeforeNightKey) as? Float ?? systemVolume.current
        chimePlayer?.volume = 0.5 * min(1, max(0.05, own) / max(0.05, systemVolume.current))
        chimePlayer?.play()
    }

    // MARK: - Notifications

    func notify(id: String = UUID().uuidString, title: String, body: String,
                level: UNNotificationInterruptionLevel = .active, sound: UNNotificationSound? = .default,
                after seconds: TimeInterval? = nil) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = sound
        c.interruptionLevel = level
        let trigger = seconds.map { UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0), repeats: false) }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: trigger))
    }

    // MARK: - Dead-man's switch

    /// Call whenever data arrives; re-arms at most every 30 s.
    func feedDeadMansSwitch(now: Date = Date()) {
        if let armed = deadMansArmedAt, now.timeIntervalSince(armed) < 30 { return }
        deadMansArmedAt = now
        let fireIn = Self.deadMansDelay
        if hapticOnly {
            // Awake: a notice that vibrates, never a ringing system alarm.
            if let id = deadMansID { cancelSystemAlarm(id) }
            deadMansID = nil
            notify(id: "deadmans", title: "Sentinel stopped receiving data",
                   body: "No heartbeat data for several minutes. Open the app and check the strap.",
                   level: .timeSensitive, sound: Self.buzzSound, after: fireIn)
        } else if useAlarmKit, systemAlarmsAvailable {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["deadmans"])
            let old = deadMansID
            scheduleSystemAlarm(in: fireIn, title: "Sentinel: no heartbeat data") { [weak self] id in
                self?.deadMansID = id
                if let old { self?.cancelSystemAlarm(old) }
            }
        } else {
            notify(id: "deadmans", title: "Sentinel stopped receiving data",
                   body: "No heartbeat data for several minutes. Open the app and check the strap.",
                   level: .timeSensitive, sound: UNNotificationSound(named: UNNotificationSoundName("signal_lost.wav")),
                   after: fireIn)
        }
    }

    func disarmDeadMansSwitch() {
        deadMansArmedAt = nil
        if let id = deadMansID { cancelSystemAlarm(id) }
        deadMansID = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["deadmans"])
    }

    // MARK: - AlarmKit

    private func scheduleSystemAlarm(in seconds: TimeInterval, title: String, done: @escaping (UUID) -> Void) {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            Task {
                if let id = try? await SystemAlarm.schedule(at: Date().addingTimeInterval(seconds), title: title) {
                    done(id)
                }
            }
        }
        #endif
    }

    private func cancelSystemAlarm(_ id: UUID) {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) { SystemAlarm.cancel(id) }
        #endif
    }
}

#if canImport(AlarmKit)
@available(iOS 26.0, *)
nonisolated struct SentinelAlarmMetadata: AlarmMetadata {}

@available(iOS 26.0, *)
enum SystemAlarm {
    static func schedule(at date: Date, title: String) async throws -> UUID {
        let id = UUID()
        let alert = AlarmPresentation.Alert(
            title: LocalizedStringResource("\(title)"),
            stopButton: AlarmButton(text: "Dismiss", textColor: .white, systemImageName: "stop.circle"))
        let attributes = AlarmAttributes<SentinelAlarmMetadata>(presentation: AlarmPresentation(alert: alert), tintColor: .red)
        let config = AlarmManager.AlarmConfiguration<SentinelAlarmMetadata>.alarm(
            // Apple's alarm sound on purpose: on the iOS 26.5 simulator a custom `.named("alarm.wav")`
            // sound crashes SpringBoard (ToneLibrary) every time the alarm fires. The app's own
            // escalating sound still plays in-app alongside this.
            schedule: .fixed(date), attributes: attributes, sound: .default)
        _ = try await AlarmManager.shared.schedule(id: id, configuration: config)
        return id
    }

    static func cancel(_ id: UUID) {
        try? AlarmManager.shared.stop(id: id)
        try? AlarmManager.shared.cancel(id: id)
    }
}
#endif
