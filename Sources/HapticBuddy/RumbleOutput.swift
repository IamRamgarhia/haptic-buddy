import Foundation
import GameController
import CoreHaptics
import QuartzCore

/// Vibration output. Uses Apple's haptics when the controller exposes them (handles + trigger motors);
/// otherwise falls back to direct HID rumble for Nintendo Switch controllers. Also drives DualSense
/// adaptive-trigger vibration and the light bar.
final class RumbleOutput {
    private struct Channel {
        let engine: CHHapticEngine
        let player: CHHapticAdvancedPatternPlayer
        var lastI: Double
        var lastS: Double
    }

    private var handles: [Channel] = []
    private var triggers: [Channel] = []   // [left, right] on Xbox controllers
    private var dualSense: GCDualSenseGamepad?
    private var lastDS: (Int, Int) = (0, 0)
    private var light: GCDeviceLight?
    private var baseColor = RGB(r: 0, g: 0, b: 1)
    private var lastLight = RGB(r: -1, g: -1, b: -1)
    private var lastLightTime = 0.0
    private let lock = NSLock()
    private let hid = ProControllerHID()
    private(set) var status = "No controller selected"
    private(set) var actuator: Actuator = .erm

    var hasTriggerFX: Bool { lock.lock(); defer { lock.unlock() }; return !triggers.isEmpty || dualSense != nil }

    func attach(_ controller: GCController?) {
        stop()
        guard let controller = controller else { status = "No controller selected"; return }
        let name = controller.vendorName ?? "Controller"
        let category = controller.productCategory.lowercased()
        let ds = controller.extendedGamepad as? GCDualSenseGamepad
        actuator = ds != nil || category.contains("dualsense") ? .voiceCoil
            : (category.contains("switch") || category.contains("joy-con") ? .lra : .erm)

        var builtHandles: [Channel] = []
        var builtTriggers: [Channel] = []
        var errors: [String] = []

        if let haptics = controller.haptics {
            let supported = haptics.supportedLocalities
            let handleLocs: [GCHapticsLocality] =
                (supported.contains(.leftHandle) && supported.contains(.rightHandle))
                ? [.leftHandle, .rightHandle] : [.default]
            for loc in handleLocs {
                do { builtHandles.append(try makeChannel(haptics, loc)) }
                catch { errors.append("\(loc.rawValue): \(error.localizedDescription)") }
            }
            if supported.contains(.leftTrigger) && supported.contains(.rightTrigger) {
                if let l = try? makeChannel(haptics, .leftTrigger),
                   let r = try? makeChannel(haptics, .rightTrigger) {
                    builtTriggers = [l, r]
                }
            }
        } else {
            errors.append("macOS exposes no haptics for \(name)")
        }

        lock.lock()
        dualSense = ds
        light = controller.light
        if let c = controller.light?.color { baseColor = RGB(r: Double(c.red), g: Double(c.green), b: Double(c.blue)) }
        lock.unlock()

        if !builtHandles.isEmpty {
            lock.lock(); handles = builtHandles; triggers = builtTriggers; lock.unlock()
            var extras: [String] = []
            if !builtTriggers.isEmpty { extras.append("trigger motors") }
            if ds != nil { extras.append("adaptive triggers") }
            if controller.light != nil { extras.append("light bar") }
            status = "Ready: \(name), \(actuator.rawValue)"
                + (extras.isEmpty ? "" : " + " + extras.joined(separator: ", "))
            return
        }

        // Fallback: direct HID rumble (Switch Pro / Joy-Con).
        if hid.connect() {
            actuator = .lra
            status = "\(name): \(hid.status)"
        } else {
            status = "\(name): no vibration available. \(errors.joined(separator: "; ")). HID: \(hid.status)"
        }
    }

    private func makeChannel(_ haptics: GCDeviceHaptics, _ loc: GCHapticsLocality) throws -> Channel {
        guard let engine = haptics.createEngine(withLocality: loc) else {
            throw NSError(domain: "HapticBuddy", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "createEngine failed"])
        }
        engine.isAutoShutdownEnabled = false
        engine.playsHapticsOnly = true
        engine.resetHandler = { [weak engine] in try? engine?.start() }
        try engine.start()
        // One long continuous event, modulated live (no per-event player start-up latency).
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5),
            ],
            relativeTime: 0, duration: 30)
        let pattern = try CHHapticPattern(events: [event], parameters: [])
        let player = try engine.makeAdvancedPlayer(with: pattern)
        player.loopEnabled = true
        try player.start(atTime: CHHapticTimeImmediate)
        try player.sendParameters([CHHapticDynamicParameter(
            parameterID: .hapticIntensityControl, value: 0, relativeTime: 0)], atTime: CHHapticTimeImmediate)
        return Channel(engine: engine, player: player, lastI: 0, lastS: 0.5)
    }

    /// Called by the mixer (~100 Hz).
    func set(_ f: HapticFrame) {
        if hid.isActive { hid.set(left: f.left, right: f.right, sharpness: f.sharpness); return }
        lock.lock(); defer { lock.unlock() }
        for i in handles.indices {
            let raw = handles.count == 1 ? max(f.left, f.right) : (i == 0 ? f.left : f.right)
            send(&handles[i], raw, f.sharpness)
        }
        if triggers.count == 2 {
            send(&triggers[0], f.triggerL, 0.8)
            send(&triggers[1], f.triggerR, 0.8)
        }
        if let ds = dualSense {
            // DualSense trigger vibration: quantise to avoid flooding Bluetooth.
            let ql = Int((f.triggerL * 8).rounded()), qr = Int((f.triggerR * 8).rounded())
            if (ql, qr) != lastDS {
                lastDS = (ql, qr)
                for (t, q) in [(ds.leftTrigger, ql), (ds.rightTrigger, qr)] {
                    if q == 0 { t.setModeOff() }
                    else { t.setModeVibrationWithStartPosition(0, amplitude: Float(q) / 8, frequency: 0.35) }
                }
            }
        }
    }

    private func send(_ c: inout Channel, _ raw: Double, _ sharp: Double) {
        let v = min(1, max(0, raw)), s = min(1, max(0, sharp))
        if abs(v - c.lastI) < 0.02 && abs(s - c.lastS) < 0.05 && !(v == 0 && c.lastI != 0) { return }
        c.lastI = v; c.lastS = s
        // Intensity control scales the event's intensity; sharpness control is added to its 0.5 base.
        try? c.player.sendParameters([
            CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: Float(v), relativeTime: 0),
            CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: Float(s - 0.5), relativeTime: 0),
        ], atTime: CHHapticTimeImmediate)
    }

    /// Light bar: blend from the controller's own colour toward `color` by `amount`. Max ~30 updates/s.
    func setLight(_ color: RGB?, amount: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let light = light else { return }
        let a = color == nil ? 0 : min(1, amount)
        let c = color ?? baseColor
        func q(_ x: Double) -> Double { (x * 20).rounded() / 20 }
        let out = RGB(r: q(baseColor.r + (c.r - baseColor.r) * a),
                      g: q(baseColor.g + (c.g - baseColor.g) * a),
                      b: q(baseColor.b + (c.b - baseColor.b) * a))
        let now = CACurrentMediaTime()
        guard out != lastLight, now - lastLightTime > 0.033 else { return }
        lastLight = out; lastLightTime = now
        light.color = GCColor(red: Float(out.r), green: Float(out.g), blue: Float(out.b))
    }

    func stop() {
        hid.disconnect()
        lock.lock()
        let old = handles + triggers
        handles = []; triggers = []
        if let ds = dualSense { ds.leftTrigger.setModeOff(); ds.rightTrigger.setModeOff() }
        dualSense = nil; lastDS = (0, 0)
        if lastLight.r >= 0 {
            light?.color = GCColor(red: Float(baseColor.r), green: Float(baseColor.g), blue: Float(baseColor.b))
        }
        light = nil; lastLight = RGB(r: -1, g: -1, b: -1)
        lock.unlock()
        for c in old {
            try? c.player.stop(atTime: CHHapticTimeImmediate)
            c.engine.stop()
        }
    }
}
