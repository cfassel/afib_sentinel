import Foundation
import Testing
@testable import SentinelCore

/// Early beats the ECG can't check count on their timing alone, as unconfirmed. (The Dec 20, 11:57 beats
/// that prompted it turned out to be a strap-clock shift; see BeatClockEasingTests.)
@Suite("Unconfirmed early beats")
struct UnconfirmedBeatsTests {
    static let noon20 = "2026-12-20_115539"

    @Test("A doubled interval the ECG can't check is logged but not counted")
    func doubledNotCounted() {
        var s = PauseScenario()
        s.regular(120)
        let t = s.trueBeats.last!
        s.noise.append((t - 2)...(t + 4))
        s.regular(40)
        // The strap drops the beat after t: one interval of about twice the usual.
        let dropped = s.trueBeats.firstIndex { $0 > t }!
        s.makeStrap(missing: [dropped])
        let ev = s.replay(config: ExtraBeatECGTests.allDay)
        let doubled = ev.extraBeats.filter { $0.shape == .doubled }
        #expect(!doubled.isEmpty)
        #expect(doubled.allSatisfy { !$0.counted && $0.check == .ecgUnreadable })
        #expect(!DetectorEvent.ectopic(doubled[0]).record.detail.contains("confidence="))
    }

    @Test("A couplet over an unreadable ECG counts even if the beat after lands on schedule")
    func coupletCounts() {
        var s = PauseScenario()
        s.regular(120)
        let last = s.trueBeats.last!
        s.noise.append((last - 2)...(last + 4))
        // Two early beats, then the next beat two usual intervals after the one before them.
        s.trueBeats += [last + 0.45, last + 0.95, last + 2.0]
        s.regular(40)
        s.makeStrap()
        let ev = s.replay(config: ExtraBeatECGTests.allDay)
        let couplet = ev.extraBeats.filter { $0.shape == .couplet }
        #expect(couplet.count == 2)
        #expect(couplet.allSatisfy { $0.confidence == .unconfirmed })
    }
}
