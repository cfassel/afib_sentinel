import SentinelCore
import SwiftUI

/// HRV: the live 60-second reading, and the 2-minute check for a clean one.
struct HRVView: View {
    @Environment(NightSession.self) private var session

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Last 60 seconds")
                        Spacer()
                        Text(live).font(.title2).monospacedDigit()
                    }
                } header: {
                    Text("Live")
                } footer: {
                    Text("RMSSD of the last minute's clean beats: extra beats, the beat after each, noise and possible AFib are left out. It's logged every minute with the recording.")
                }
                Section {
                    check
                } header: {
                    Text("HRV check")
                } footer: {
                    Text("Extra beats, the beat after each, noise and AFib are left out. Each check is logged with the recording.")
                }
            }
            .navigationTitle("HRV")
        }
    }

    private var live: String {
        guard session.isRecording else { return "—" }
        if session.snapshot.episode != nil { return "— (AFib)" }
        return session.snapshot.rmssd60Ms.map { String(format: "%.0f ms", $0) } ?? "—"
    }

    @ViewBuilder private var check: some View {
        if !session.isRecording {
            Text("Start a recording on the Record tab first: the check reads the strap's beats.").foregroundStyle(.secondary)
        } else if session.isDemo {
            Text("Not available in the demo.").foregroundStyle(.secondary)
        } else if let c = session.hrvCheck {
            if let r = c.reading { result(r) } else { measuring(since: c.start) }
        } else {
            Text("Two minutes sitting or lying still, breathing normally, for a clean reading.")
            Button("Start 2-minute check") { session.startHRVCheck() }
        }
    }

    private func measuring(since start: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = max(0, NightSession.hrvCheckSeconds - ctx.date.timeIntervalSince(start))
            VStack(spacing: 14) {
                Text("Sit or lie still and breathe normally").font(.headline).multilineTextAlignment(.center)
                Text(String(format: "%d:%02d", Int(left) / 60, Int(left) % 60)).font(.system(size: 52, weight: .bold).monospacedDigit())
                ProgressView(value: 1 - left / NightSession.hrvCheckSeconds).padding(.horizontal, 30)
                Button("Cancel", role: .cancel) { session.endHRVCheck() }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder private func result(_ r: HRVReading) -> some View {
        if r.duringAFib {
            Text("Possible AFib during the check: HRV isn't meaningful then (AFib's swings would read as huge HRV).")
        } else if let rmssd = r.rmssdMs, r.beats >= 60 {
            VStack(spacing: 8) {
                Text(String(format: "%.0f ms", rmssd)).font(.system(size: 52, weight: .bold))
                Text("RMSSD").foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                    GridRow { Text("SDNN"); Text(r.sdnnMs.map { String(format: "%.0f ms", $0) } ?? "–") }
                    GridRow { Text("pNN50"); Text(r.pnn50.map { String(format: "%.0f%%", $0 * 100) } ?? "–") }
                    GridRow { Text("Heart rate"); Text(r.meanBpm.map { String(format: "%.0f bpm", $0) } ?? "–") }
                    GridRow { Text("Beats used"); Text("\(r.beats) (\(r.excluded) left out)") }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        } else {
            Text("Too few clean beats (\(r.beats), \(r.excluded) left out for extra beats or noise). Try again sitting still.")
        }
        Button("Check again") { session.startHRVCheck() }
        Button("Done") { session.endHRVCheck() }
    }
}
