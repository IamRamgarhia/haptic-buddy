import Foundation
import QuartzCore

/// One output frame for the controller.
struct HapticFrame: Equatable {
    var left = 0.0, right = 0.0       // 0...1 main motors
    var sharpness = 0.5               // 0 = deep/low rumble, 1 = crisp/high
    var triggerL = 0.0, triggerR = 0.0
    static let zero = HapticFrame()
}

struct RGB: Equatable { var r, g, b: Double }

/// Kind of vibration hardware: changes how short pulses must be played.
enum Actuator: String {
    case erm = "rumble motors"            // Xbox, DualShock 4: slow to spin up, need a kick, ≥50 ms pulses
    case lra = "HD rumble"                // Switch Pro / Joy-Con
    case voiceCoil = "voice-coil haptics" // DualSense: fast, precise
}

/// A designed vibration: amplitude/sharpness keyframes (linearly interpolated).
struct HapticPattern {
    struct Key { let t: Double; let amp: Double; let sharp: Double }
    enum Side { case none, right, both }

    let keys: [Key]
    var trigger = 0.0, triggerLen = 0.0, triggerSide = Side.none   // trigger motors / DualSense triggers
    var jitter = 0.0               // random-ish amplitude wobble (explosions)
    var color: RGB? = nil          // light-bar flash

    var duration: Double { keys.last?.t ?? 0 }

    func value(at t: Double) -> (amp: Double, sharp: Double) {
        guard let first = keys.first, t >= 0 else { return (0, 0.5) }
        if t <= first.t { return (first.amp, first.sharp) }
        for i in 1..<keys.count where t <= keys[i].t {
            let a = keys[i - 1], b = keys[i]
            let f = (t - a.t) / max(1e-6, b.t - a.t)
            return (a.amp + (b.amp - a.amp) * f, a.sharp + (b.sharp - a.sharp) * f)
        }
        return (0, keys.last!.sharp)
    }

    private static func k(_ t: Double, _ a: Double, _ s: Double) -> Key { Key(t: t, amp: a, sharp: s) }

    // Durations follow the research: 25 ms sharp crack + ~80 ms low recoil for shots,
    // 15 ms transient + ~250 ms-decay sustain for explosions, 30 ms light tap for footsteps.
    static let gunshot = HapticPattern(
        keys: [k(0, 1, 0.9), k(0.025, 0.9, 0.8), k(0.03, 0.6, 0.35), k(0.07, 0.3, 0.3),
               k(0.11, 0.08, 0.3), k(0.13, 0, 0.3)],
        trigger: 0.8, triggerLen: 0.05, triggerSide: .right, color: RGB(r: 1, g: 0.85, b: 0.6))

    static let explosion: HapticPattern = {
        var keys = [k(0, 1, 0.5), k(0.015, 1, 0.3), k(0.06, 0.9, 0.15)]
        for t in stride(from: 0.12, through: 0.85, by: 0.06) {
            keys.append(k(t, 0.9 * exp(-(t - 0.06) / 0.25), 0.12))
        }
        keys.append(k(0.9, 0, 0.1))
        return HapticPattern(keys: keys, trigger: 0.4, triggerLen: 0.12, triggerSide: .both,
                             jitter: 0.15, color: RGB(r: 1, g: 0.35, b: 0))
    }()

    static let impact = HapticPattern(
        keys: [k(0, 1, 0.6), k(0.03, 0.7, 0.45), k(0.12, 0.25, 0.3), k(0.22, 0, 0.3)],
        color: RGB(r: 1, g: 0.1, b: 0.1))

    static let glass = HapticPattern(
        keys: [k(0, 0.8, 1), k(0.03, 0.5, 0.95), k(0.12, 0.15, 0.9), k(0.18, 0, 0.9)],
        color: RGB(r: 0.6, g: 0.9, b: 1))

    static let footstep = HapticPattern(keys: [k(0, 0.3, 0.25), k(0.03, 0.25, 0.25), k(0.04, 0, 0.25)])

    static let whoosh = HapticPattern(keys: [k(0, 0.1, 0.6), k(0.07, 0.4, 0.7), k(0.16, 0, 0.6)])

    static func hit(sharp s: Double) -> HapticPattern {
        HapticPattern(keys: [k(0, 1, s), k(0.03, 0.6, s), k(0.12, 0.15, s), k(0.18, 0, s)])
    }

    static func custom(duration: Double, sharp: Double) -> HapticPattern {
        let d = max(0.02, min(3, duration))
        return HapticPattern(keys: [k(0, 1, sharp), k(d * 0.8, 1, sharp), k(d, 0, sharp)])
    }

    /// Crash: heavy hit, ~250 ms exponential decay, light bar red-orange.
    static let crash: HapticPattern = {
        var keys = [k(0, 1, 0.45), k(0.02, 1, 0.3)]
        for t in stride(from: 0.05, through: 0.3, by: 0.05) { keys.append(k(t, exp(-(t - 0.02) / 0.09), 0.2)) }
        keys.append(k(0.33, 0, 0.2))
        return HapticPattern(keys: keys, trigger: 0.5, triggerLen: 0.08, triggerSide: .both,
                             color: RGB(r: 1, g: 0.25, b: 0))
    }()

    static let damage = HapticPattern(
        keys: [k(0, 0.9, 0.5), k(0.05, 0.6, 0.4), k(0.25, 0, 0.3)], color: RGB(r: 1, g: 0, b: 0))

    /// "lub-dub" for low health
    static let heartbeat = HapticPattern(
        keys: [k(0, 0.55, 0.15), k(0.07, 0, 0.15), k(0.17, 0.4, 0.15), k(0.25, 0, 0.15)],
        color: RGB(r: 0.6, g: 0, b: 0))

    /// The rumbling tail of an explosion, added when a screen flash confirms a hit was an explosion.
    static let explosionTail: HapticPattern = {
        var keys: [Key] = [k(0, 0.85, 0.15)]
        for t in stride(from: 0.06, through: 0.7, by: 0.06) { keys.append(k(t, 0.85 * exp(-t / 0.25), 0.12)) }
        keys.append(k(0.75, 0, 0.1))
        return HapticPattern(keys: keys, jitter: 0.15, color: RGB(r: 1, g: 0.35, b: 0))
    }()

    static let test = HapticPattern(keys: [k(0, 1, 0.5), k(0.5, 1, 0.5), k(0.55, 0, 0.5)])
    static let resume = HapticPattern(keys: [k(0, 0.8, 0.7), k(0.12, 0, 0.7)])

    static func forEvent(_ e: GameEvent, onset: Onset?) -> HapticPattern {
        switch e {
        case .gunshot: return .gunshot
        case .explosion: return .explosion
        case .impact: return .impact
        case .crash: return .crash
        case .glass: return .glass
        case .footstep: return .footstep
        case .whoosh: return .whoosh
        case .damage: return .damage
        case .lowHealth: return .heartbeat
        case .flash: return .explosionTail
        case .hit, .custom:
            let s = onset.map { 0.2 + 0.7 * $0.brightness * (1 - min(1, $0.bassRatio * 1.6)) } ?? 0.5
            return .hit(sharp: s)
        }
    }
}

/// Mixes the continuous audio rumble with triggered patterns at 100 Hz and drives the controller.
final class HapticMixer {
    private struct Instance {
        let pattern: HapticPattern
        let start: Double
        let gain: Double
        let pan: Double
        let bypassGate: Bool
        let phase: Double
    }

    var onOutput: ((Double) -> Void)?   // final level, for the meter

    private let rumble: RumbleOutput
    private let allowed: () -> Bool
    private let input: InputHaptics
    private let queue = DispatchQueue(label: "HapticBuddy.mixer", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var cont = HapticFrame.zero
    private var duck = 1.0
    private var shake = 0.0, shakeTime = 0.0
    private var heartbeatGain = 0.0, nextBeat = 0.0
    private var active: [Instance] = []
    private var fullTime = 0.0
    private var lastFrame = HapticFrame.zero

    init(rumble: RumbleOutput, input: InputHaptics, allowed: @escaping () -> Bool) {
        self.input = input
        self.rumble = rumble
        self.allowed = allowed
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func setContinuous(left: Double, right: Double, sharpness: Double) {
        lock.lock(); cont = HapticFrame(left: left, right: right, sharpness: sharpness); lock.unlock()
    }

    func setDuck(_ d: Double) { lock.lock(); duck = d; lock.unlock() }

    /// Camera-shake rumble from the screen (0...1, already scaled).
    func setShake(_ v: Double) { lock.lock(); shake = v; shakeTime = CACurrentMediaTime(); lock.unlock() }

    /// Repeat a heartbeat while > 0 (low health).
    func setHeartbeat(_ gain: Double) { lock.lock(); heartbeatGain = gain; lock.unlock() }

    func play(_ p: HapticPattern, gain: Double, pan: Double = 0, bypassGate: Bool = false) {
        let inst = Instance(pattern: p, start: CACurrentMediaTime(), gain: min(1.5, max(0, gain)),
                            pan: max(-1, min(1, pan)), bypassGate: bypassGate, phase: .random(in: 0...6.28))
        lock.lock()
        active.append(inst)
        if active.count > 8 { active.removeFirst(active.count - 8) }
        lock.unlock()
    }

    func silence() {
        lock.lock(); active.removeAll(); cont = .zero; shake = 0; heartbeatGain = 0; lock.unlock()
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let s = PrefCache.shared.current
        let erm = rumble.actuator == .erm
        lock.lock()
        active.removeAll { now - $0.start > ermScale($0.pattern, erm) * $0.pattern.duration + 0.01 }
        // Frames only arrive when the picture changes: treat stale shake as none.
        let sh = now - shakeTime < 0.1 ? shake : 0
        if heartbeatGain > 0, now >= nextBeat {
            nextBeat = now + 0.85
            active.append(Instance(pattern: .heartbeat, start: now, gain: heartbeatGain, pan: 0,
                                   bypassGate: false, phase: 0))
        }
        let insts = active, c = cont, d = duck
        lock.unlock()

        let gateOpen = allowed()
        var pl = 0.0, pr = 0.0, sharpSum = 0.0, weight = 0.0, tl = 0.0, tr = 0.0
        var color: RGB?, colorAmp = 0.0

        for i in insts where gateOpen || i.bypassGate {
            let scale = ermScale(i.pattern, erm)
            let t = now - i.start
            var (a, sh) = i.pattern.value(at: t / scale)
            if i.pattern.jitter > 0 {
                a *= 1 + i.pattern.jitter * sin(2 * .pi * 5.3 * t + i.phase) * sin(2 * .pi * 3.1 * t)
            }
            if erm && t < 0.025 && a > 0 { a = min(1, a * 1.6 + 0.2) }   // ERM spin-up kick
            a = min(1, a * i.gain)
            let l = a * (i.pan > 0 ? 1 - 0.6 * i.pan : 1)
            let r = a * (i.pan < 0 ? 1 + 0.6 * i.pan : 1)
            pl = 1 - (1 - pl) * (1 - l); pr = 1 - (1 - pr) * (1 - r)        // soft sum, never > 1
            sharpSum += sh * a; weight += a
            if s.triggerFX, i.pattern.trigger > 0, t < i.pattern.triggerLen * scale {
                let v = min(1, i.pattern.trigger * i.gain)
                tr = max(tr, v)
                if i.pattern.triggerSide == .both { tl = max(tl, v) }
            }
            if let col = i.pattern.color, a > colorAmp { color = col; colorAmp = a }
        }

        // Controller-driven layer (works with no sound at all) + "only while playing" factor.
        input.holdUntilPause = s.engineHold
        if !gateOpen { input.stopDriving() }   // paused or game not in front: engine stops until you drive again
        var inp = (l: 0.0, r: 0.0, sharp: 0.3)
        if s.inputLayout == InputHaptics.Layout.racing.rawValue && !s.eventsOnly {
            inp = input.racingFrame(now: now, engineLevel: s.engineLevel * s.master)
        } else {
            input.tickActivity(now: now)
        }
        let playScale = s.playGate ? input.playing : 1
        // Buttons set to "Rumble while held".
        let held = input.heldLevel() * s.buttonStrength * s.master
        if held > max(inp.l, inp.r) { inp = (held, held, 0.3) }
        if !gateOpen { inp = (0, 0, inp.sharp) }

        // Sound layer, ducked for dialogue/soundtrack, while idle in menus, and briefly under each hit.
        let under = 1 - 0.3 * min(1, max(pl, pr))
        // Events-only (PlayStation style): no constant sound rumble; camera shake only when it's a real jolt.
        let contScale = gateOpen && !s.eventsOnly ? d * playScale * under : 0
        let shakeIn = s.eventsOnly ? (sh > s.minShake ? sh : 0) : sh
        let shakeLvl = gateOpen ? shakeIn * playScale * under : 0   // not ducked for dialogue
        let contL = max(c.left * contScale, shakeLvl, inp.l * under)
        let contR = max(c.right * contScale, shakeLvl, inp.r * under)
        let soundTop = max(c.left, c.right) * contScale
        let baseSharp = max(inp.l, inp.r) * under > max(soundTop, shakeLvl) ? inp.sharp
            : (shakeLvl > soundTop ? 0.25 : c.sharpness)
        var f = HapticFrame(left: max(contL, pl), right: max(contR, pr),
                            sharpness: baseSharp, triggerL: tl, triggerR: tr)
        if weight > 0.05 {
            let pSharp = sharpSum / weight
            let w = min(1, weight / max(0.05, max(contL, contR) + weight))
            f.sharpness = baseSharp + (pSharp - baseSharp) * w
        }

        // Don't hold motors at full power for long (they overheat and cut out).
        if max(f.left, f.right) > 0.95 { fullTime += 0.01 } else { fullTime = max(0, fullTime - 0.02) }
        if fullTime > 0.3 { f.left = min(f.left, 0.75); f.right = min(f.right, 0.75) }

        if f != lastFrame || f != .zero {
            rumble.set(f)
            lastFrame = f
        }
        rumble.setLight(s.lightFX ? color : nil, amount: s.lightFX ? colorAmp : 0)
        onOutput?(max(f.left, f.right))
    }

    /// ERM motors can't render pulses under ~50 ms: stretch short patterns.
    private func ermScale(_ p: HapticPattern, _ erm: Bool) -> Double {
        guard erm, p.duration > 0, p.duration < 0.06 else { return 1 }
        return 0.06 / p.duration
    }
}
