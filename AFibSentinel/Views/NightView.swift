import Charts
import SentinelCore
import SwiftUI

struct NightView: View {
    @Environment(NightSession.self) private var session

    var body: some View {
        if session.isRecording {
            MonitorView()
        } else {
            NavigationStack { PreflightView() }
        }
    }
}

// MARK: - Before the night

private struct PreflightView: View {
    @Environment(NightSession.self) private var session
    @Environment(SettingsStore.self) private var settings
    @Environment(PolarH10Client.self) private var ble
    @Environment(AlarmController.self) private var alarms
    @State private var showConnect = false
    @State private var mode: SessionMode = .night
    @State private var suggested = false

    var body: some View {
        List {
            Section {
                Button { showConnect = true } label: { StrapRow() }
                    .foregroundStyle(.primary)
            } header: {
                Text("Strap")
            }

            Section {
                Picker("Mode", selection: $mode) {
                    Text("Asleep").tag(SessionMode.night)
                    Text("Awake").tag(SessionMode.day)
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(mode == .night
                     ? "Alarms sound loud enough to wake you, at any time of day."
                     : "For sitting at your desk or walking. Alerts only vibrate and show on the lock screen, at any time of day. No sound, and your volume is left alone.")
            }

            if mode == .day {
                Section {
                    CheckRow(ok: alarms.notificationsAllowed, title: "Notifications allowed",
                             detail: "Needed for the lock-screen alert.")
                    CheckRow(ok: true, title: "Vibrate only",
                             detail: "Three taps, repeated every \(Int(AlarmController.buzzEvery))\u{00A0}s for \(Int(AlarmController.buzzFor / 60))\u{00A0}min or until you tap Got it. You can switch to Asleep while recording.")
                    if !alarms.notificationsAllowed {
                        Button("Allow alerts") { Task { await alarms.requestPermissions() } }
                    }
                } header: {
                    Text("Before you start")
                }
            } else {
                nightChecks
            }

            Section {
                Button {
                    session.start(mode: mode)
                } label: {
                    Label(mode == .night ? "Start night" : "Start day", systemImage: mode == .night ? "moon.fill" : "sun.max.fill")
                        .font(.title2.bold())
                        .frame(maxWidth: .infinity, minHeight: 64)
                }
                .buttonStyle(.borderedProminent)
                .listRowInsets(EdgeInsets())
                .disabled(ble.pairedID == nil)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if ble.pairedID == nil { Text("Pair your Polar H10 first.") }
                    Text("Personal experiment. Not a medical device and not a substitute for medical care.")
                    Button("Try a demo \(mode == .night ? "night" : "day") (8 synthetic minutes in about 25 seconds)") { session.startDemo(mode: mode) }
                        .font(.footnote)
                }
            }
        }
        .navigationTitle(mode == .night ? "Tonight" : "Today")
        .sheet(isPresented: $showConnect) { ConnectView() }
        .onAppear {
            // Suggest by the clock once: asleep during the hours set in Settings, awake outside them.
            guard !suggested else { return }
            suggested = true
            mode = settings.detector.quietWindow.contains(Date().timeIntervalSince1970, timeZone: .current) ? .night : .day
        }
        .task {
            UIDevice.current.isBatteryMonitoringEnabled = true
            await alarms.preparePermissions()
            if settings.app.walkStepsToStop > 0 { await session.walk.prepareAccess() }
        }
    }

    private var walkDetail: String {
        switch session.walk.access {
        case .ready: "Heart alarms have no button: take your phone and walk. Leave the phone where you can grab it, not tied down by a short cable."
        case .notAsked: "Allow Motion & Fitness when asked, or alarms stop with a tap instead."
        case .denied: "Motion & Fitness is off for AFib Sentinel (iOS Settings › Privacy & Security › Motion & Fitness), so alarms stop with a tap."
        case .unsupported: "This phone can't count steps, so alarms stop with a tap."
        }
    }

    @ViewBuilder private var nightChecks: some View {
        Section {
            CheckRow(ok: alarms.notificationsAllowed, title: "Notifications allowed",
                     detail: "Needed for the fallback alarm and the back-in-rhythm notice.")
            if #available(iOS 26.0, *) {
                CheckRow(ok: alarms.systemAlarmsAvailable, title: "System alarms allowed",
                         detail: "Backup alarm if you sleep through AFib Sentinel's own, or if it stops getting data (\(alarms.alarmKitState)).")
            }
            if settings.app.overrideVolume, settings.app.bedtimeVolume {
                CheckRow(ok: true, title: "Volume goes to 100% when you start",
                         detail: "With the phone locked iOS won't let the alarm turn it up, so AFib Sentinel does it now and puts yours back when you stop. Alarms still start soft and reach full volume in \(Int(settings.app.alarmRampSeconds))\u{00A0}s, even with Silent or Sleep Focus on.")
            } else if settings.app.overrideVolume {
                CheckRow(ok: alarms.volume >= AlarmController.lowVolume, title: "Media volume up",
                         detail: "With the phone locked the alarm can't turn the volume up, so it plays at your volume (now \(Int((alarms.volume * 100).rounded()))%).")
            } else {
                CheckRow(ok: alarms.mediaVolume >= 0.5, title: "Media volume at least half",
                         detail: "The alarm plays at media volume (now \(Int(alarms.mediaVolume * 100))%).")
            }
            if settings.app.walkStepsToStop > 0 {
                CheckRow(ok: session.walk.access == .ready, title: "Walk \(settings.app.walkStepsToStop) steps to stop an alarm",
                         detail: walkDetail)
            }
            CheckRow(ok: UIDevice.current.batteryState != .unplugged, title: "Phone charging",
                     detail: "A night of Bluetooth and ECG recording uses battery.")
            if !alarms.notificationsAllowed || alarms.alarmKitState == "not asked" {
                Button("Allow alerts") { Task { await alarms.requestPermissions() } }
            }
        } header: {
            Text("Before bed")
        }
    }
}

struct StrapRow: View {
    @Environment(PolarH10Client.self) private var ble

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "heart.circle.fill")
                .font(.largeTitle)
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(ble.deviceName ?? ble.pairedName ?? "No strap paired").font(.headline)
                Text(status).font(.subheadline).foregroundStyle(.secondary)
                if let msg = ble.statusMessage, ble.link != .connected {
                    Text(msg).font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if let b = ble.batteryPercent { Label("\(b)%", systemImage: "battery.75").font(.caption) }
        }
    }

    private var status: String {
        switch ble.link {
        case .off: "Bluetooth unavailable"
        case .idle: ble.pairedID == nil ? "Tap to pair" : "Not connected. Tap to connect."
        case .connecting: "Connecting…"
        case .connected: "Connected" + (ble.ecgStreaming ? " · ECG on" : "") + (ble.rssi.map { " · \($0) dBm" } ?? "")
        case .reconnecting: "Lost connection, reconnecting…"
        }
    }

    private var color: Color {
        switch ble.link {
        case .connected: .green
        case .connecting, .reconnecting: .orange
        default: .secondary
        }
    }
}

private struct CheckRow: View {
    let ok: Bool
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
            VStack(alignment: .leading) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - During the night

/// The Record screen while recording: everything but recent events fits on one screen.
private struct MonitorView: View {
    @Environment(NightSession.self) private var session
    @Environment(PolarH10Client.self) private var ble
    @State private var confirmStop = false
    @State private var lookBack = false
    @State private var calibrating = false
    @State private var pWaveTip = false

    static let card = Color(white: 0.11)
    static let heartRed = Color(red: 1, green: 0.45, blue: 0.45)
    static let asleepIndigo = Color(red: 0.37, green: 0.36, blue: 0.9)
    /// The phone's volume shows yellow below this (alarms may be quiet), the strap's battery red below 20%.
    static let volumeWarning: Float = 0.75

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                topBar
                warnings
                topRow
                rhythmCard
                HStack(alignment: .top, spacing: 8) {
                    countsBox
                    positionBox.frame(width: 138)
                }
                .fixedSize(horizontal: false, vertical: true)
                actionButtons
                recentEvents
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(Color(white: 0.92))
        .confirmationDialog("Stop recording?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop recording", role: .destructive) { session.stop() }
        }
        .sheet(isPresented: $lookBack) {
            if let info = session.sessionInfo { LookBackSheet(info: info) }
        }
        .sheet(isPresented: $calibrating) { CalibrationSheet() }
        .task {
            // Resumed mid-night after an update never passed the bedtime checks: ask here.
            if session.mode == .night, session.settings.app.walkStepsToStop > 0 { await session.walk.prepareAccess() }
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        TimelineView(.periodic(from: .now, by: 5)) { ctx in
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Circle().fill(linkColor(now: ctx.date)).frame(width: 8, height: 8)
                    Text(linkText(now: ctx.date)).foregroundStyle(.white)
                    if let start = session.startedAt {
                        Text(Format.duration(ctx.date.timeIntervalSince(start))).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                if let b = ble.batteryPercent {
                    Text("Strap \(b)%").foregroundStyle(b < 20 ? Color.red : Color.secondary)
                }
                volumeButton
                modeToggle
            }
            .font(.footnote)
            .monospacedDigit()
            .frame(minHeight: 44)
        }
    }

    private func linkText(now: Date) -> String {
        if session.demoRunning { return "Demo" }
        switch ble.link {
        case .connected:
            if let last = session.lastBeatAt, now.timeIntervalSince(last) > 15 {
                return "No data \(Int(now.timeIntervalSince(last)))\u{00A0}s"
            }
            if session.sensorContact == false { return "Poor contact" }
            return "Recording"
        case .reconnecting, .connecting: return "Reconnecting…"
        default: return "Strap off"
        }
    }

    private func linkColor(now: Date) -> Color {
        if session.demoRunning { return .blue }
        guard ble.link == .connected, let last = session.lastBeatAt, now.timeIntervalSince(last) < 15 else { return .orange }
        return .green
    }

    /// The phone's volume; tap to turn it up for alarms (with the phone locked iOS won't let them).
    private var volumeButton: some View {
        let v = session.alarms.volume
        let pct = Int((v * 100).rounded())
        let low = v < Self.volumeWarning
        return Button { session.alarms.raiseVolumeForNight() } label: {
            HStack(spacing: 3) {
                Image(systemName: low ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
                Text("\(pct)%")
            }
            .foregroundStyle(low ? Color.yellow : Color.secondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Phone volume \(pct) percent")
        .accessibilityHint("Turns the volume up for alarms")
    }

    /// Asleep (moon): alarms sound. Awake (sun): alerts only vibrate.
    private var modeToggle: some View {
        let asleep = session.mode == .night
        return Button { session.setMode(asleep ? .day : .night) } label: {
            ZStack(alignment: asleep ? .trailing : .leading) {
                Capsule().fill(asleep ? Self.asleepIndigo : Color(white: 0.23)).frame(width: 56, height: 32)
                Circle().fill(.white).frame(width: 28, height: 28)
                    .overlay {
                        Image(systemName: asleep ? "moon.fill" : "sun.max.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(asleep ? Self.asleepIndigo : .orange)
                    }
                    .padding(2)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .animation(.snappy(duration: 0.2), value: asleep)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Mode")
        .accessibilityValue(asleep ? "Asleep: alarms sound" : "Awake: alerts vibrate")
        .accessibilityHint(asleep ? "Switches to awake" : "Switches to asleep")
    }

    @ViewBuilder private var warnings: some View {
        if session.phoneBatteryWarning {
            Label("Phone battery below 20%. Plug it in.", systemImage: "battery.25")
                .font(.footnote).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
        }
        if session.snapshot.noisy {
            Label("Noisy signal. Detection paused until it clears. Check the strap.", systemImage: "waveform.path.ecg")
                .font(.footnote).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
        }
        if session.snapshot.signalLost {
            Label("No data from the strap.", systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Heart rate, P waves, HRV (or possible AFib)

    private var topRow: some View {
        HStack(spacing: 8) {
            heartRateBox.frame(width: 150)
            if let ep = session.snapshot.episode {
                afibBox(ep)
            } else {
                pWaveBox
                hrvBox
            }
        }
        .frame(minHeight: 96)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var heartRateBox: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(session.snapshot.heartRateBpm.map { String(format: "%.0f", $0) } ?? session.deviceHeartRate.map(String.init) ?? "--")
                .font(.system(size: 56, weight: .thin, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Self.heartRed)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text("bpm").font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 16).fill(Self.card))
    }

    private func stat(_ title: String, _ value: String, unit: String? = nil, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.title2).monospacedDigit().foregroundStyle(.white)
                if let unit { Text(unit).font(.footnote).foregroundStyle(.secondary) }
            }
            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Self.card))
    }

    /// Share of recent beats with a P wave, and its size: tap for what that means.
    private var pWaveBox: some View {
        let s = session.snapshot
        let (value, detail): (String, String) = {
            if session.isDemo { return ("—", "no ECG in the demo") }
            guard ble.ecgStreaming else { return ("—", "ECG off") }
            guard let uv = s.pWaveMicrovolts else { return ("—", "learning your beats") }
            guard let share = s.pWaveShare else { return ("—", String(format: "%.0f µV · can't judge now", uv)) }
            return (String(format: "%.0f%%", share * 100), String(format: "%.0f µV", uv))
        }()
        return Button { pWaveTip = true } label: { stat("P waves", value, detail) }
            .buttonStyle(.plain)
            .accessibilityHint("Explains the P-wave check")
            .popover(isPresented: $pWaveTip) {
                Text("AFib Sentinel checks each beat for a P wave: sinus rhythm has one, AFib doesn't, and an AFib episode only ends once they're back. A bigger P wave makes the check surer. Wetting the electrodes, or moving the strap a little higher or lower, can change its size: keep the position where it reads highest.")
                    .font(.footnote)
                    .padding()
                    .frame(width: 300)
                    .presentationCompactAdaptation(.popover)
            }
    }

    /// RMSSD of the last minute's clean beats (none while the rhythm may be AFib, or the signal is noisy).
    private var hrvBox: some View {
        if let v = session.snapshot.rmssd60Ms {
            return stat("HRV", String(format: "%.0f", v), unit: "ms", "last 60 s")
        }
        return stat("HRV", "—", session.snapshot.noisy ? "noisy signal" : "needs a clean minute")
    }

    private func afibBox(_ ep: AFibEpisode) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            // Up to the last beat: the same as now while beats arrive, and right in the demo, whose beats run ahead.
            let dur = max(0, (session.snapshot.lastBeat ?? ctx.date.timeIntervalSince1970) - ep.start)
            VStack(alignment: .leading, spacing: 2) {
                Text("Possible AFib").font(.footnote.weight(.semibold)).foregroundStyle(Color(red: 1, green: 0.41, blue: 0.38))
                Text(Format.duration(dur)).font(.title2).monospacedDigit().foregroundStyle(.white)
                // From its first irregular beat; confirmed after it had lasted a while.
                Text("since \(Format.clock(ep.start))" + (ep.inProgressAtRecordingStart ? " or earlier" : "")
                     + " · confirmed \(Format.clock(ep.confirmedAt))")
                    .font(.caption2).foregroundStyle(Color(red: 1, green: 0.71, blue: 0.69))
                if session.snapshot.conversionCueAt != nil {
                    Label("Conversion often follows: keep moving", systemImage: "figure.walk")
                        .font(.caption2).foregroundStyle(.green)
                }
                if dur >= 12 * 3600 {
                    Text("Reaches 24 hours at \(Date(timeIntervalSince1970: ep.start + 24 * 3600).formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.red.opacity(0.18)))
        }
    }

    // MARK: ECG and R-R

    private var rhythmCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            LiveECGView(height: 144, inCard: true)
            Rectangle().fill(Color(white: 0.22)).frame(height: 1).padding(.horizontal, 12)
            Text("R-R intervals (ms)").font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 8)
            Tachogram(beats: session.recentBeats, extras: session.recentEvents.filter { $0.type == "extra_beat" },
                      afib: EventStyle.afibRanges(session.recentEvents))
                .frame(height: 170)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
        }
        .background(RoundedRectangle(cornerRadius: 16).fill(Self.card))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: Counts and position

    private var countsBox: some View {
        let s = session.snapshot
        return VStack(alignment: .leading, spacing: 4) {
            Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 2) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    Text("5 min")
                    Text("60 min")
                }
                .font(.caption2).foregroundStyle(.secondary)
                GridRow {
                    Text("Early beats").font(.footnote).foregroundStyle(.white)
                    Text("\(s.pacsLast5Min)").font(.title3).foregroundStyle(s.pacsLast5Min > 0 ? Color.orange : Color.white)
                    Text("\(s.pacsLast60Min)").font(.title3).foregroundStyle(.white)
                }
                GridRow {
                    Text("All extra beats").font(.footnote).foregroundStyle(.white)
                    Text("\(s.extraBeatsLast5Min)").font(.title3).foregroundStyle(.white)
                    Text("\(s.extraBeatsLast60Min)").font(.title3).foregroundStyle(.white)
                }
            }
            .monospacedDigit()
            if s.unconfirmedLast60Min > 0 {
                Text("Includes \(s.unconfirmedLast60Min) unconfirmed").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Self.card))
    }

    private var canCalibrate: Bool { ble.accStreaming && !session.isDemo }

    /// Tonight's posture; tap to calibrate.
    private var positionBox: some View {
        let p = session.snapshot.posture
        let calibration = session.settings.app.postureCalibration
        let title: String = {
            guard let p else { return "—" }
            switch p.posture {
            case .upright: return "Up"
            case .back: return "On your back"
            case .left: return "Left side"
            case .right: return "Right side"
            case .front: return "Face down"
            case .side: return "On your side"
            }
        }()
        let (detail, warn): (String, Bool) = {
            if session.isDemo { return ("not in the demo", false) }
            guard ble.accStreaming else { return ("accelerometer off", true) }
            guard let p else { return ("waiting", false) }
            if calibration == nil { return ("not calibrated", true) }
            if p.calibrated == false, p.posture != .upright { return ("calibrate again", true) }
            if p.posture == .upright { return ("calibrated", false) }
            return (String(format: "raised %.0f°", p.incline) + (p.flat == true ? ", flat" : ""), false)
        }()
        return Button { calibrating = true } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Position").font(.caption).foregroundStyle(.secondary)
                Text(title).font(.body).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
                HStack(spacing: 4) {
                    if p.map({ $0.posture != .upright }) ?? false { InclineIcon().stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)).frame(width: 16, height: 11) }
                    Text(detail).lineLimit(1).minimumScaleFactor(0.8)
                }
                .font(.caption)
                .foregroundStyle(warn ? Color.orange : Color.secondary)
                Spacer(minLength: 0)
                Text("Calibrate").font(.caption2).foregroundStyle(canCalibrate ? Color.blue : Color.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Self.card))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canCalibrate)
        .accessibilityLabel("Position: \(title), \(detail)")
        .accessibilityHint("Calibrates positions")
    }

    // MARK: Buttons and events

    private var actionButtons: some View {
        HStack(spacing: 8) {
            Button { lookBack = true } label: {
                Label("Scroll back", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(.white)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.17)))
            }
            .disabled(session.sessionInfo == nil || session.isDemo)
            .opacity(session.sessionInfo == nil || session.isDemo ? 0.5 : 1)
            Button { confirmStop = true } label: {
                Text("Stop recording")
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(Color(red: 1, green: 0.41, blue: 0.38))
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.17)))
            }
        }
        .buttonStyle(.plain)
        .font(.body)
    }

    private var recentEvents: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent events").font(.footnote).foregroundStyle(.secondary)
            ForEach(session.recentEvents.filter { $0.type != "artifact" && $0.type != "hrv" }.prefix(40), id: \.self) { e in
                HStack(alignment: .top) {
                    Text(Format.clock(e.t)).monospacedDigit().foregroundStyle(.secondary)
                    Text(EventStyle.label(e)).foregroundStyle(EventStyle.color(e))
                    Spacer(minLength: 0)
                }
                .font(.footnote)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A back raised on a wedge, for the position box.
private struct InclineIcon: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.55, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - r.width * 0.12, y: r.minY + r.height * 0.45))
        p.addEllipse(in: CGRect(x: r.maxX - r.width * 0.3, y: r.minY, width: r.height * 0.36, height: r.height * 0.36))
        return p
    }
}

/// Tonight's ECG and R-R so far, opened from the Record screen at the latest beat.
private struct LookBackSheet: View {
    let info: SessionInfo
    @Environment(\.dismiss) private var dismiss
    @State private var events: [EventRecord]?

    var body: some View {
        NavigationStack {
            Group {
                if let events {
                    // A few seconds back: the newest ECG reaches the phone after the strap's beats.
                    ECGBrowserView(info: info, events: events, start: Date().timeIntervalSince1970 - 8)
                } else {
                    ProgressView("Loading…")
                }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            let url = SessionStore.folder(info).appendingPathComponent("events.csv")
            events = await Task.detached { SessionLoader.readEvents(url) }.value
        }
    }
}

/// R-R intervals of the last few minutes, one dot per beat. Extra beats are marked: filled when the
/// ECG confirmed them, a ring when they count on their timing alone.
struct Tachogram: View {
    let beats: [RRInterval]
    var extras: [EventRecord] = []
    /// Possible-AFib stretches: the extra beats logged in them turned out to be AFib, so they get no mark.
    var afib: [ClosedRange<Double>] = []
    static let range = 300.0...1800.0

    private struct Mark: Identifiable {
        let beat: RRInterval
        let pac: Bool
        var id: Double { beat.t }
    }

    /// The beat each extra beat's interval ends at, split by how sure it is.
    private var marks: (confirmed: [Mark], unconfirmed: [Mark]) {
        var confirmed: [Mark] = [], unconfirmed: [Mark] = []
        guard let first = beats.first?.t else { return ([], []) }
        for e in extras where e.t >= first - 0.05 && !afib.contains(where: { $0.contains(e.t) }) {
            guard let b = beats.first(where: { $0.t >= e.t - 0.05 }), b.t - e.t < 2 else { continue }
            switch EventStyle.standing(e) {
            case .confirmed: confirmed.append(Mark(beat: b, pac: e.subtype == "PAC"))
            case .unconfirmed: unconfirmed.append(Mark(beat: b, pac: e.subtype == "PAC"))
            case .notCounted: break
            }
        }
        return (confirmed, unconfirmed)
    }

    private func clamped(_ ms: Double) -> Double { min(max(ms, Self.range.lowerBound), Self.range.upperBound) }

    var body: some View {
        let m = marks
        Chart {
            ForEach(beats, id: \.t) { b in
                // Intervals beyond the scale are pinned to its edge as triangles rather than dropped.
                let outside = b.ms > Self.range.upperBound || b.ms < Self.range.lowerBound
                PointMark(x: .value("Time", b.date), y: .value("R-R (ms)", clamped(b.ms)))
                    .symbol(outside ? .triangle : .circle)
                    .symbolSize(outside ? 40 : 10)
                    .foregroundStyle(outside ? Color.orange : Color(red: 1, green: 0.45, blue: 0.45).opacity(0.8))
            }
            ForEach(m.confirmed) { x in
                PointMark(x: .value("Time", x.beat.date), y: .value("R-R (ms)", clamped(x.beat.ms)))
                    .symbolSize(45)
                    .foregroundStyle(x.pac ? Color.orange : Color.purple)
            }
            ForEach(m.unconfirmed) { x in
                PointMark(x: .value("Time", x.beat.date), y: .value("R-R (ms)", clamped(x.beat.ms)))
                    .symbol {
                        Circle().strokeBorder(x.pac ? Color.orange : Color.purple, lineWidth: 1.5).frame(width: 9, height: 9)
                    }
            }
        }
        .chartYScale(domain: Self.range)
        .chartXAxis { AxisMarks(values: .stride(by: .minute)) { _ in AxisGridLine().foregroundStyle(.gray.opacity(0.3)) } }
        .chartYAxis { AxisMarks(position: .leading, values: [500, 1000, 1500]) }
    }
}

enum EventStyle {
    static func label(_ e: EventRecord) -> String {
        switch e.type {
        case "extra_beat":
            (e.detail.contains("shape=early_then_normal") ? "Odd-shaped early beat, then a normal one (counted once)"
                : e.detail.contains("strap_missed=true")
                    ? (e.subtype == "PAC" ? "Early beat (PAC) the strap missed, found in the ECG" : "Wide extra beat (probable PVC) the strap missed, found in the ECG")
                : e.detail.contains("shape=between_beats") ? "Extra beat between two normal ones: the strap missed it, the ECG shows it"
                : e.subtype == "PAC" ? "Early beat (PAC)" : "Hidden extra beat (probable PVC)") + checkSuffix(e)
        case "extra_beat_ruled_out":
            e.detail.contains("check=artifact") ? "Movement, not an extra beat: the rhythm didn't change (not counted)"
                : "Strap glitch: the ECG shows no extra beat (not counted)"
        case "volume_low": "Phone volume turned down (\(e.detail.replacingOccurrences(of: "volume=", with: ""))): alarms quieter"
        case "alarm": "ALARM: \(AlarmKind(rawValue: e.subtype)?.title ?? e.subtype). \(e.detail)"
        case "alarm_suppressed":
            e.detail.hasPrefix("walking: ") ? "Buzz only, you were up and walking (\(e.detail.dropFirst(9)))"
                : "Alarm held (\(e.detail.replacingOccurrences(of: "ecgUnreadable", with: "ECG unreadable, probably movement")))"
        case "alarm_extended": "Alarm kept going (\(e.detail))"
        case "posture": PostureText.event(e)
        case "conversion_cue": "Rate climbing, rhythm tightening: conversion often follows"
        case "surge_rebound": "Rate surge then a sharp drop (logged for tuning)"
        case "vagal_dip":
            String(format: "Vagal dip: %.0f → %.0f bpm (logged only)",
                   SessionLoader.value("from_bpm", in: e.detail) ?? 0, SessionLoader.value("to_bpm", in: e.detail) ?? 0)
        case "vagal_rise":
            String(format: "Vagal rise: HRV %.1f× its last half hour (logged only)", SessionLoader.value("ratio", in: e.detail) ?? 0)
        case "hrv":
            String(format: "HRV: RMSSD %.0f ms over the last minute", SessionLoader.value("rmssd_ms", in: e.detail) ?? 0)
        case "hrv_check":
            e.detail.contains("during_afib=true") ? "HRV check: not measured (possible AFib)"
                : SessionLoader.value("rmssd_ms", in: e.detail).map { String(format: "HRV check: RMSSD %.0f ms", $0) } ?? "HRV check: too few clean beats"
        case "position_ok": "Off the right side and not flat"
        case "posture_calibration": "Positions calibrated"
        case "alarm_dismissed":
            e.detail.contains("by=rolled") ? "Position alarm stopped: you rolled over"
                : e.detail.contains("by=walked") ? "Alarm stopped: you walked \(Int(SessionLoader.value("steps", in: e.detail) ?? 0)) steps"
                : e.detail.contains("by=escape") ? "Alarm stopped without walking (\(Int(SessionLoader.value("steps", in: e.detail) ?? 0)) steps)"
                : "Alarm dismissed"
        case "alarm_volume": "Alarm volume (\(e.detail))"
        case "pause": pauseLabel(e.detail)
        case "missed_beats":
            "Strap skipped beats; ECG shows \(Int(SessionLoader.value("ecg_beats", in: e.detail) ?? 0)) there (not a pause)"
        case "afib_onset": "Possible AFib began"
        case "afib_end": "Back in normal rhythm"
        case "afib_12h": "AFib past 12 hours"
        case "irregular_run": "Irregular run (\(e.detail))"
        case "note": "Note: \(e.detail)"
        case "noise": "Noisy signal (\(e.detail))"
        case "signal_lost": "Signal lost"
        case "signal_restored": "Signal back"
        case "low_rate": "Low heart rate"
        case "strap_connected": "Strap connected"
        case "strap_disconnected": "Strap disconnected"
        case "session_start": e.detail.contains("mode=day") ? "Recording started (awake)" : "Recording started"
        case "mode": e.subtype == "day" ? "Switched to awake: alerts vibrate only" : "Switched to asleep: alarms sound"
        default: e.type.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Possible-AFib stretches in a list of events (one still going runs on).
    static func afibRanges(_ events: [EventRecord]) -> [ClosedRange<Double>] {
        let sorted = events.filter { $0.type == "afib_onset" || $0.type == "afib_end" }.sorted { $0.t < $1.t }
        var out: [ClosedRange<Double>] = []
        var open: Double?
        for e in sorted {
            if e.type == "afib_onset" { open = e.t } else if let s = open { out.append(s...max(s, e.t)); open = nil }
        }
        if let s = open { out.append(s...Double.greatestFiniteMagnitude) }
        return out
    }

    /// How an extra beat counted.
    enum BeatStanding { case confirmed, unconfirmed, notCounted }

    static func standing(_ e: EventRecord) -> BeatStanding {
        if e.detail.contains("confidence=unconfirmed") { return .unconfirmed }
        if e.detail.contains("confidence=confirmed") { return .confirmed }
        // Recorded before beats had a confidence: unreadable ones weren't counted then, and beats
        // without ECG to check counted on their timing.
        if e.detail.contains("check=ecg_unreadable") { return .notCounted }
        if e.detail.contains("check=no_ecg") { return .unconfirmed }
        return .confirmed
    }

    private static func checkSuffix(_ e: EventRecord) -> String {
        let detail = e.detail
        let moving = detail.contains("moving=true")
        switch standing(e) {
        case .notCounted: return ", ECG unreadable: not counted"
        case .unconfirmed:
            if detail.contains("check=no_ecg") { return ", unconfirmed (no ECG)" }
            return moving ? ", unconfirmed (movement)" : ", unconfirmed (ECG unreadable)"
        case .confirmed:
            if detail.contains("shape=between_beats") || detail.contains("strap_missed=true") { return moving ? ", while moving" : "" }
            return ", ECG confirmed" + (moving ? ", while moving" : "")
        }
    }

    private static func pauseLabel(_ detail: String) -> String {
        let s = String(format: "%.1f s", (SessionLoader.value("duration_ms", in: detail) ?? 0) / 1000)
        if detail.contains("check=ecg_confirmed") { return "Pause \(s) (ECG confirmed)" }
        if detail.contains("check=ecg_unreadable") { return "Possible pause \(s) (ECG unreadable: movement)" }
        if detail.contains("check=no_ecg") { return "Pause \(s) (strap only, no ECG to check)" }
        return "Pause \(s)"
    }

    static func color(_ e: EventRecord) -> Color {
        switch e.type {
        case "alarm", "afib_onset", "signal_lost": .red
        case "extra_beat": standing(e) == .notCounted ? .secondary : (e.subtype == "PAC" ? .orange : .purple)
        case "volume_low": .orange
        case "afib_end", "signal_restored": .green
        case "note": .cyan
        case "vagal_dip", "vagal_rise": .blue
        default: .secondary
        }
    }
}

// MARK: - Posture

enum PostureText {
    nonisolated static func name(_ p: Posture) -> String {
        switch p {
        case .upright: "Up"
        case .back: "On your back"
        case .left: "On your left side"
        case .right: "On your right side"
        case .front: "Face down"
        case .side: "On your side"
        }
    }

    nonisolated static func describe(_ r: PostureReading) -> String {
        guard r.posture != .upright else { return "Up" }
        return name(r.posture) + (r.flat == true ? ", flat" : "") + String(format: ", raised %.0f°", r.incline)
    }

    /// "On your right side, flat (raised 12°)" from a posture event.
    nonisolated static func event(_ e: EventRecord) -> String {
        let p = Posture(rawValue: e.subtype).map(name) ?? e.subtype
        let flat = e.detail.contains("flat=true") ? ", flat" : ""
        let incline = SessionLoader.value("incline", in: e.detail).map { String(format: " (raised %.0f°)", $0) } ?? ""
        return p + flat + incline
    }
}

/// Guided bedtime calibration: propped, flat, left side, right side, about 6 s each.
private struct CalibrationSheet: View {
    @Environment(NightSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                if let c = session.calibrator {
                    if let result = c.calibration {
                        done(result)
                    } else if let problem = c.problem {
                        failed(problem)
                    } else if let step = c.step {
                        stepView(step, c)
                    }
                }
            }
            .padding()
            .frame(maxHeight: .infinity, alignment: .top)
            .navigationTitle("Calibrate positions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .sensoryFeedback(.success, trigger: session.calibrator?.step)
        }
        .onAppear { session.startCalibration() }
        .onDisappear { session.endCalibration() }
    }

    private func stepView(_ step: PostureCalibrator.Step, _ c: PostureCalibrator) -> some View {
        let (title, detail) = Self.instructions(step)
        return VStack(spacing: 16) {
            Text("Step \(step.rawValue + 1) of \(PostureCalibrator.Step.allCases.count)").font(.subheadline).foregroundStyle(.secondary)
            Text(title).font(.title.bold()).multilineTextAlignment(.center)
            Text(detail).multilineTextAlignment(.center).foregroundStyle(.secondary)
            ProgressView(value: c.stepProgress).padding(.horizontal, 40)
            if let waiting = c.waitingFor { Text(waiting).foregroundStyle(.orange) }
            Text("Hold the phone where you can see it. Each step takes about 6 seconds once you're still.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    static func instructions(_ step: PostureCalibrator.Step) -> (String, String) {
        switch step {
        case .propped: ("Lie back propped up", "On your back, on your wedge or pillows, the way you sleep.")
        case .flat: ("Now lie flat on your back", "Without the wedge or pillows, as flat as you can.")
        case .left: ("Roll onto your left side", "")
        case .right: ("Roll onto your right side", "")
        }
    }

    private func done(_ c: PostureCalibration) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 60)).foregroundStyle(.green)
            Text("Calibrated").font(.title.bold())
            if let flat = c.flatBelow {
                Text(String(format: "Propped up you're raised %.0f°, flat %.0f°. Lower than %.0f° counts as flat.", c.propped.incline, c.flat.incline, flat))
            } else {
                Text(String(format: "Propped (%.0f°) and flat (%.0f°) look too alike, so there's no lying-flat alarm.", c.propped.incline, c.flat.incline))
                    .foregroundStyle(.orange)
            }
            Text("Asleep, the alarm sounds after \(Int(session.settings.detector.rightSideSeconds))\u{00A0}s on your right side or \(Int(session.settings.detector.flatSeconds / 60))\u{00A0}min flat, and stops once you roll over. Lie back the way you sleep.")
                .foregroundStyle(.secondary)
            Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        }
        .multilineTextAlignment(.center)
    }

    private func failed(_ problem: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 50)).foregroundStyle(.orange)
            Text("Not calibrated").font(.title2.bold())
            Text(problem).multilineTextAlignment(.center)
            Button("Try again") { session.startCalibration() }.buttonStyle(.borderedProminent)
        }
    }
}
