import SwiftUI

/// The last few seconds of ECG for the night screen.
/// Deliberately not observed: the strip redraws on its own display clock, and the strap delivers
/// samples in bursts (~73 samples about twice a second), which would otherwise make the trace jump.
final class LiveECG {
    /// Seconds kept (a little more than the strip shows).
    static let keep: TimeInterval = 10

    private(set) var times: [Double] = []
    private(set) var microvolts: [Int32] = []
    /// How far behind "now" to draw, so the right edge always has data even just before a burst.
    private(set) var displayDelay: Double = 1.0
    /// When fitting the trace to the strip: smoothed µV from the baseline to the strip's edge.
    var fittedScale: Double = 1200
    private var staleness: [(at: Double, value: Double)] = []

    func append(times t: [Double], microvolts uv: [Int32], receivedAt: Double) {
        guard !t.isEmpty, t.count == uv.count else { return }
        // Just before this burst arrived, the newest sample on hand was this old.
        if let previous = times.last {
            staleness.append((receivedAt, receivedAt - previous))
            staleness.removeAll { receivedAt - $0.at > 10 }
            let worst = staleness.map(\.value).max() ?? 1
            displayDelay = min(3, max(0.25, worst + 0.1))
        }
        times += t
        microvolts += uv
        let cutoff = receivedAt - Self.keep
        if let i = times.firstIndex(where: { $0 >= cutoff }), i > 0 {
            times.removeFirst(i)
            microvolts.removeFirst(i)
        }
    }

    func reset() {
        times = []
        microvolts = []
        staleness = []
        displayDelay = 1.0
        fittedScale = 1200
    }

    /// Index of the first sample at or after `t`.
    func firstIndex(atOrAfter t: Double) -> Int {
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// Scrolling ECG strip, 5 seconds wide. On paper scale (the default) it's drawn like a printed ECG:
/// 25 mm/s and 10 mm/mV with a 1 mm grid, so beat-to-beat size differences show. Otherwise the height
/// eases toward the largest swing on screen. Either way the samples are the strap's raw values.
struct LiveECGView: View {
    @Environment(NightSession.self) private var session
    @Environment(PolarH10Client.self) private var ble
    @Environment(SettingsStore.self) private var settings

    private let span: TimeInterval = 5
    private let trace = Color(red: 1, green: 0.45, blue: 0.45)
    /// Paper speed and gain, as on a standard ECG (and the Apple Watch ECG PDF).
    private static let mmPerSecond = 25.0
    private static let mmPerMillivolt = 10.0
    /// Baseline height from the top: R waves point up on the H10.
    private static let baselineFraction = 0.62

    /// Height of the strip.
    var height: CGFloat = 130
    /// Inside the Record screen's rhythm card: the label sits on the strip and the card is its background.
    var inCard = false

    private var paper: Bool { settings.app.ecgPaperScale }

    private var scale: String {
        (session.isDemo ? "synthetic" : "130 Hz") + (paper ? " · 25 mm/s · 10 mm/mV" : " · fitted")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !inCard {
                HStack {
                    Text("ECG").font(.caption)
                    Spacer()
                    Text(scale).font(.caption2).foregroundStyle(.secondary)
                }
            }
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                let ecg = session.liveECG
                let right = ctx.date.timeIntervalSince1970 - ecg.displayDelay
                let hasData = (ecg.times.last ?? 0) > right - span
                Canvas { gc, size in
                    drawGrid(gc, size: size, right: right)
                    if hasData { drawTrace(gc, size: size, ecg: ecg, right: right) }
                }
                .overlay {
                    if !hasData {
                        Text(placeholder).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if inCard {
                    Text("ECG · " + scale).font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 8)
                }
            }
            .frame(height: height)
            .background { if !inCard { RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.06)) } }
            .clipShape(RoundedRectangle(cornerRadius: inCard ? 0 : 10))
        }
    }

    private var placeholder: String {
        if !session.isDemo && !settings.app.recordECG { return "ECG is off (Settings › Recording)" }
        if !session.isDemo && ble.link != .connected { return "Waiting for the strap…" }
        return "Waiting for ECG…"
    }

    /// Points per millimetre of "paper": the strip's width is `span` seconds at 25 mm/s.
    private func pointsPerMM(_ size: CGSize) -> Double { size.width / (span * Self.mmPerSecond) }

    /// Paper scale: 1 mm and 5 mm grid; vertical lines scroll with the trace, horizontal ones sit on the
    /// baseline. Fitted: 1-second lines only (the height has no fixed millivolt size).
    private func drawGrid(_ gc: GraphicsContext, size: CGSize, right: Double) {
        let mm = pointsPerMM(size)
        let left = right - span
        guard paper else {
            // Fitted: faint 1-second lines only.
            var path = Path()
            var s = left.rounded(.up)
            while s <= right {
                let x = (s - left) / span * size.width
                path.addLines([CGPoint(x: x, y: 0), CGPoint(x: x, y: size.height)])
                s += 1
            }
            gc.stroke(path, with: .color(.white.opacity(0.08)), lineWidth: 1)
            return
        }
        let mmSeconds = 1 / Self.mmPerSecond
        var minor = Path(), major = Path()
        var k = (left / mmSeconds).rounded(.up)
        while k * mmSeconds <= right {
            let x = (k * mmSeconds - left) / span * size.width
            let isMajor = Int(k.truncatingRemainder(dividingBy: 5)) == 0
            let line = [CGPoint(x: x, y: 0), CGPoint(x: x, y: size.height)]
            if isMajor { major.addLines(line) } else { minor.addLines(line) }
            k += 1
        }
        let baseline = size.height * Self.baselineFraction
        for dir in [-1.0, 1.0] {
            var i = dir < 0 ? 0 : 1
            while true {
                let y = baseline + dir * Double(i) * mm
                guard y >= 0, y <= size.height else { break }
                let line = [CGPoint(x: 0, y: y), CGPoint(x: size.width, y: y)]
                if i % 5 == 0 { major.addLines(line) } else { minor.addLines(line) }
                i += 1
            }
        }
        gc.stroke(minor, with: .color(trace.opacity(0.07)), lineWidth: 0.5)
        gc.stroke(major, with: .color(trace.opacity(0.16)), lineWidth: 0.8)
    }

    private func drawTrace(_ gc: GraphicsContext, size: CGSize, ecg: LiveECG, right: Double) {
        let left = right - span
        let start = max(0, ecg.firstIndex(atOrAfter: left) - 1)
        let end = min(ecg.times.count, ecg.firstIndex(atOrAfter: right) + 1)
        guard end - start > 2 else { return }

        // Baseline = median of the visible samples (an offset only: the shape and size are untouched).
        var sample: [Int32] = []
        sample.reserveCapacity((end - start) / 3 + 1)
        for i in stride(from: start, to: end, by: 3) { sample.append(ecg.microvolts[i]) }
        sample.sort()
        let baseline = Double(sample[sample.count / 2])

        let mid = size.height * Self.baselineFraction
        let perUV: Double
        if paper {
            perUV = pointsPerMM(size) * Self.mmPerMillivolt / 1000
        } else {
            var swing = 400.0
            for i in start..<end { swing = max(swing, abs(Double(ecg.microvolts[i]) - baseline)) }
            ecg.fittedScale += (swing * 1.15 - ecg.fittedScale) * 0.08
            perUV = (size.height * 0.5) / ecg.fittedScale
        }
        var path = Path()
        var previousT: Double?
        for i in start..<end {
            let t = ecg.times[i]
            let x = (t - left) / span * size.width
            let y = mid - (Double(ecg.microvolts[i]) - baseline) * perUV
            let p = CGPoint(x: x, y: min(size.height, max(0, y)))
            // A gap in the data breaks the line instead of drawing a straight jump across it.
            if let prev = previousT, t - prev < 0.1 { path.addLine(to: p) } else { path.move(to: p) }
            previousT = t
        }
        gc.stroke(path, with: .color(trace.opacity(0.9)), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
    }
}
