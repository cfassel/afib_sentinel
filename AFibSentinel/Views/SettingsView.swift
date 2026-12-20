import SentinelCore
import SwiftUI

struct SettingsView: View {
    @Environment(SettingsStore.self) private var store
    @Environment(NightSession.self) private var session
    @State private var confirmReset = false

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Form {
                Section {
                    Toggle("Early warning", isOn: $store.detector.earlyWarningEnabled)
                    Stepper("\(store.detector.earlyWarningCount) PACs", value: $store.detector.earlyWarningCount, in: 2...10)
                    MinutesStepper(title: "within", seconds: $store.detector.earlyWarningWindowSeconds, range: 1...30)
                } header: {
                    Text("Early-warning alarm")
                } footer: {
                    Text("The main alarm: wakes you while still in normal rhythm. Hidden extra beats (probable PVCs) don't count.")
                }

                Section {
                    Toggle("Dense extra beats", isOn: $store.detector.denseBurstEnabled)
                    Stepper("\(store.detector.denseBurstCount) extra beats of any kind", value: $store.detector.denseBurstCount, in: 4...30)
                    MinutesStepper(title: "within", seconds: $store.detector.denseBurstWindowSeconds, range: 1...15)
                } header: {
                    Text("Second early warning")
                }

                Section {
                    Toggle("Burst alarm", isOn: $store.detector.burstEnabled)
                    Stepper("\(store.detector.burstCount) early beats", value: $store.detector.burstCount, in: 2...10)
                    Stepper("within \(Int(store.detector.burstWindowSeconds))\u{00A0}s", value: $store.detector.burstWindowSeconds, in: 15...300, step: 15)
                    Stepper("or irregular run ≥\u{00A0}\(Int(store.detector.irregularRunSeconds))\u{00A0}s", value: $store.detector.irregularRunSeconds, in: 3...30)
                    Toggle("Possible-AFib alarm", isOn: $store.detector.afibOnsetAlarmEnabled)
                } header: {
                    Text("Urgent alarms")
                }

                Section {
                    VStack(alignment: .leading) {
                        Text("Early beat: at least \(Int(store.detector.prematurity * 100))% shorter than baseline")
                        Slider(value: $store.detector.prematurity, in: 0.15...0.30, step: 0.01)
                    }
                    TimeOfDayPicker(title: "Suggest Asleep from", minute: $store.detector.quietWindow.startMinute)
                    TimeOfDayPicker(title: "until", minute: $store.detector.quietWindow.endMinute)
                } header: {
                    Text("Sensitivity and timing")
                } footer: {
                    Text("The Record tab suggests Asleep between these times and Awake outside them. Either way, alarms come at any time of day: Asleep ones sound, Awake ones only vibrate.")
                }

                Section {
                    Stepper("Below \(Int(store.detector.lowRateBpm))\u{00A0}bpm", value: $store.detector.lowRateBpm, in: 40...70)
                    MinutesStepper(title: "for", seconds: $store.detector.lowRateSeconds, range: 1...10)
                    Toggle("Soft chime", isOn: $store.app.chimeOnLowRate)
                } header: {
                    Text("Low-rate pre-alert")
                } footer: {
                    Text("Always logged. The chime is optional.")
                }

                Section {
                    Toggle("Right side", isOn: $store.detector.rightSideAlarmEnabled)
                    Stepper("after \(Int(store.detector.rightSideSeconds))\u{00A0}s", value: $store.detector.rightSideSeconds, in: 5...120, step: 5)
                        .disabled(!store.detector.rightSideAlarmEnabled)
                    Toggle("Lying flat", isOn: $store.detector.flatAlarmEnabled)
                    MinutesStepper(title: "after", seconds: $store.detector.flatSeconds, range: 1...10)
                        .disabled(!store.detector.flatAlarmEnabled)
                } header: {
                    Text("Position alarm (asleep)")
                } footer: {
                    Text(store.app.postureCalibration == nil
                         ? "Needs a calibration first: start the night, then Calibrate positions on the Record tab. It stops by itself once you roll over."
                         : "Calibrated \(Date(timeIntervalSince1970: store.app.postureCalibration!.t).formatted(date: .abbreviated, time: .shortened)). It stops by itself once you roll over. Lying flat means lower than halfway between your calibrated flat and propped angles.")
                }

                Section {
                    Picker("Walk to stop an alarm", selection: $store.app.walkStepsToStop) {
                        Text("Off").tag(0)
                        ForEach([20, 40, 60, 100], id: \.self) { Text("\($0) steps").tag($0) }
                    }
                } header: {
                    Text("Stopping an alarm")
                } footer: {
                    Text("Asleep, a heart alarm has no button: it stops once you've walked this many steps with your phone, so you can't switch it off half asleep. The phone counts steps while locked too. Until you're walking, Apple's backup alarm comes back every \(Int(AlarmController.backupRepeat / 60))\u{00A0}min, and at once if you turn the volume down. If steps aren't counted, a Stop button appears after \(Int(WalkCheck.escapeAfter / 60))\u{00A0}min. Lost-signal alarms and awake alerts stop with a tap. Needs Motion & Fitness access.")
                }

                Section {
                    Toggle("Take over phone volume", isOn: $store.app.overrideVolume)
                    Toggle("Volume to 100% at bedtime", isOn: $store.app.bedtimeVolume)
                        .disabled(!store.app.overrideVolume)
                    Stepper("Full volume after \(Int(store.app.alarmRampSeconds))\u{00A0}s",
                            value: $store.app.alarmRampSeconds, in: 10...120, step: 5)
                    Toggle("Backup system alarm (iOS 26)", isOn: $store.app.useAlarmKit)
                } header: {
                    Text("Alarm sound")
                } footer: {
                    Text("Alarms start soft and rise to full volume, even with Silent, Do Not Disturb or Sleep Focus on. iOS lets AFib Sentinel change the volume only while it's open, so it turns the media volume to 100% when you start the night and puts yours back when you stop. Don't turn it down during the night. If you haven't dismissed an alarm after \(Int(AlarmController.backupDelay))\u{00A0}s (\(Int(AlarmController.quietBackupDelay))\u{00A0}s if the volume was low), or the app stops getting data, Apple's alarm also rings. That one plays at your ringer volume: in iOS Settings › Sounds & Haptics, turn Ringtone and Alerts up and Change with Buttons off.")
                }

                Section {
                    Toggle("Record ECG (130 Hz)", isOn: $store.app.recordECG)
                    Toggle("Record accelerometer", isOn: $store.app.recordACC)
                    Toggle("ECG strip on paper scale", isOn: $store.app.ecgPaperScale)
                } header: {
                    Text("Recording")
                } footer: {
                    Text("ECG is needed to check pauses and extra beats. The accelerometer turns an alarm into one buzz when you're already up and walking (off: every alarm sounds), and drives the position alarm. Paper scale draws the live ECG at 10 mm/mV on a 1 mm grid, so beat sizes compare like a printed ECG; off fits each 5 s to the strip's height.")
                }

                Section {
                    NavigationLink("AFib detection thresholds") { AdvancedSettings() }
                    Button("Restore default thresholds", role: .destructive) { confirmReset = true }
                }
            }
            .navigationTitle("Settings")
            .onChange(of: store.detector) { session.applySettings() }
            .onChange(of: store.app) { session.applySettings() }
            .confirmationDialog("Restore all detection thresholds to their defaults?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Restore defaults", role: .destructive) { store.resetDetector() }
            }
        }
    }
}

private struct AdvancedSettings: View {
    @Environment(SettingsStore.self) private var store

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                Decimal(title: "CV above", value: $store.detector.afibCV, range: 0.05...0.3, step: 0.01)
                Decimal(title: "RMSSD above", value: $store.detector.afibRMSSDFraction, range: 0.05...0.3, step: 0.01,
                        suffix: "of the mean interval", percent: true)
                Decimal(title: "Entropy (COSEn) above", value: $store.detector.afibCOSEnMin, range: -2.0...(-0.5), step: 0.1)
                Stepper("Sustained \(Int(store.detector.afibSustainSeconds))\u{00A0}s", value: $store.detector.afibSustainSeconds, in: 10...180, step: 5)
                Stepper("Back to normal after \(Int(store.detector.conversionHoldSeconds))\u{00A0}s regular", value: $store.detector.conversionHoldSeconds, in: 30...300, step: 10)
                Decimal(title: "…with P waves in", value: $store.detector.conversionPWaveFraction, range: 0.5...0.95, step: 0.05,
                        suffix: "of beats", percent: true)
            } header: {
                Text("Possible AFib (30 s window)")
            } footer: {
                Text("All relative to the heart rate, so fast AFib counts too. Dec 6: sinus had CV 0.02–0.04; AFib had CV 0.21–0.29. On Dec 6–19 AFib's entropy was above −1.3 in almost every 30 s window, sinus −1.7 to −2.5. Back to normal needs the time below with regular beats, no noise, entropy below the line, and P waves in that share of the beats the ECG can judge (sinus 96–100%, AFib 13–15%). Above about 95 bpm the T wave hides the P wave, and the rhythm alone decides.")
            }
            Section("Extra beats") {
                Decimal(title: "Hidden beat from", value: $store.detector.hiddenBeatMinRatio, range: 1.5...2.0, step: 0.05, suffix: "× baseline")
                Decimal(title: "Hidden beat to", value: $store.detector.hiddenBeatMaxRatio, range: 2.0...2.6, step: 0.05, suffix: "× baseline")
                Stepper("Baseline: median of \(store.detector.baselineBeats) beats", value: $store.detector.baselineBeats, in: 10...60, step: 5)
                Stepper("Very early: under \(Int(store.detector.veryEarlyCouplingPercent))% of the interval before",
                        value: $store.detector.veryEarlyCouplingPercent, in: 40...70, step: 5)
                Decimal(title: "…counts", value: $store.detector.veryEarlyWeight, range: 1...3, step: 0.5, suffix: "× towards the alarm")
            }
            Section("Signal") {
                Stepper("No-data alarm asleep after \(Int(store.detector.signalLossSecondsAsleep))\u{00A0}s",
                        value: $store.detector.signalLossSecondsAsleep, in: 30...300, step: 10)
                MinutesStepper(title: "…awake after", seconds: $store.detector.signalLossSeconds, range: 1...10)
                Decimal(title: "Noise if artifacts ≥", value: $store.detector.noiseFraction, range: 0.05...0.3, step: 0.01, percent: true)
            }
        }
        .navigationTitle("Thresholds")
    }
}

private struct MinutesStepper: View {
    let title: String
    @Binding var seconds: Double
    let range: ClosedRange<Int>

    var body: some View {
        Stepper("\(title) \(Int(seconds / 60))\u{00A0}min", value: Binding(get: { Int(seconds / 60) }, set: { seconds = Double($0 * 60) }), in: range)
    }
}

private struct Decimal: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    var suffix = ""
    var percent = false

    var body: some View {
        Stepper(value: $value, in: range, step: step) {
            // Non-breaking spaces keep a number with its unit when the label wraps.
            let number = percent ? String(format: "%.0f%%", value * 100) : value.formatted(.number.precision(.fractionLength(0...2)))
            Text("\(title) \(number)\(suffix.isEmpty ? "" : "\u{00A0}" + suffix)")
        }
    }
}

private struct TimeOfDayPicker: View {
    let title: String
    @Binding var minute: Int

    var body: some View {
        DatePicker(title, selection: Binding(
            get: { Calendar.current.startOfDay(for: .now).addingTimeInterval(Double(minute * 60)) },
            set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); minute = (c.hour ?? 0) * 60 + (c.minute ?? 0) }
        ), displayedComponents: .hourAndMinute)
    }
}
