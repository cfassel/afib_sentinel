import Observation
import SentinelCore
import SwiftUI

nonisolated struct ECGHourFile: Sendable {
    let url: URL
    let range: ClosedRange<Double>
}

nonisolated struct LoadedECG: Sendable {
    let range: ClosedRange<Double>
    let times: [Double]
    let microvolts: [Int32]
}

/// A night's ECG for browsing: hour files loaded on demand (at most three in memory) and lined up
/// with the strap's beats, so beats and events sit on the right part of the trace.
@Observable
final class ECGBrowserModel {
    let folder: URL
    private(set) var files: [ECGHourFile] = []
    private(set) var beats: [RRInterval] = []
    private(set) var ready = false
    /// Bumped whenever ECG or a shift arrives, so the strip redraws.
    private(set) var version = 0

    @ObservationIgnored private var loaded: [URL: LoadedECG] = [:]
    @ObservationIgnored private var loading: Set<URL> = []
    @ObservationIgnored private var failedLoads: Set<URL> = []
    /// Strap-to-ECG shift per 30 s stretch (the strap reports beats seconds after the ECG shows them).
    @ObservationIgnored private var shifts: [Int: Double] = [:]
    @ObservationIgnored private var failedShifts: Set<Int> = []
    @ObservationIgnored private var computing: Set<Int> = []
    static let stretchSeconds = 30.0

    init(folder: URL) { self.folder = folder }

    /// From the first to the last thing recorded (beats or ECG).
    var span: ClosedRange<Double>? {
        let a = [files.first?.range.lowerBound, beats.first?.t].compactMap { $0 }.min()
        let z = [files.last?.range.upperBound, beats.last?.t].compactMap { $0 }.max()
        guard let a, let z, z > a else { return nil }
        return a...z
    }

    var hasECG: Bool { !files.isEmpty }

    func open() async {
        guard !ready else { return }
        let folder = self.folder
        let found = await Task.detached(priority: .userInitiated) { () -> ([ECGHourFile], [RRInterval]) in
            let dir = folder.appendingPathComponent("ecg")
            let urls = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "csv" }
            let files = urls.compactMap { u in ECGFiles.timeRange(of: u).map { ECGHourFile(url: u, range: $0) } }
                .sorted { $0.range.lowerBound < $1.range.lowerBound }
            let beats = (try? RRImport.read(url: folder.appendingPathComponent("rr.csv"))) ?? []
            return (files, beats)
        }.value
        files = found.0
        beats = found.1
        ready = true
    }

    /// Loads what's needed around `t` (strap clock) and lines that stretch up with the beats.
    func prepare(around t: Double) {
        // The ECG runs up to ~15 s behind the strap's clock.
        ensureLoaded((t - 45)...(t + 30))
        let k = stretch(t)
        for s in [k, k - 1, k + 1] { requestShift(s) }
    }

    /// The shift for the stretch around `t`, or the nearest one found within 10 minutes.
    func shift(near t: Double) -> Double? {
        let k = stretch(t)
        if let s = shifts[k] { return s }
        for d in 1...20 { if let s = shifts[k - d] ?? shifts[k + d] { return s } }
        return nil
    }

    /// ECG samples between `a` and `b` (ECG clock), across hour files if need be.
    func samples(from a: Double, to b: Double) -> (times: [Double], microvolts: [Int32]) {
        var t: [Double] = [], v: [Int32] = []
        for l in loaded.values.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) where l.range.overlaps(a...b) {
            let i = Self.lowerBound(l.times, a), j = Self.lowerBound(l.times, b.nextUp)
            if j > i {
                t += l.times[i..<j]
                v += l.microvolts[i..<j]
            }
        }
        return (t, v)
    }

    func beats(from a: Double, to b: Double) -> ArraySlice<RRInterval> {
        var lo = 0, hi = beats.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if beats[mid].t < a { lo = mid + 1 } else { hi = mid }
        }
        var j = lo
        while j < beats.count, beats[j].t <= b { j += 1 }
        return beats[lo..<j]
    }

    private func stretch(_ t: Double) -> Int { Int((t / Self.stretchSeconds).rounded(.down)) }

    private func ensureLoaded(_ range: ClosedRange<Double>) {
        for f in files where f.range.overlaps(range) && loaded[f.url] == nil && !loading.contains(f.url) && !failedLoads.contains(f.url) {
            loading.insert(f.url)
            let url = f.url
            Task {
                let parsed = await Task.detached(priority: .userInitiated) { () -> LoadedECG? in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    let p = ECGFiles.parse(data)
                    guard let a = p.times.first, let z = p.times.last else { return nil }
                    return LoadedECG(range: a...z, times: p.times, microvolts: p.microvolts)
                }.value
                loading.remove(url)
                if let parsed { loaded[url] = parsed } else { failedLoads.insert(url) }
                // An hour is ~6 MB in memory: keep the three nearest to where the user is.
                if loaded.count > 3 {
                    let mid = (range.lowerBound + range.upperBound) / 2
                    func distance(_ l: LoadedECG) -> Double { l.range.contains(mid) ? 0 : min(abs(l.range.lowerBound - mid), abs(l.range.upperBound - mid)) }
                    for (u, _) in loaded.sorted(by: { distance($0.value) > distance($1.value) }).prefix(loaded.count - 3) { loaded[u] = nil }
                }
                version += 1
            }
        }
    }

    private func requestShift(_ k: Int) {
        guard shifts[k] == nil, !computing.contains(k), !failedShifts.contains(k) else { return }
        let c = (Double(k) + 0.5) * Self.stretchSeconds
        let near = Array(beats(from: c - 20, to: c + 20))
        guard near.count >= 15 else { failedShifts.insert(k); return }
        let ecg = samples(from: c - 36, to: c + 26)
        // Not loaded yet: try again when it is.
        guard ecg.times.count > 130 * 30 else { return }
        computing.insert(k)
        let previous = shifts[k - 1] ?? shifts[k + 1]
        Task {
            let s = await Task.detached(priority: .userInitiated) {
                ECGAlignment.offset(beats: near, ecgTimes: ecg.times, ecgMicrovolts: ecg.microvolts, previous: previous)
            }.value
            computing.remove(k)
            if let s { shifts[k] = s } else { failedShifts.insert(k) }
            version += 1
        }
    }

    private static func lowerBound(_ a: [Double], _ x: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if a[mid] < x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// Scroll through a night's ECG on paper scale (25 mm/s, 10 mm/mV, one 6-second strip) with the
/// R-R intervals around it, and jump between extra beats, alarms and other events. The strip and
/// the R-R chart share one centre line and scroll together: drag the strip for small steps, the
/// chart for big ones, tap the chart to go straight there. The slider crosses the whole night.
struct ECGBrowserView: View {
    let events: [EventRecord]
    private let timeZone: TimeZone
    /// Possible-AFib episodes, shaded on the R-R chart (an unfinished one runs on to the end).
    private let episodes: [ClosedRange<Double>]
    @State private var model: ECGBrowserModel
    @State private var position: Double
    @State private var dragFrom: Double?
    @State private var jump: JumpKind
    @State private var focused: EventRecord?
    /// Seconds across the R-R chart.
    @AppStorage("ecgBrowserChartSpan") private var chartSpan: Double = 300

    enum JumpKind: String, CaseIterable {
        case extraBeats = "Extra beats"
        case alarms = "Alarms"
        case all = "All events"
    }

    private static let stripSeconds = 6.0
    private static let stripHeight = 185.0
    private static let chartHeight = 185.0
    /// Room for the R-R chart's clock labels underneath. Its ms labels sit inside the plot, so
    /// both panels span the same width and their centre lines line up.
    private static let timeLabelHeight = 14.0
    private static let spans: [(seconds: Double, label: String)] = [(60, "1 min"), (300, "5 min"), (1800, "30 min"), (7200, "2 h")]
    /// Heart rates marked on the R-R chart, spaced so their labels don't collide (120 would crowd 100 and 150).
    private static let rateLines: [Double] = [40, 50, 60, 80, 100, 150]

    init(info: SessionInfo, events: [EventRecord], start: Double, focus: EventRecord? = nil) {
        self.events = events
        timeZone = TimeZone(identifier: info.timeZone) ?? .current
        var eps: [ClosedRange<Double>] = []
        var open: Double?
        for e in events {
            if e.type == "afib_onset" { open = e.t }
            if e.type == "afib_end" {
                let s = SessionLoader.value("start", in: e.detail) ?? open ?? e.t
                if e.t > s { eps.append(s...e.t) }
                open = nil
            }
        }
        if let s = open { eps.append(s...Double.greatestFiniteMagnitude) }
        episodes = eps
        _model = State(initialValue: ECGBrowserModel(folder: SessionStore.folder(info)))
        _position = State(initialValue: focus?.t ?? start)
        _focused = State(initialValue: focus)
        let kind: JumpKind = switch focus?.type {
        case "alarm": .alarms
        case "extra_beat", "extra_beat_ruled_out", nil: .extraBeats
        default: .all
        }
        _jump = State(initialValue: kind)
    }

    var body: some View {
        VStack(spacing: 12) {
            if !model.ready {
                ProgressView("Loading ECG…").frame(maxWidth: .infinity, minHeight: Self.stripHeight)
            } else if !model.hasECG {
                ContentUnavailableView("No ECG for this night", systemImage: "waveform.path.ecg",
                                       description: Text("ECG is recorded when Settings › Recording › Record ECG is on."))
            } else {
                header
                strip
                rrChart
                spanPicker
                jumpBar
                scrubber
            }
            Spacer(minLength: 0)
        }
        .padding()
        .navigationTitle("ECG")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await model.open()
            if let span = model.span { position = min(max(position, span.lowerBound), span.upperBound) }
            model.prepare(around: position)
        }
        .onChange(of: position) { model.prepare(around: position) }
        .onChange(of: model.version) { model.prepare(around: position) }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(clock(position)).font(.title2.monospacedDigit().weight(.semibold))
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(heartRate.map { "\($0)" } ?? "–").font(.title2.monospacedDigit().weight(.semibold))
                    Text("bpm").font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(model.shift(near: position) == nil ? "Lining up with beats…" : "25 mm/s · 10 mm/mV")
                Spacer()
                Text("average over the strip")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Heart rate over the 6-second strip, from the mean R-R interval of its beats.
    private var heartRate: Int? {
        let near = model.beats(from: position - Self.stripSeconds / 2, to: position + Self.stripSeconds / 2)
        guard near.count >= 2 else { return nil }
        let meanMs = near.reduce(0) { $0 + $1.ms } / Double(near.count)
        return Int((60_000 / meanMs).rounded())
    }

    /// Dragging moves time by `seconds` per `width` points, so content follows the finger.
    private func scroll(seconds: Double, across width: Double) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { v in
                if dragFrom == nil { dragFrom = position }
                position = clamped((dragFrom ?? position) - Double(v.translation.width) / max(1, width) * seconds)
            }
            .onEnded { _ in dragFrom = nil }
    }

    // MARK: - ECG strip

    private var strip: some View {
        GeometryReader { geo in
            Canvas { gc, size in
                _ = model.version
                drawStrip(gc, size: size)
            }
            .contentShape(Rectangle())
            .gesture(scroll(seconds: Self.stripSeconds, across: geo.size.width))
        }
        .frame(height: Self.stripHeight)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.06)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private let trace = Color(red: 1, green: 0.45, blue: 0.45)

    private func drawStrip(_ gc: GraphicsContext, size: CGSize) {
        let w = size.width, h = size.height
        let mm = w / (Self.stripSeconds * 25)
        let shift = model.shift(near: position)
        let start = position - Self.stripSeconds / 2
        let end = start + Self.stripSeconds
        let baselineY = h * 0.6
        func x(_ t: Double) -> Double { (t - start) / Self.stripSeconds * w }

        // 1 mm and 5 mm grid; vertical lines move with time.
        var minor = Path(), major = Path()
        var k = (start / 0.04).rounded(.up)
        while k * 0.04 <= end {
            let xx = x(k * 0.04)
            let line = [CGPoint(x: xx, y: 0), CGPoint(x: xx, y: h)]
            if Int(k.truncatingRemainder(dividingBy: 5)) == 0 { major.addLines(line) } else { minor.addLines(line) }
            k += 1
        }
        for dir in [-1.0, 1.0] {
            var i = dir < 0 ? 0 : 1
            while true {
                let y = baselineY + dir * Double(i) * mm
                guard y >= 0, y <= h else { break }
                let line = [CGPoint(x: 0, y: y), CGPoint(x: w, y: y)]
                if i % 5 == 0 { major.addLines(line) } else { minor.addLines(line) }
                i += 1
            }
        }
        gc.stroke(minor, with: .color(trace.opacity(0.07)), lineWidth: 0.5)
        gc.stroke(major, with: .color(trace.opacity(0.16)), lineWidth: 0.8)

        // ECG, moved onto the strap's clock so beats and events line up with it.
        let o = shift ?? 0
        let ecg = model.samples(from: start - o - 0.05, to: end - o + 0.05)
        if ecg.times.count > 2 {
            let sorted = ecg.microvolts.sorted()
            let base = Double(sorted[sorted.count / 2])
            let perUV = mm * 10 / 1000
            var path = Path()
            var prev: Double?
            for (t, v) in zip(ecg.times, ecg.microvolts) {
                let p = CGPoint(x: x(t + o), y: min(h, max(0, baselineY - (Double(v) - base) * perUV)))
                if let pt = prev, t - pt < 0.1 { path.addLine(to: p) } else { path.move(to: p) }
                prev = t
            }
            gc.stroke(path, with: .color(trace.opacity(0.95)), style: StrokeStyle(lineWidth: 1.3, lineJoin: .round))
        } else {
            gc.draw(Text("No ECG here").font(.caption).foregroundStyle(.secondary), at: CGPoint(x: w / 2, y: h / 2))
        }

        // The strap's beats, with each R-R interval in ms (only once the two are lined up).
        if shift != nil {
            for b in model.beats(from: start, to: end) {
                let xx = x(b.t)
                var tick = Path()
                tick.addLines([CGPoint(x: xx, y: h - 5), CGPoint(x: xx, y: h)])
                gc.stroke(tick, with: .color(.secondary), lineWidth: 1)
                gc.draw(Text(verbatim: "\(Int(b.ms.rounded()))").font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary),
                        at: CGPoint(x: xx, y: h - 6), anchor: .bottom)
            }
        }

        // Events.
        for e in events where e.t >= start && e.t <= end {
            guard let m = Self.marker(e) else { continue }
            let xx = x(e.t)
            let isFocused = focused.map { $0.t == e.t && $0.type == e.type } ?? false
            var line = Path()
            line.addLines([CGPoint(x: xx, y: 0), CGPoint(x: xx, y: h * 0.22)])
            gc.stroke(line, with: .color(m.color.opacity(isFocused ? 1 : 0.7)), lineWidth: isFocused ? 2.5 : 1.2)
            gc.draw(Text(m.text).font(.system(size: 10, weight: isFocused ? .bold : .regular)).foregroundStyle(m.color),
                    at: CGPoint(x: xx + 3, y: 2), anchor: .topLeading)
        }

        // The shared centre line: the same moment as on the R-R chart below.
        var center = Path()
        center.addLines([CGPoint(x: w / 2, y: 0), CGPoint(x: w / 2, y: h)])
        gc.stroke(center, with: .color(.white.opacity(0.22)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
    }

    // MARK: - R-R chart

    private var rrChart: some View {
        GeometryReader { geo in
            let width = geo.size.width
            Canvas { gc, size in drawChart(gc, size: size) }
                .contentShape(Rectangle())
                .gesture(scroll(seconds: chartSpan, across: width))
                .onTapGesture { p in
                    focused = nil
                    position = clamped(position - chartSpan / 2 + p.x / max(1, width) * chartSpan)
                }
        }
        .frame(height: Self.chartHeight)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.06)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func drawChart(_ gc: GraphicsContext, size: CGSize) {
        let top = 8.0
        let plotLeft = 0.0
        let plotW = size.width
        let plotBottom = size.height - Self.timeLabelHeight
        let plotH = plotBottom - top
        let left = position - chartSpan / 2
        let right = left + chartSpan
        let lo = Tachogram.range.lowerBound, hi = Tachogram.range.upperBound
        func x(_ t: Double) -> Double { plotLeft + (t - left) / chartSpan * plotW }
        func y(_ ms: Double) -> Double { top + (1 - (min(max(ms, lo), hi) - lo) / (hi - lo)) * plotH }
        let labelColor = Color.secondary

        // Possible AFib.
        for ep in episodes where ep.overlaps(left...right) {
            let a = x(max(ep.lowerBound, left)), b = x(min(ep.upperBound, right))
            gc.fill(Path(CGRect(x: a, y: top, width: max(1, b - a), height: plotH)), with: .color(.red.opacity(0.13)))
        }

        // Scale labels, drawn last so dense dots don't hide them.
        var scaleLabels: [(text: String, at: CGPoint, anchor: UnitPoint)] = []

        // ms grid, labelled just above each line at the left edge.
        var grid = Path()
        for v in [500.0, 1000.0, 1500.0] {
            grid.addLines([CGPoint(x: plotLeft, y: y(v)), CGPoint(x: size.width, y: y(v))])
            scaleLabels.append(("\(Int(v))", CGPoint(x: 5, y: y(v) - 1), .bottomLeading))
        }
        // The same scale as heart rate (60000 / ms), labelled at the right edge. 40 and 60 bpm fall on
        // the 1500 and 1000 ms lines; the other rates get a dashed line of their own.
        var rateGrid = Path()
        for bpm in Self.rateLines {
            let ms = 60_000 / bpm
            if ![1500.0, 1000.0].contains(ms) {
                rateGrid.addLines([CGPoint(x: plotLeft, y: y(ms)), CGPoint(x: size.width, y: y(ms))])
            }
            scaleLabels.append(("\(Int(bpm)) bpm", CGPoint(x: size.width - 5, y: y(ms) - 1), .bottomTrailing))
        }
        gc.stroke(rateGrid, with: .color(.gray.opacity(0.25)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
        // Clock grid, at round times that suit the span.
        let step: Double = switch chartSpan {
        case ..<120: 10
        case ..<600: 60
        case ..<3600: 300
        default: 1800
        }
        var k = (left / step).rounded(.up)
        while k * step <= right {
            let t = k * step, xx = x(t)
            grid.addLines([CGPoint(x: xx, y: top), CGPoint(x: xx, y: plotBottom)])
            gc.draw(Text(clock(t, seconds: step < 60)).font(.system(size: 9).monospacedDigit()).foregroundStyle(labelColor),
                    at: CGPoint(x: xx, y: plotBottom + 1), anchor: .top)
            k += 1
        }
        gc.stroke(grid, with: .color(.gray.opacity(0.25)), lineWidth: 0.5)

        // The part shown in the ECG strip above, and the shared centre line.
        let stripA = position - Self.stripSeconds / 2, stripB = position + Self.stripSeconds / 2
        let bandA = x(stripA), bandB = x(stripB)
        gc.fill(Path(CGRect(x: bandA, y: top, width: max(2, bandB - bandA), height: plotH)), with: .color(.white.opacity(0.10)))
        var center = Path()
        center.addLines([CGPoint(x: x(position), y: 0), CGPoint(x: x(position), y: plotBottom)])
        gc.stroke(center, with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

        // What ‹ and › jump between, as ticks along the top.
        for e in jumpable where e.t >= left && e.t <= right {
            guard let m = Self.marker(e) else { continue }
            var tick = Path()
            tick.addLines([CGPoint(x: x(e.t), y: 0), CGPoint(x: x(e.t), y: top + 2)])
            gc.stroke(tick, with: .color(m.color), lineWidth: 1.5)
        }

        // One dot per beat; brighter in the strip's band. Off-scale intervals sit on the edge.
        let r: Double = chartSpan <= 300 ? 1.7 : chartSpan <= 1800 ? 1.2 : 0.9
        var normal = Path(), inStrip = Path(), outside = Path()
        for b in model.beats(from: left, to: right) {
            let c = CGPoint(x: x(b.t), y: y(b.ms))
            if b.ms < lo || b.ms > hi {
                outside.addEllipse(in: CGRect(x: c.x - 2.2, y: c.y - 2.2, width: 4.4, height: 4.4))
            } else if b.t >= stripA, b.t <= stripB {
                inStrip.addEllipse(in: CGRect(x: c.x - r - 0.6, y: c.y - r - 0.6, width: 2 * r + 1.2, height: 2 * r + 1.2))
            } else {
                normal.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            }
        }
        gc.fill(normal, with: .color(trace.opacity(0.8)))
        gc.fill(outside, with: .color(.orange))
        gc.fill(inStrip, with: .color(.white))

        // Extra beats: a filled mark when the ECG confirmed them, a ring when they count on their timing
        // alone (unconfirmed). Ones logged but not counted get none.
        for e in events where e.type == "extra_beat" && e.t >= left && e.t <= right && !episodes.contains(where: { $0.contains(e.t) }) {
            let standing = EventStyle.standing(e)
            guard standing != .notCounted, let b = model.beats(from: e.t - 0.05, to: e.t + 2).first else { continue }
            let c = CGPoint(x: x(b.t), y: y(b.ms)), ring = r + 2.4
            let mark = Path(ellipseIn: CGRect(x: c.x - ring, y: c.y - ring, width: 2 * ring, height: 2 * ring))
            let color: Color = e.subtype == "PAC" ? .orange : .purple
            if standing == .confirmed { gc.fill(mark, with: .color(color)) } else { gc.stroke(mark, with: .color(color), lineWidth: 1.5) }
        }

        for l in scaleLabels {
            let text = gc.resolve(Text(verbatim: l.text).font(.system(size: 9).monospacedDigit()).foregroundStyle(labelColor))
            let s = text.measure(in: size)
            let box = CGRect(x: l.at.x - l.anchor.x * s.width, y: l.at.y - l.anchor.y * s.height, width: s.width, height: s.height)
            gc.fill(Path(roundedRect: box.insetBy(dx: -2, dy: 0), cornerRadius: 2), with: .color(Color(white: 0.06).opacity(0.8)))
            gc.draw(text, at: l.at, anchor: l.anchor)
        }
    }

    private var spanPicker: some View {
        HStack {
            Text("R-R intervals (ms)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Picker("R-R chart width", selection: $chartSpan) {
                ForEach(Self.spans, id: \.seconds) { Text($0.label).tag($0.seconds) }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(maxWidth: 230)
        }
    }

    // MARK: - Jumping between events

    private var jumpable: [EventRecord] {
        events.filter { e in
            switch jump {
            case .extraBeats: e.type == "extra_beat" || e.type == "extra_beat_ruled_out"
            case .alarms: e.type == "alarm"
            case .all: Self.marker(e) != nil
            }
        }
    }

    private var jumpBar: some View {
        let list = jumpable
        let previous = list.last { $0.t < position - 0.3 }
        let next = list.first { $0.t > position + 0.3 }
        let current = focused.flatMap { f in list.firstIndex { $0.t == f.t && $0.type == f.type } }
        return VStack(spacing: 8) {
            Picker("Jump to", selection: $jump) {
                ForEach(JumpKind.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            HStack {
                Button { go(to: previous) } label: {
                    Image(systemName: "chevron.left").font(.title3).frame(width: 44, height: 44)
                }
                .disabled(previous == nil)
                VStack(spacing: 2) {
                    if let f = focused {
                        Text(EventStyle.label(f)).font(.subheadline).foregroundStyle(EventStyle.color(f))
                            .lineLimit(2).multilineTextAlignment(.center)
                        Text(clock(f.t) + (current.map { " · \($0 + 1) of \(list.count)" } ?? "") + Self.intervals(f))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text(list.isEmpty ? "None tonight" : "\(list.count) \(jump.rawValue.lowercased())")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("Tap ‹ or › to jump").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                Button { go(to: next) } label: {
                    Image(systemName: "chevron.right").font(.title3).frame(width: 44, height: 44)
                }
                .disabled(next == nil)
            }
        }
        .onChange(of: jump) { focused = nil }
    }

    private func go(to e: EventRecord?) {
        guard let e else { return }
        focused = e
        position = e.t
    }

    private var scrubber: some View {
        Group {
            if let span = model.span {
                VStack(spacing: 2) {
                    Slider(value: Binding(get: { position }, set: { position = $0; focused = nil }), in: span)
                    HStack {
                        Text(clock(span.lowerBound, seconds: false))
                        Spacer()
                        Text(clock(span.upperBound, seconds: false))
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Helpers

    private func clamped(_ t: Double) -> Double {
        guard let span = model.span else { return t }
        return min(max(t, span.lowerBound), span.upperBound)
    }

    private func clock(_ t: Double, seconds: Bool = true) -> String {
        let f = DateFormatter()
        f.timeZone = timeZone
        f.dateFormat = seconds ? "HH:mm:ss" : "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    /// " · rr 496 · prev 1095 · next 656" for extra beats.
    private static func intervals(_ e: EventRecord) -> String {
        guard e.type.hasPrefix("extra_beat"), let rr = SessionLoader.value("rr", in: e.detail) else { return "" }
        var s = " · rr \(Int(rr))"
        if let p = SessionLoader.value("prev", in: e.detail) { s += " · prev \(Int(p))" }
        if let n = SessionLoader.value("next", in: e.detail) { s += " · next \(Int(n))" }
        return s
    }

    /// Short label and colour drawn above the trace, or nil for events not shown there.
    static func marker(_ e: EventRecord) -> (text: String, color: Color)? {
        switch e.type {
        case "extra_beat":
            switch EventStyle.standing(e) {
            case .notCounted: return ("unreadable", .gray)
            case .unconfirmed: return e.subtype == "PAC" ? ("PAC?", .orange) : ("hidden?", .purple)
            case .confirmed: break
            }
            if e.detail.contains("shape=early_then_normal") { return ("odd beat", .orange) }
            if e.detail.contains("shape=between_beats") { return ("missed by strap", .purple) }
            return e.subtype == "PAC" ? ("PAC", .orange) : ("hidden", .purple)
        case "extra_beat_ruled_out": return ("glitch", .gray)
        case "alarm": return ("alarm", .red)
        case "pause": return ("pause", .yellow)
        case "missed_beats": return ("skipped", .gray)
        case "note": return ("note", .cyan)
        case "afib_onset": return ("AFib", .red)
        case "afib_end": return ("normal", .green)
        case "irregular_run": return ("irregular", .orange)
        case "signal_lost": return ("signal lost", .red)
        case "vagal_dip": return ("vagal dip", .blue)
        case "vagal_rise": return ("vagal rise", .blue)
        case "noise": return ("noise", .gray)
        default: return nil
        }
    }
}
