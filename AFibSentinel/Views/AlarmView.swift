import Charts
import SentinelCore
import SwiftUI

/// Full-screen alarm. No snooze. Asleep, a heart alarm has no button at all: it stops once you've
/// walked the steps with your phone (a button appears only after `WalkCheck.escapeAfter`).
/// Otherwise one deliberate tap.
struct AlarmView: View {
    let alarm: AlarmTrigger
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
            (alarm.kind == .signalLost ? Color.orange : alarm.kind == .position ? Color.indigo : Color.red)
                .opacity(pulse ? 0.95 : 0.7)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.8).repeatForever(), value: pulse)
            // Scrolls only if it doesn't fit (small phones); the why comes last, below the button.
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: walk == nil ? 24 : 16) {
                        Spacer(minLength: 0)
                        Image(systemName: icon)
                            .font(.system(size: walk == nil ? 90 : 60))
                        Text(headline)
                            .font(.system(size: 44, weight: .heavy))
                            .lineLimit(2)
                            .minimumScaleFactor(0.6)
                            .multilineTextAlignment(.center)
                        VStack(spacing: 6) {
                            Text(alarm.kind.title).font(.title2.bold())
                            Text(alarm.reason.unitsKeptTogether).font(.title3).fixedSize(horizontal: false, vertical: true)
                            if let hr = alarm.heartRateBpm { Text(String(format: "Heart rate %.0f", hr)).font(.title3) }
                            Text(Format.clock(alarm.t)).font(.headline).opacity(0.8)
                        }
                        .multilineTextAlignment(.center)
                        Spacer(minLength: 0)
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
                        why
                    }
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(28)
                    .frame(minHeight: geo.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .onAppear { pulse = true }
    }

    /// Why it went off: the rule, and the beats behind it.
    @ViewBuilder private var why: some View {
        if let rule = alarm.rule {
            Text("Rule: \(rule.unitsKeptTogether)").font(.footnote).opacity(0.85).fixedSize(horizontal: false, vertical: true)
        }
        // The extra beats behind a burst, or the irregular intervals behind possible AFib.
        if alarm.kind == .burst || alarm.kind == .afibOnset, alarm.recentRR.count >= 5 {
            AlarmBeatsView(rr: alarm.recentRR, beats: alarm.beats ?? [])
        }
    }

    private var icon: String {
        switch alarm.kind {
        case .signalLost: "antenna.radiowaves.left.and.right.slash"
        case .position: "bed.double.fill"
        default: awake ? "waveform.path.ecg" : "figure.walk"
        }
    }

    private var headline: String {
        switch alarm.kind {
        case .signalLost: "Check the strap"
        case .position: alarm.reason.hasPrefix("Lying flat") ? "Prop yourself up" : "Roll off your right side"
        default: awake ? "Heart alert" : "Get up and walk"
        }
    }

    @ViewBuilder private var button: some View {
        if alarm.kind == .position {
            // It stops by itself once you roll over; this is for a strap that misreads.
            Button("Stop", action: dismiss)
                .font(.title3.bold())
                .buttonStyle(.bordered)
                .tint(.white)
        } else {
            Button(action: dismiss) {
                Text(alarm.kind == .signalLost ? "OK, checking" : awake ? "Got it" : "I'm up")
                    .font(.title.bold())
                    .frame(maxWidth: .infinity, minHeight: 90)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.black)
        }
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
        if awake { return "Felt it? Add a note on the Notes tab." }
        if alarm.kind == .signalLost { return "AFib Sentinel keeps recording once the strap is back." }
        if alarm.kind == .position { return "It stops by itself once you've rolled over. Stop silences it until you next roll onto your right side or lie flat." }
        return "New extra beats keep this alarm going. Once it stops, the next one sounds it again if you're lying down or still, and buzzes once if you're up and walking."
    }
}

/// The last minute of intervals before an alarm, with the beats behind it marked, and those beats listed.
private struct AlarmBeatsView: View {
    let rr: [RRInterval]
    let beats: [AlarmBeat]

    var body: some View {
        VStack(spacing: 4) {
            if rr.count >= 5 {
                Chart {
                    ForEach(rr, id: \.t) { b in
                        LineMark(x: .value("t", b.date), y: .value("ms", b.ms)).foregroundStyle(.white.opacity(0.6))
                    }
                    ForEach(marked(.confirmed), id: \.t) { b in
                        PointMark(x: .value("t", b.date), y: .value("ms", b.ms)).foregroundStyle(.yellow).symbolSize(60)
                    }
                    // Counted on timing alone: a ring.
                    ForEach(marked(.unconfirmed), id: \.t) { b in
                        PointMark(x: .value("t", b.date), y: .value("ms", b.ms))
                            .symbol { Circle().strokeBorder(.yellow, lineWidth: 2).frame(width: 10, height: 10) }
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in AxisValueLabel().foregroundStyle(.white) } }
                .frame(height: 110)
                .padding(.top, 12)
                .padding(.bottom, 8)
            }
            if !beats.isEmpty {
                Text(list).font(.caption.monospacedDigit()).opacity(0.85)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if beats.contains(where: { $0.confidence == .unconfirmed }) {
                    Text("? unconfirmed: early by its timing, but the ECG couldn't check it").font(.caption2).opacity(0.75)
                }
            }
        }
    }

    /// Intervals ending at a beat behind the alarm, confirmed by the ECG (or older beats without a
    /// confidence) or unconfirmed.
    private func marked(_ confidence: BeatConfidence) -> [RRInterval] {
        rr.filter { r in beats.contains { abs($0.t - r.t) < 0.5 && ($0.confidence ?? .confirmed) == confidence } }
    }

    private var list: String {
        beats.suffix(5).map { b in
            let time = Date(timeIntervalSince1970: b.t).formatted(date: .omitted, time: .standard)
            let item = (b.couplingPercent.map { String(format: "%@ %.0f%%", time, $0) } ?? time)
                + (b.confidence == .unconfirmed ? "?" : "")
            // Non-breaking spaces keep a beat's time and percentage on one line; lines break between beats.
            return item.replacingOccurrences(of: " ", with: "\u{00A0}")
        }.joined(separator: " · ")
    }
}

extension String {
    /// For display: a non-breaking space between a number and its unit ("60 s", "12 min"), so a wrapped
    /// line never leaves the unit alone. Logs keep the plain text.
    var unitsKeptTogether: String {
        replacingOccurrences(of: #"(\d) (s|min|h|bpm|ms)\b"#, with: "$1\u{00A0}$2", options: .regularExpression)
    }
}
