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

private struct MonitorView: View {
    @Environment(NightSession.self) private var session
    @Environment(PolarH10Client.self) private var ble
    @State private var confirmStop = false
    @State private var lookBack = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                statusBar
                modeSwitch
                if let ep = session.snapshot.episode { episodeBanner(ep) }
                warnings
                heartRate
                LiveECGView()
                if !session.isDemo { PWaveRow() }
                if !session.isDemo { HRVCheckRow() }
                counts
                if !session.isDemo { PositionRow() }
                Tachogram(beats: session.recentBeats, extras: session.recentEvents.filter { $0.type == "extra_beat" },
                          afib: EventStyle.afibRanges(session.recentEvents))
                    .frame(height: 150)
                if session.sessionInfo != nil, !session.isDemo {
                    Button { lookBack = true } label: {
                        Label("Scroll back through tonight", systemImage: "clock.arrow.circlepath")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                recentEvents
                Button(role: .destructive) { confirmStop = true } label: {
                    Text("Stop recording").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(.top, 8)
            }
            .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(Color(white: 0.75))
        .confirmationDialog("Stop recording?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop recording", role: .destructive) { session.stop() }
        }
        .sheet(isPresented: $lookBack) {
            if let info = session.sessionInfo { LookBackSheet(info: info) }
        }
        .task {
            // Resumed mid-night after an update never passed the bedtime checks: ask here.
            if session.mode == .night, session.settings.app.walkStepsToStop > 0 { await session.walk.prepareAccess() }
        }
    }

    /// Asleep: alarms sound. Awake: alerts only vibrate. Switching to asleep turns the volume up
    /// now, while the app is in front.
    private var modeSwitch: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Mode", selection: Binding(get: { session.mode }, set: { session.setMode($0) })) {
                Text("Asleep · alarm sound").tag(SessionMode.night)
                Text("Awake · vibrate only").tag(SessionMode.day)
            }
            .pickerStyle(.segmented)
            if session.mode == .day {
                Text("Alerts vibrate at any time of day. Switch to Asleep before bed.").font(.caption)
            }
        }
    }

    private var statusBar: some View {
        TimelineView(.periodic(from: .now, by: 5)) { ctx in
            HStack {
                Image(systemName: ble.link == .connected ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                    .foregroundStyle(linkColor(now: ctx.date))
                Text(linkText(now: ctx.date))
                Spacer()
                if let b = ble.batteryPercent { Text("Strap \(b)%") }
                if let start = session.startedAt { Text(Format.duration(ctx.date.timeIntervalSince(start))) }
            }
            .font(.footnote)
        }
    }

    private func linkText(now: Date) -> String {
        if session.demoRunning { return "Demo" }
        switch ble.link {
        case .connected:
            if let last = session.lastBeatAt, now.timeIntervalSince(last) > 15 {
                return "Connected, no data for \(Int(now.timeIntervalSince(last)))\u{00A0}s. Is another app using the strap?"
            }
            if session.sensorContact == false { return "Poor skin contact" }
            return ble.ecgStreaming ? "Recording R-R + ECG" : "Recording R-R"
        case .reconnecting, .connecting: return "Strap lost, reconnecting…"
        default: return "Strap not connected"
        }
    }

    private func linkColor(now: Date) -> Color {
        if session.demoRunning { return .blue }
        guard ble.link == .connected, let last = session.lastBeatAt, now.timeIntervalSince(last) < 15 else { return .orange }
        return .green
    }

    private func episodeBanner(_ ep: AFibEpisode) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            // Up to the last beat: the same as now while beats arrive, and right in the demo, whose beats run ahead.
            let dur = max(0, (session.snapshot.lastBeat ?? ctx.date.timeIntervalSince1970) - ep.start)
            VStack(alignment: .leading, spacing: 4) {
                Text("Possible AFib for \(Format.duration(dur))").font(.title3.bold()).foregroundStyle(.red)
                // From its first irregular beat; confirmed after it had lasted a while.
                Text("Since \(Format.clock(ep.start))" + (ep.inProgressAtRecordingStart ? " (or earlier)" : "")
                     + " · confirmed \(Format.clock(ep.confirmedAt))")
                if let cue = session.snapshot.conversionCueAt {
                    Label("Since \(Format.clock(cue)) your rate is climbing and the rhythm tightening: conversion often follows. Keep moving.",
                          systemImage: "figure.walk")
                        .foregroundStyle(.green)
                }
                if dur >= 12 * 3600 {
                    Text("Reaches 24 hours at \(Date(timeIntervalSince1970: ep.start + 24 * 3600).formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.red.opacity(0.15)))
        }
    }

    @ViewBuilder private var warnings: some View {
        if session.phoneBatteryWarning {
            Label("Phone battery below 20%. Plug it in.", systemImage: "battery.25").foregroundStyle(.orange)
        }
        if session.snapshot.noisy {
            Label("Noisy signal. Detection paused until it clears. Check the strap.", systemImage: "waveform.path.ecg")
                .foregroundStyle(.orange)
        }
        if session.snapshot.signalLost {
            Label("No data from the strap.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
        if !session.isDemo, session.mode == .night, session.alarms.volume < AlarmController.lowVolume {
            // With the phone locked the alarm can't turn the volume up itself.
            Button {
                session.alarms.raiseVolumeForNight()
            } label: {
                Label("Volume is at \(Int((session.alarms.volume * 100).rounded()))%. Alarms may be too quiet to wake you. Tap to turn it up.",
                      systemImage: "speaker.wave.1.fill")
                    .multilineTextAlignment(.leading)
            }
            .foregroundStyle(.orange)
        }
    }

    private var heartRate: some View {
        VStack(spacing: 0) {
            Text(session.snapshot.heartRateBpm.map { String(format: "%.0f", $0) } ?? session.deviceHeartRate.map(String.init) ?? "--")
                .font(.system(size: 96, weight: .thin, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color(red: 1, green: 0.45, blue: 0.45).opacity(0.85))
            Text("bpm").font(.caption)
        }
    }

    private var counts: some View {
        let s = session.snapshot
        return VStack(spacing: 6) {
            countGrid(s)
            if s.unconfirmedLast60Min > 0 {
                Text("Includes \(s.unconfirmedLast60Min) unconfirmed in the last hour: early by their timing, but the ECG couldn't check them.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    private func countGrid(_ s: DetectorSnapshot) -> some View {
        Grid(horizontalSpacing: 24, verticalSpacing: 6) {
            GridRow {
                Text("")
                Text("5 min").font(.caption)
                Text("60 min").font(.caption)
            }
            GridRow {
                Text("Early beats (PAC)").gridColumnAlignment(.leading)
                Text("\(s.pacsLast5Min)").font(.title2.monospacedDigit())
                Text("\(s.pacsLast60Min)").font(.title2.monospacedDigit())
            }
            GridRow {
                Text("All extra beats").gridColumnAlignment(.leading)
                Text("\(s.extraBeatsLast5Min)").font(.title2.monospacedDigit())
                Text("\(s.extraBeatsLast60Min)").font(.title2.monospacedDigit())
            }
        }
    }

    private var recentEvents: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Recent events").font(.caption)
            ForEach(session.recentEvents.filter { $0.type != "artifact" && $0.type != "hrv" }.prefix(8), id: \.self) { e in
                HStack(alignment: .top) {
                    Text(Format.clock(e.t)).monospacedDigit()
                    Text(EventStyle.label(e)).foregroundStyle(EventStyle.color(e))
                    Spacer()
                }
                .font(.footnote)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

/// How many recent beats showed a P wave, and its size: a bigger P wave makes the check surer, so
/// this is where to see which strap position and electrode wetting work best.
private struct PWaveRow: View {
    @Environment(NightSession.self) private var session
    @Environment(PolarH10Client.self) private var ble
    @State private var showTip = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "waveform.path")
                Text(text)
                Spacer()
                Button { showTip.toggle() } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.plain)
            }
            if showTip {
                Text("AFib Sentinel checks each beat for a P wave: sinus rhythm has one, AFib doesn't, and an AFib episode only ends once they're back. A bigger P wave makes the check surer. Wetting the electrodes, or moving the strap a little higher or lower, can change its size: keep the position where it reads highest.")
                    .font(.caption)
            }
        }
        .font(.footnote)
    }

    private var text: String {
        guard ble.ecgStreaming else { return "P waves: need the ECG (Settings › Recording)" }
        let s = session.snapshot
        guard let uv = s.pWaveMicrovolts else { return "P waves: learning your normal beats" }
        guard let share = s.pWaveShare else { return String(format: "P wave %.0f µV · can't judge now (fast or noisy)", uv) }
        return String(format: "P waves in %.0f%% of beats · %.0f µV", share * 100, uv)
    }
}

/// Two minutes still for a clean HRV reading.
private struct HRVCheckRow: View {
    @Environment(NightSession.self) private var session
    @State private var showing = false

    var body: some View {
        HStack {
            Image(systemName: "heart.text.square")
            Text(summary)
            Spacer()
            Button("HRV check") { session.startHRVCheck(); showing = true }
                .buttonStyle(.bordered)
        }
        .font(.footnote)
        .sheet(isPresented: $showing, onDismiss: { session.endHRVCheck() }) { HRVCheckSheet() }
    }

    private var summary: String {
        guard let r = session.hrvCheck?.reading, let v = r.rmssdMs, !r.duringAFib else { return "HRV: 2 minutes, sitting or lying still" }
        return String(format: "HRV %.0f ms (RMSSD)", v)
    }
}

private struct HRVCheckSheet: View {
    @Environment(NightSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let check = session.hrvCheck {
                    if let r = check.reading { result(r) } else { measuring(since: check.start) }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("HRV check")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    private func measuring(since start: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = max(0, NightSession.hrvCheckSeconds - ctx.date.timeIntervalSince(start))
            VStack(spacing: 16) {
                Text("Sit or lie still and breathe normally").font(.title3.bold()).multilineTextAlignment(.center)
                Text(String(format: "%d:%02d", Int(left) / 60, Int(left) % 60)).font(.system(size: 56, weight: .bold).monospacedDigit())
                ProgressView(value: 1 - left / NightSession.hrvCheckSeconds).padding(.horizontal, 40)
                Text("Extra beats, the beat after each, noise and AFib are left out.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    @ViewBuilder private func result(_ r: HRVReading) -> some View {
        if r.duringAFib {
            Text("Possible AFib during the check: HRV isn't meaningful then (AFib's swings would read as huge HRV).")
                .multilineTextAlignment(.center)
        } else if let rmssd = r.rmssdMs, r.beats >= 60 {
            VStack(spacing: 10) {
                Text(String(format: "%.0f ms", rmssd)).font(.system(size: 56, weight: .bold))
                Text("RMSSD").foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                    GridRow { Text("SDNN"); Text(r.sdnnMs.map { String(format: "%.0f ms", $0) } ?? "–") }
                    GridRow { Text("pNN50"); Text(r.pnn50.map { String(format: "%.0f%%", $0 * 100) } ?? "–") }
                    GridRow { Text("Heart rate"); Text(r.meanBpm.map { String(format: "%.0f bpm", $0) } ?? "–") }
                    GridRow { Text("Beats used"); Text("\(r.beats) (\(r.excluded) left out)") }
                }
                Text("Logged with tonight's recording.").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("Too few clean beats (\(r.beats), \(r.excluded) left out for extra beats or noise). Try again sitting still.")
                .multilineTextAlignment(.center)
        }
        Button("Again") { session.startHRVCheck() }.buttonStyle(.bordered)
    }
}

/// Tonight's posture, and the way into calibrating it.
private struct PositionRow: View {
    @Environment(NightSession.self) private var session
    @Environment(PolarH10Client.self) private var ble
    @State private var calibrating = false

    var body: some View {
        HStack {
            Image(systemName: "bed.double")
            VStack(alignment: .leading, spacing: 2) {
                Text(session.snapshot.posture.map(PostureText.describe) ?? "Position: waiting for the accelerometer")
                Text(status).font(.caption).foregroundStyle(session.settings.app.postureCalibration == nil ? .orange : .secondary)
            }
            Spacer()
            Button("Calibrate") { calibrating = true }
                .buttonStyle(.bordered)
                .disabled(!ble.accStreaming || session.isDemo)
        }
        .font(.footnote)
        .sheet(isPresented: $calibrating) { CalibrationSheet() }
    }

    private var status: String {
        guard let c = session.settings.app.postureCalibration else {
            return ble.accStreaming ? "Not calibrated: no position alarm" : "Accelerometer off (Settings › Recording)"
        }
        if session.snapshot.posture?.calibrated == false, session.snapshot.posture?.posture != .upright {
            return "Strap sits differently from the calibration: calibrate again"
        }
        let when = Date(timeIntervalSince1970: c.t)
        return Date().timeIntervalSince(when) < 12 * 3600 ? "Calibrated tonight" : "Calibrated \(when.formatted(date: .abbreviated, time: .omitted))"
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
