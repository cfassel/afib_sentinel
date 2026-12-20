import Charts
import SentinelCore
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(NightSession.self) private var session
    @State private var sessions: [SessionInfo] = []
    @State private var importing = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if sessions.isEmpty {
                    ContentUnavailableView("No recordings yet", systemImage: "moon.zzz",
                                           description: Text("Recordings appear here. You can also import an R-R CSV from inner tape."))
                }
                ForEach(sessions) { s in
                    NavigationLink(value: s) { SessionRow(info: s, isLive: s.id == session.sessionInfo?.id) }
                }
                .onDelete { idx in
                    for i in idx where sessions[i].id != session.sessionInfo?.id { SessionStore.delete(sessions[i]) }
                    reload()
                }
            }
            .navigationTitle("History")
            .navigationDestination(for: SessionInfo.self) { SessionDetailView(info: $0) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if busy { ProgressView() } else {
                        Button { importing = true } label: { Label("Import R-R CSV", systemImage: "square.and.arrow.down") }
                    }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.commaSeparatedText, .plainText]) { result in
                guard case .success(let url) = result else { return }
                importFile(url)
            }
            .alert("Import failed", isPresented: .constant(error != nil)) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
            .onAppear(perform: reload)
            .refreshable { reload() }
        }
    }

    private func reload() { sessions = SessionStore.list() }

    private func importFile(_ url: URL) {
        busy = true
        let config = settings.detector
        Task {
            let result = await Task.detached { () -> Result<String, Error> in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return Result { try SessionLoader.importRR(from: url, config: config) }
            }.value
            busy = false
            if case .failure(let e) = result { error = "\(e)" }
            reload()
        }
    }
}

private struct SessionRow: View {
    let info: SessionInfo
    let isLive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: info.mode == .day ? "sun.max.fill" : "moon.fill")
                    .foregroundStyle(info.mode == .day ? .yellow : .indigo)
                    .accessibilityLabel(info.mode == .day ? "Day" : "Night")
                Text(info.start.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                if isLive {
                    Text("recording").font(.caption).foregroundStyle(.green)
                } else if info.end == nil {
                    // The app was killed and the recording was not resumed.
                    Text("interrupted").font(.caption).foregroundStyle(.orange)
                }
                if info.imported { Text("imported").font(.caption).foregroundStyle(.secondary) }
            }
            Text("\(Format.duration(info.duration)) · \(info.pacs) PACs · \(info.hiddenBeats) hidden · \(info.alarms) alarms")
                .font(.subheadline).foregroundStyle(.secondary)
            if info.afibEpisodes > 0 {
                Text("Possible AFib: \(info.afibEpisodes) episode\(info.afibEpisodes == 1 ? "" : "s")" + (info.afibSeconds > 0 ? ", \(Format.duration(info.afibSeconds)) ended" : ""))
                    .font(.subheadline).foregroundStyle(.red)
            }
        }
    }
}

struct SessionDetailView: View {
    let info: SessionInfo
    @State private var data: SessionData?
    @State private var filter = Filter.important
    @State private var hasECG = false

    enum Filter: String, CaseIterable { case important = "Key events", beats = "Extra beats", all = "All" }

    var body: some View {
        List {
            Section {
                if let data {
                    chart(data).frame(height: 220)
                    if data.events.contains(where: { $0.type == "hrv" }) { hrvChart(data).frame(height: 110) }
                    LabeledContent("Beats", value: "\(data.beats)")
                    beatCount("Early beats (PAC)", total: info.pacs, rate: rate(info.pacs), events: data.events, subtype: "PAC")
                    beatCount("Hidden extra beats (probable PVC)", total: info.hiddenBeats, rate: "", events: data.events, subtype: nil)
                    LabeledContent("Alarms", value: "\(info.alarms)")
                    if info.noiseSeconds > 0 { LabeledContent("Noisy signal", value: Format.duration(info.noiseSeconds)) }
                    ForEach(data.episodes) { ep in
                        LabeledContent("Possible AFib", value: ep.ongoing
                            ? "From \(Format.clock(ep.start)), still going when recording stopped (\(Format.duration(ep.end - ep.start))+)"
                            : "\(Format.clock(ep.start))–\(Format.clock(ep.end)), \(Format.duration(ep.end - ep.start))")
                            .foregroundStyle(.red)
                    }
                } else {
                    ProgressView("Loading…")
                }
            }
            if hasECG, let data {
                Section {
                    NavigationLink {
                        ECGBrowserView(info: info, events: data.events, start: (data.first ?? info.start.timeIntervalSince1970) + 9)
                    } label: {
                        Label("Browse ECG", systemImage: "waveform.path.ecg")
                    }
                } footer: {
                    Text("Scroll through the recording's ECG and jump between extra beats and alarms. Tap an event below to open the ECG there.")
                }
            }
            Section {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                ForEach(filtered, id: \.self) { e in
                    if hasECG, let data {
                        NavigationLink {
                            ECGBrowserView(info: info, events: data.events, start: e.t, focus: e)
                        } label: {
                            eventRow(e)
                        }
                    } else {
                        eventRow(e)
                    }
                }
            } header: {
                Text("Events")
            }
            Section("Export") {
                ShareLink(items: SessionStore.files(info)) {
                    Label("Share CSV files (Excel)", systemImage: "square.and.arrow.up")
                }
                Text("rr.csv has every beat; events.csv every flagged beat, alarm, episode and note. ECG is in ecg/ by hour.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(info.start.formatted(date: .abbreviated, time: .omitted))
        .task {
            let folder = SessionStore.folder(info)
            data = await Task.detached { SessionLoader.load(folder: folder) }.value
            let ecgDir = folder.appendingPathComponent("ecg")
            hasECG = ((try? FileManager.default.contentsOfDirectory(atPath: ecgDir.path)) ?? []).contains { $0.hasSuffix(".csv") }
        }
    }

    private func eventRow(_ e: EventRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(Date(timeIntervalSince1970: e.t).formatted(date: .omitted, time: .standard)).monospacedDigit()
                Text(EventStyle.label(e)).foregroundStyle(EventStyle.color(e))
            }
            if e.type.hasPrefix("extra_beat") { Text(e.detail).font(.caption2).foregroundStyle(.secondary) }
        }
        .font(.footnote)
    }

    private var filtered: [EventRecord] {
        guard let events = data?.events else { return [] }
        let list: [EventRecord] = switch filter {
        case .important: events.filter { ["alarm", "afib_onset", "afib_end", "afib_12h", "note", "signal_lost", "signal_restored", "irregular_run", "noise", "pause", "session_start", "session_end", "vagal_dip", "vagal_rise"].contains($0.type) }
        case .beats: events.filter { $0.type == "extra_beat" || $0.type == "extra_beat_ruled_out" }
        case .all: events.filter { $0.type != "artifact" && $0.type != "hrv" }
        }
        return Array(list.prefix(2000))
    }

    /// A count with how many the ECG confirmed and how many count on their timing alone.
    private func beatCount(_ title: String, total: Int, rate: String, events: [EventRecord], subtype: String?) -> some View {
        let beats = events.filter { e in e.type == "extra_beat" && (subtype.map { e.subtype == $0 } ?? (e.subtype != "PAC")) }
        let confirmed = beats.filter { EventStyle.standing($0) == .confirmed }.count
        let unconfirmed = beats.filter { EventStyle.standing($0) == .unconfirmed }.count
        return LabeledContent {
            Text("\(total)" + rate)
        } label: {
            Text(title)
            if confirmed + unconfirmed > 0 {
                Text("\(confirmed) confirmed, \(unconfirmed) unconfirmed")
            }
        }
    }

    private func rate(_ n: Int) -> String {
        let hours = info.duration / 3600
        guard hours > 0.5 else { return "" }
        return String(format: " (%.1f/h)", Double(n) / hours)
    }

    private func chart(_ d: SessionData) -> some View {
        let alarms = d.events.filter { $0.type == "alarm" }
        // Extra beats logged inside a possible-AFib episode turned out to be AFib: not marked.
        let extras = d.events.filter { e in e.type == "extra_beat" && !d.episodes.contains { e.t >= $0.start && e.t <= $0.end } }
        let confirmed = extras.filter { EventStyle.standing($0) == .confirmed }
        let unconfirmed = extras.filter { EventStyle.standing($0) == .unconfirmed }
        let notCounted = extras.filter { EventStyle.standing($0) == .notCounted }
        return Chart {
            ForEach(d.episodes) { ep in
                RectangleMark(xStart: .value("Start", Date(timeIntervalSince1970: ep.start)),
                              xEnd: .value("End", Date(timeIntervalSince1970: ep.end)))
                    .foregroundStyle(.red.opacity(0.18))
            }
            ForEach(d.heartRate) { p in
                LineMark(x: .value("Time", Date(timeIntervalSince1970: p.t)), y: .value("Heart rate", p.bpm))
                    .foregroundStyle(.pink)
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            // Extra beats along the bottom: filled when the ECG confirmed them, hollow when they count on
            // their timing alone, grey when logged but not counted.
            ForEach(confirmed, id: \.self) { e in
                PointMark(x: .value("Time", Date(timeIntervalSince1970: e.t)), y: .value("Heart rate", 40))
                    .symbolSize(12)
                    .foregroundStyle(e.subtype == "PAC" ? .orange : .purple)
            }
            ForEach(unconfirmed, id: \.self) { e in
                PointMark(x: .value("Time", Date(timeIntervalSince1970: e.t)), y: .value("Heart rate", 40))
                    .symbol {
                        Circle().strokeBorder(e.subtype == "PAC" ? Color.orange : Color.purple, lineWidth: 1.2)
                            .frame(width: 6, height: 6)
                    }
            }
            ForEach(notCounted, id: \.self) { e in
                PointMark(x: .value("Time", Date(timeIntervalSince1970: e.t)), y: .value("Heart rate", 40))
                    .symbolSize(8)
                    .foregroundStyle(.gray)
            }
            // Vagal dips (down) and rises (up), logged only.
            ForEach(d.events.filter { $0.type == "vagal_dip" || $0.type == "vagal_rise" }, id: \.self) { e in
                PointMark(x: .value("Time", Date(timeIntervalSince1970: e.t)), y: .value("Heart rate", 48))
                    .symbol {
                        Image(systemName: e.type == "vagal_dip" ? "arrowtriangle.down.fill" : "arrowtriangle.up.fill")
                            .font(.system(size: 7)).foregroundStyle(.blue)
                    }
            }
            ForEach(alarms, id: \.self) { e in
                RuleMark(x: .value("Alarm", Date(timeIntervalSince1970: e.t)))
                    .foregroundStyle(.red)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartYScale(domain: 35...160)
        .chartXScale(domain: timeDomain(d))
        .chartYAxisLabel("bpm")
    }

    private func timeDomain(_ d: SessionData) -> ClosedRange<Date> {
        let a = d.first ?? info.start.timeIntervalSince1970
        return Date(timeIntervalSince1970: a)...Date(timeIntervalSince1970: max(a + 60, d.last ?? a + 60))
    }

    /// Each minute's 60-s RMSSD from clean beats (none during possible AFib or noise), with vagal dips
    /// and rises marked.
    private func hrvChart(_ d: SessionData) -> some View {
        let minutes = d.events.filter { $0.type == "hrv" }
            .compactMap { e in SessionLoader.value("rmssd_ms", in: e.detail).map { (t: e.t, ms: $0) } }
        let top = max(60, min(200, (minutes.map(\.ms).max() ?? 60) * 1.1))
        return Chart {
            ForEach(d.episodes) { ep in
                RectangleMark(xStart: .value("Start", Date(timeIntervalSince1970: ep.start)),
                              xEnd: .value("End", Date(timeIntervalSince1970: ep.end)))
                    .foregroundStyle(.red.opacity(0.18))
            }
            ForEach(minutes, id: \.t) { m in
                PointMark(x: .value("Time", Date(timeIntervalSince1970: m.t)), y: .value("HRV", min(m.ms, top)))
                    .symbolSize(6)
                    .foregroundStyle(.teal)
            }
            ForEach(d.events.filter { $0.type == "vagal_dip" || $0.type == "vagal_rise" }, id: \.self) { e in
                RuleMark(x: .value("Vagal", Date(timeIntervalSince1970: e.t)))
                    .foregroundStyle(.blue.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
        }
        .chartYScale(domain: 0...top)
        .chartXScale(domain: timeDomain(d))
        .chartYAxisLabel("HRV ms")
    }
}
