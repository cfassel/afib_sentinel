import SentinelCore
import SwiftUI

/// Full-screen alarm. No snooze. Asleep, a heart alarm has no button at all: it stops once you've
/// walked the steps with your phone (a button appears only after `WalkCheck.escapeAfter`).
/// Otherwise one deliberate tap.
struct AlarmView: View {
    let alarm: AlarmTrigger
    var cooldownMinutes = 10
    /// Awake (vibrate-only) alert: says what happened rather than "Get up and walk".
    var awake = false
    /// Steps toward stopping the alarm; nil when the button stops it.
    var walk: WalkProgress?
    /// Why the button is here although walking was asked for.
    var walkUnavailable: String?
    let dismiss: () -> Void
    @State private var pulse = false

    var body: some View {
        ZStack {
            (alarm.kind == .signalLost ? Color.orange : Color.red)
                .opacity(pulse ? 0.95 : 0.7)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.8).repeatForever(), value: pulse)
            VStack(spacing: walk == nil ? 24 : 16) {
                Spacer()
                Image(systemName: alarm.kind == .signalLost ? "antenna.radiowaves.left.and.right.slash" : awake ? "waveform.path.ecg" : "figure.walk")
                    .font(.system(size: walk == nil ? 90 : 60))
                Text(alarm.kind == .signalLost ? "Check the strap" : awake ? "Heart alert" : "Get up and walk")
                    .font(.system(size: 44, weight: .heavy))
                    .multilineTextAlignment(.center)
                VStack(spacing: 6) {
                    Text(alarm.kind.title).font(.title2.bold())
                    Text(alarm.reason).font(.title3).fixedSize(horizontal: false, vertical: true)
                    if let hr = alarm.heartRateBpm { Text(String(format: "Heart rate %.0f", hr)).font(.title3) }
                    Text(Format.clock(alarm.t)).font(.headline).opacity(0.8)
                }
                .multilineTextAlignment(.center)
                Spacer()
                if let walk {
                    walkPanel(walk)
                } else {
                    button
                    if let walkUnavailable {
                        Text("\(walkUnavailable) The alarm stops with a tap instead of walking.")
                            .font(.footnote.bold())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(footer).font(.footnote).opacity(0.8).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(28)
        }
        .onAppear { pulse = true }
    }

    private var button: some View {
        Button(action: dismiss) {
            Text(alarm.kind == .signalLost ? "OK, checking" : awake ? "Got it" : "I'm up")
                .font(.title.bold())
                .frame(maxWidth: .infinity, minHeight: 90)
        }
        .buttonStyle(.borderedProminent)
        .tint(.white)
        .foregroundStyle(.black)
    }

    private func walkPanel(_ w: WalkProgress) -> some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().stroke(.white.opacity(0.25), lineWidth: 14)
                Circle()
                    .trim(from: 0, to: min(1, Double(w.steps) / Double(max(1, w.goal))))
                    .stroke(.white, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.6), value: w.steps)
                VStack(spacing: 0) {
                    Text("\(w.steps)").font(.system(size: 60, weight: .heavy).monospacedDigit())
                    Text("of \(w.goal) steps").font(.headline)
                }
            }
            .frame(width: 160, height: 160)
            Text("Take your phone and walk. The alarm stops at \(w.goal) steps.")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let waited = ctx.date.timeIntervalSince(w.since)
                if waited >= WalkCheck.escapeAfter {
                    Button("Steps not counting? Stop the alarm", action: dismiss)
                        .buttonStyle(.bordered)
                        .tint(.white)
                } else if w.steps == 0, waited > 10 {
                    Text("Steps show up a few seconds after you start walking.").font(.subheadline)
                }
            }
            .frame(minHeight: 36)
        }
    }

    private var footer: String {
        if awake { return "Alerts pause for \(cooldownMinutes) min after you dismiss. A worse alert still gets through. Felt it? Add a note on the Notes tab." }
        if walk != nil { return "Alarms then pause for \(cooldownMinutes) min. A worse alarm still gets through." }
        return "Alarms pause for \(cooldownMinutes) min after you dismiss. A worse alarm still gets through."
    }
}
