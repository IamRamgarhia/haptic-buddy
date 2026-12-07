import Foundation
import QuartzCore

/// Vibration driven by what the player presses, so it works with no game sound at all
/// (muted game, headphones, games that pause audio) and reacts instantly.
///
/// 1. **Button effects**: any button can play an effect when pressed (Tap, Thud, Recoil, Surge,
///    Explosion) or rumble while held.
/// 2. **Racing engine** (only in "Constant rumble" style): engine rumble with throttle (R2), brake
///    judder (L2), weight shift in turns; stays on until you pause (Menu button / L3+R3) if enabled.
/// 3. **Playing detection**: whether the player is actually playing, so sound effects can ignore
///    menus, loading screens and cutscenes.
final class InputHaptics {
    enum Layout: String, CaseIterable, Identifiable {
        case off = "Off", racing = "Racing"
        var id: String { rawValue }
    }

    enum Button: String, CaseIterable, Identifiable {
        case a = "A", b = "B", x = "X", y = "Y", l1 = "L1", r1 = "R1", l2 = "L2", r2 = "R2",
             l3 = "L3", r3 = "R3", up = "D-pad Up", down = "D-pad Down", left = "D-pad Left",
             right = "D-pad Right", menu = "Menu"
        var id: String { rawValue }
    }

    enum Effect: String, CaseIterable, Identifiable {
        case none = "None", tap = "Tap", thud = "Thud", recoil = "Recoil", surge = "Surge",
             explosion = "Explosion", hold = "Rumble while held"
        var id: String { rawValue }

        var pattern: HapticPattern? {
            switch self {
            case .none, .hold: return nil
            case .tap: return .tap
            case .thud: return .thud
            case .recoil: return .gunshot
            case .surge: return .nitro
            case .explosion: return .explosion
            }
        }
    }

    struct Pad {
        var r2 = 0.0, l2 = 0.0, stickX = 0.0, stickY = 0.0, rightX = 0.0, rightY = 0.0
        var pressed: Set<Button> = []
    }

    /// A mapped button was pressed (any thread).
    var onButton: ((Button, Effect) -> Void)?

    private let lock = NSLock()
    private var pad = Pad()
    private var lastInput = -100.0
    private var lastButtonFX = -100.0
    private var mapping: [Button: Effect] = [:]
    // "Driving" = racing engine stays on until a pause (Menu button, L3+R3, leaving the game).
    private var driving = false
    private var lastDrive = -100.0
    private var steerSince = -1.0
    /// Engine keeps running until a pause instead of fading after ~3 s without input.
    var holdUntilPause = true
    private let maxIdle = 90.0

    // Smoothed state (mixer thread only)
    private var activity = 0.0, boost = 0.0, throttle = 0.0, brake = 0.0, phase = 0.0, lastTick = 0.0

    static func mapping(from dict: [String: String]) -> [Button: Effect] {
        var m: [Button: Effect] = [:]
        for (k, v) in dict { if let b = Button(rawValue: k), let e = Effect(rawValue: v), e != .none { m[b] = e } }
        return m
    }

    /// From the GameController handler.
    func update(_ p: Pad, mapping newMapping: [Button: Effect]) {
        let now = CACurrentMediaTime()
        let moving = abs(p.stickX) > 0.2 || abs(p.stickY) > 0.2 || abs(p.rightX) > 0.2 || abs(p.rightY) > 0.2
        var fired: [(Button, Effect)] = []
        lock.lock()
        let newlyPressed = p.pressed.subtracting(pad.pressed)
        mapping = newMapping
        for b in newlyPressed { if let e = newMapping[b], e.pattern != nil { fired.append((b, e)) } }
        if !fired.isEmpty { lastButtonFX = now }
        if moving || !p.pressed.isEmpty || p.r2 > 0.05 || p.l2 > 0.05 { lastInput = now }
        // Pause button stops the engine; driving inputs (throttle, brake, surge, a held steer) restart it.
        if newlyPressed.contains(.menu) { driving = false }
        if abs(p.stickX) > 0.5 { if steerSince < 0 { steerSince = now } } else { steerSince = -1 }
        let steering = steerSince >= 0 && now - steerSince > 0.25
        let surge = p.pressed.contains { newMapping[$0] == .surge }
        if !p.pressed.contains(.menu) && (p.r2 > 0.1 || p.l2 > 0.1 || surge || steering) {
            driving = true; lastDrive = now
        }
        pad = p
        lock.unlock()
        for (b, e) in fired { onButton?(b, e) }
    }

    /// A button effect played within `window` seconds (used to avoid doubling it with a sound hit).
    func buttonEffectRecently(_ window: Double = 0.12) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return CACurrentMediaTime() - lastButtonFX < window
    }

    /// True while the player is playing: driving and not paused (hold mode), or touched the
    /// controller in the last `window` seconds.
    func isPlaying(window: Double = 4) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        if holdUntilPause && driving && now - lastDrive < maxIdle { return true }
        return now - lastInput < window
    }

    /// Stop the engine until the next driving input (app paused, game left, etc.).
    func stopDriving() { lock.lock(); driving = false; lock.unlock() }

    /// 0...1 from buttons set to "Rumble while held" (triggers scale with how far they're pulled).
    func heldLevel() -> Double {
        lock.lock(); defer { lock.unlock() }
        var v = 0.0
        for (b, e) in mapping where e == .hold {
            switch b {
            case .r2: v = max(v, pad.r2)
            case .l2: v = max(v, pad.l2)
            default: if pad.pressed.contains(b) { v = max(v, 1) }
            }
        }
        return v
    }

    /// 0...1, smoothed "playing" state (fades in fast, out slowly). Mixer thread.
    var playing: Double { activity }

    private func target(_ now: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        if holdUntilPause { return driving && now - lastDrive < maxIdle ? 1 : 0 }
        return now - lastInput < 3 ? 1 : 0
    }

    /// Continuous racing engine for this tick (mixer thread, ~100 Hz). Returns left, right, sharpness.
    func racingFrame(now: Double, engineLevel: Double) -> (l: Double, r: Double, sharp: Double) {
        let dt = lastTick > 0 ? min(0.05, now - lastTick) : 0.01
        lastTick = now
        lock.lock()
        let p = pad
        let surge = p.pressed.contains { mapping[$0] == .surge }
        lock.unlock()

        let target = self.target(now)
        activity += (target - activity) * (1 - exp(-dt / (target > activity ? 0.15 : 0.8)))
        throttle += (p.r2 - throttle) * (1 - exp(-dt / 0.12))       // engine "spins up"
        brake += (p.l2 - brake) * (1 - exp(-dt / 0.04))
        boost += ((surge ? 1 : 0) - boost) * (1 - exp(-dt / (surge ? 0.05 : 0.3)))
        guard activity > 0.01, engineLevel > 0 else { return (0, 0, 0.3) }

        // Auto-accelerate games: no R2 but clearly driving -> cruise at ~60% throttle.
        let thr = p.r2 < 0.05 && throttle < 0.05 ? 0.6 : throttle
        let rpmHz = 14 + 22 * thr + 10 * boost
        phase += 2 * Double.pi * rpmHz * dt
        if phase > 2 * Double.pi * 1000 { phase = 0 }
        let wobble = 1 + 0.15 * sin(phase)

        var engine = engineLevel * (0.45 + 0.55 * thr) * wobble + 0.3 * boost
        engine *= activity
        let judder = brake > 0.05 ? brake * 0.55 * (0.55 + 0.45 * sin(2 * .pi * 13 * now)) : 0
        let base = min(1, max(engine, judder))

        // Weight moves to the outside of the turn.
        let steer = max(-1, min(1, p.stickX))
        let l = base * (1 + 0.3 * max(0, steer) - 0.15 * max(0, -steer))
        let r = base * (1 + 0.3 * max(0, -steer) - 0.15 * max(0, steer))
        let sharp = 0.2 + 0.2 * thr + 0.3 * min(1, brake) + 0.1 * boost
        return (min(1, l), min(1, r), min(1, sharp))
    }

    /// Track activity when the racing engine is off (for the "only while playing" option).
    func tickActivity(now: Double) {
        let dt = lastTick > 0 ? min(0.05, now - lastTick) : 0.01
        lastTick = now
        let target = self.target(now)
        activity += (target - activity) * (1 - exp(-dt / (target > activity ? 0.15 : 0.8)))
    }
}

extension HapticPattern {
    /// Nitro / boost: kick, surge, settle.
    static let nitro = HapticPattern(
        keys: [Key(t: 0, amp: 0.9, sharp: 0.4), Key(t: 0.08, amp: 1, sharp: 0.25),
               Key(t: 0.45, amp: 0.65, sharp: 0.15), Key(t: 0.8, amp: 0, sharp: 0.1)],
        trigger: 0.35, triggerLen: 0.25, triggerSide: .both, color: RGB(r: 0, g: 0.7, b: 1))

    /// Light, crisp click.
    static let tap = HapticPattern(
        keys: [Key(t: 0, amp: 0.55, sharp: 0.9), Key(t: 0.03, amp: 0.2, sharp: 0.9), Key(t: 0.045, amp: 0, sharp: 0.9)])

    /// Heavy, dull hit (jump landing, melee, menu "confirm" with weight).
    static let thud = HapticPattern(
        keys: [Key(t: 0, amp: 1, sharp: 0.2), Key(t: 0.04, amp: 0.8, sharp: 0.2),
               Key(t: 0.14, amp: 0, sharp: 0.2)])
}
