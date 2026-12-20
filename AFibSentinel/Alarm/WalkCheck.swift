import CoreMotion
import Foundation
import Observation

/// Steps toward stopping the alarm, for the alarm screen.
struct WalkProgress: Equatable {
    var steps: Int
    var goal: Int
    var since: Date
}

/// Proof that you're up: asleep, a heart alarm stops only once you've walked `goal` steps with the
/// phone. Steps come from the phone's motion coprocessor (CMPedometer, which reads the
/// accelerometer and tells walking from shaking or rolling over), and are counted while the phone
/// is locked too, because the sounding alarm keeps the app running. Without step counting (no
/// Motion & Fitness access, no motion chip, an error) the alarm falls back to its button.
@Observable
final class WalkCheck {
    enum State: Equatable {
        case idle
        case counting
        /// Why the button stops the alarm instead.
        case unavailable(String)
    }

    enum Access: Equatable { case ready, notAsked, denied, unsupported }

    private(set) var state: State = .idle
    private(set) var steps = 0
    private(set) var goal = 0
    private(set) var startedAt: Date?
    private(set) var access: Access = WalkCheck.currentAccess()

    /// Called once, when `goal` is reached.
    @ObservationIgnored var onGoal: (() -> Void)?
    /// Called once, when you're clearly up (`upSteps` counted).
    @ObservationIgnored var onUp: (() -> Void)?
    /// Called if counting fails partway (the button takes over).
    @ObservationIgnored var onFail: (() -> Void)?

    /// If steps still haven't reached the goal after this long, the alarm screen offers a button,
    /// so a phone that can't count (or someone who can't walk) isn't stuck with the alarm.
    static var escapeAfter: TimeInterval {
        #if DEBUG
        // Simulator testing: `-walkEscapeAfter 15`.
        let v = UserDefaults.standard.double(forKey: "walkEscapeAfter")
        if v > 0 { return v }
        #endif
        return 180
    }

    @ObservationIgnored private let pedometer = CMPedometer()
    @ObservationIgnored private var fakeTimer: Timer?
    @ObservationIgnored private var fakeSteps = 0.0
    @ObservationIgnored private var saidUp = false
    /// Only stop what was started: stopping an unused CMPedometer brings up the permission prompt.
    @ObservationIgnored private var updating = false

    /// A few steps can come from shuffling about; this many means you're on your feet.
    private var upSteps: Int { min(10, max(1, goal / 2)) }

    static func currentAccess() -> Access {
        guard CMPedometer.isStepCountingAvailable() else { return .unsupported }
        switch CMPedometer.authorizationStatus() {
        case .authorized: return .ready
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    func refreshAccess() { access = Self.currentAccess() }

    /// Asks for Motion & Fitness access if it hasn't been asked yet. Call with the app in front.
    func prepareAccess() async {
        refreshAccess()
        guard access == .notAsked else { return }
        let now = Date()
        let p = pedometer
        // Any query brings up the permission prompt; the answer comes back with the result.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            p.queryPedometerData(from: now.addingTimeInterval(-60), to: now) { @Sendable _, _ in c.resume() }
        }
        refreshAccess()
    }

    /// Starts counting from now. An alarm escalating while you're already walking keeps the count.
    func start(goal: Int) {
        guard state != .counting else { return }
        self.goal = goal
        steps = 0
        saidUp = false
        let now = Date()
        startedAt = now
        #if DEBUG
        // Simulator testing: `-fakeSteps` walks at 1.5 steps/s after a 6 s lie-in
        // (`-fakeStepsDelay 999` never gets up).
        if ProcessInfo.processInfo.arguments.contains("-fakeSteps") { startFake(); return }
        #endif
        refreshAccess()
        switch access {
        case .ready: break
        case .unsupported: state = .unavailable("This phone can't count steps."); return
        case .notAsked: state = .unavailable("AFib Sentinel hasn't been allowed to count steps yet."); return
        case .denied: state = .unavailable("Motion & Fitness is off for AFib Sentinel in iOS Settings."); return
        }
        state = .counting
        // CoreMotion calls back on a queue of its own.
        updating = true
        pedometer.startUpdates(from: now) { @Sendable [weak self] data, error in
            let n = data?.numberOfSteps.intValue
            let failed = error != nil
            let check = self
            Task { @MainActor in check?.update(steps: n, failed: failed) }
        }
    }

    func stop() {
        if updating { pedometer.stopUpdates() }
        updating = false
        fakeTimer?.invalidate()
        fakeTimer = nil
        state = .idle
        steps = 0
        startedAt = nil
    }

    private func update(steps n: Int?, failed: Bool) {
        guard state == .counting else { return }
        if failed {
            pedometer.stopUpdates()
            updating = false
            state = .unavailable("Steps couldn't be counted.")
            onFail?()
            return
        }
        guard let n, n > steps else { return }
        steps = n
        if !saidUp, steps >= upSteps {
            saidUp = true
            onUp?()
        }
        if steps >= goal { onGoal?() }
    }

    #if DEBUG
    private func startFake() {
        state = .counting
        fakeSteps = 0
        fakeTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                let delay = UserDefaults.standard.double(forKey: "fakeStepsDelay")
                guard let self, let s = self.startedAt, Date().timeIntervalSince(s) > (delay > 0 ? delay : 6) else { return }
                self.fakeSteps += 1.5
                self.update(steps: Int(self.fakeSteps), failed: false)
            }
        }
    }
    #endif
}
