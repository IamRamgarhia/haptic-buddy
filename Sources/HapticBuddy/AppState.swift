import Foundation
import AppKit
import GameController
import SwiftUI
import ServiceManagement

/// Thread-safe switch deciding whether game-driven vibration may reach the controller.
final class Gate: @unchecked Sendable {   // all state behind `lock`
    private let lock = NSLock()
    private var paused = false
    private var enabled = false
    private var frontID: String? = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    private var target = ""
    func set(paused p: Bool) { lock.lock(); paused = p; lock.unlock() }
    func set(enabled e: Bool) { lock.lock(); enabled = e; lock.unlock() }
    func set(frontID f: String?) { lock.lock(); frontID = f; lock.unlock() }
    func set(target t: String) { lock.lock(); target = t; lock.unlock() }
    var allowed: Bool {
        let frontOnly = PrefCache.shared.current.frontOnly
        lock.lock(); defer { lock.unlock() }
        if paused || !enabled { return false }
        if frontOnly, !target.isEmpty { return frontID == target }
        return true
    }
}

@MainActor
final class AppState: ObservableObject {
    struct LoggedEvent: Identifiable { let id = UUID(); let name: String; let strength: Double; let time: Date }

    @Published var controllers: [GCController] = []
    @Published var selectedIndex: Int = 0 { didSet { attach() } }
    @Published var reactiveOn = false {      // master switch: what the user wants
        didSet { gate.set(enabled: reactiveOn) }
    }
    @Published var capturing = false         // whether audio is actually flowing
    @Published var meter: Double = 0
    @Published var inputDb: Double = -120   // raw game loudness, for "is it hearing anything?"
    @Published var message: String?
    @Published var apiStatus: String?
    @Published var apps: [AudioReactor.AppChoice] = []
    @Published var events: [LoggedEvent] = []
    @Published var capturePermitted = true
    @Published var buttonFX: [String: String] = PrefCache.shared.current.buttonFX
    @Published var presetName = Preset.matching()?.rawValue ?? "Custom"
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var targetApp: String = UserDefaults.standard.string(forKey: "targetApp") ?? "" {
        didSet {
            guard targetApp != oldValue else { return }
            Profiles.save(for: oldValue)
            Profiles.load(for: targetApp)
            UserDefaults.standard.set(targetApp, forKey: "targetApp")
            gate.set(target: targetApp)
            detector.reset()
            if reactiveOn { restartReactor() }
        }
    }
    @Published var paused = false {
        didSet {
            gate.set(paused: paused)
            if paused { mixer.silence() }
        }
    }

    let rumble = RumbleOutput()
    let gate = Gate()
    let detector = EventDetector()
    let input = InputHaptics()
    lazy var mixer = HapticMixer(rumble: rumble, input: input, allowed: { [gate] in gate.allowed })
    private let reactor = AudioReactor()
    private let server = EventServer()
    private var comboDown = false
    private var saveWork: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var lastLogged = Date.distantPast
    private var lastScreenFX = UserDefaults.standard.bool(forKey: Pref.screenFX)

    init() {
        Pref.register()
        _ = PrefCache.shared
        GCController.shouldMonitorBackgroundEvents = true
        gate.set(target: targetApp)
        wireAudio()
        wireSystem()
        refresh()
        refreshApps()
        updateServer()
        // Start right away if the chosen game is already running.
        if UserDefaults.standard.bool(forKey: Pref.autoStart), isRunning(targetApp) { setReactive(true) }
    }

    // MARK: wiring

    private func wireAudio() {
        let mixer = self.mixer, detector = self.detector, input = self.input
        input.onButton = { [weak self] button, effect in
            let s = PrefCache.shared.current
            guard let p = effect.pattern else { return }
            mixer.play(p, gain: s.master * s.buttonStrength)
            Task { @MainActor in self?.logName("\(button.rawValue): \(effect.rawValue)", s.buttonStrength) }
        }
        reactor.onLevels = { l, r, sharp in
            mixer.setContinuous(left: l, right: r, sharpness: sharp)
            mixer.setDuck(detector.duckFactor(PrefCache.shared.current))
        }
        reactor.onOnset = { [weak self] o in
            let s = PrefCache.shared.current
            guard s.events, !s.playGate || input.isPlaying(), let e = detector.classify(o, s) else { return }
            // The button already played its effect for this shot/boost: don't double it.
            if input.buttonEffectRecently() { return }
            if s.eventsOnly {
                // Only real game actions: no footsteps/swooshes, no small unclassified sounds.
                switch e {
                case .footstep, .whoosh: return
                case .hit: if o.strength < s.minHit { return }
                default: if o.strength < s.minKnownHit { return }
                }
            }
            var gain = s.master * s.eventStrength * (0.45 + 0.55 * o.strength)
            if e == .gunshot && s.useTriggers && !detector.playerFired(s) { gain *= 0.6 }   // enemy fire: lighter
            mixer.play(HapticPattern.forEvent(e, onset: o), gain: gain, pan: o.pan * 0.8)
            Task { @MainActor in self?.log(e, o.strength) }
        }
        reactor.onAudio = { buf in detector.feed(buf) }
        reactor.flux.context = { detector.thresholdContext(PrefCache.shared.current) }
        reactor.onInputLevel = { [weak self] db in Task { @MainActor in self?.inputDb = db } }

        // Screen: flashes confirm explosions, red edges = damage / low health, camera shake = rumble.
        let screen = reactor.screen
        screen.onFlash = { [weak self] st in
            let s = PrefCache.shared.current
            guard s.screenFX, detector.noteFlash(st), st > 0.3 else { return }
            mixer.play(.explosionTail, gain: s.master * s.screenStrength * (0.5 + 0.5 * st))
            Task { @MainActor in self?.log(.flash, st) }
        }
        screen.onDamage = { [weak self] st, pan in
            let s = PrefCache.shared.current
            guard s.screenFX, !s.playGate || input.isPlaying() else { return }
            mixer.play(.damage, gain: s.master * s.screenStrength * (0.5 + 0.5 * st), pan: s.stereo ? pan * 0.8 : 0)
            Task { @MainActor in self?.log(.damage, st) }
        }
        screen.onShake = { v in
            let s = PrefCache.shared.current
            mixer.setShake(s.screenFX ? min(1, v * s.screenStrength) * s.master : 0)
        }
        screen.onLowHealth = { [weak self] low in
            let s = PrefCache.shared.current
            let on = low && s.screenFX && s.heartbeat
            mixer.setHeartbeat(on ? 0.6 * s.master * s.screenStrength : 0)
            if on { Task { @MainActor in self?.log(.lowHealth, 0.6) } }
        }
        reactor.onError = { [weak self] msg, fatal in
            Task { @MainActor in self?.captureFailed(msg, fatal: fatal) }
        }
        detector.onError = { [weak self] msg in Task { @MainActor in self?.message = msg } }

        var lastMeter = 0.0, peak = 0.0
        mixer.onOutput = { [weak self] v in
            peak = max(peak, v)
            let now = CACurrentMediaTime()
            if now - lastMeter > 0.066 {
                lastMeter = now
                let p = peak; peak = 0
                Task { @MainActor in self?.meter = p }
            }
        }

        server.onEvent = { [weak self] e, p, gain, pan in
            let s = PrefCache.shared.current
            mixer.play(p, gain: gain * s.master, pan: pan)
            Task { @MainActor in self?.log(e, gain) }
        }
        server.onStatus = { [weak self] st in Task { @MainActor in self?.apiStatus = st } }
    }

    private func wireSystem() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
            [gate] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            gate.set(frontID: app?.bundleIdentifier)
        }
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) {
            [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor in self?.appLaunched(id) }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) {
            [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor in self?.appQuit(id) }
        }

        let nc = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        // Keep this game's profile up to date, and react to the mod-events switch.
        nc.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.settingsChanged() }
        }
    }

    private func settingsChanged() {
        updateServer()
        presetName = Preset.matching()?.rawValue ?? "Custom"
        let fx = PrefCache.shared.current.buttonFX
        if fx != buttonFX { buttonFX = fx }
        let screenFX = UserDefaults.standard.bool(forKey: Pref.screenFX)
        if screenFX != lastScreenFX {
            lastScreenFX = screenFX
            if !screenFX { mixer.setShake(0); mixer.setHeartbeat(0) }
            if reactiveOn && capturing { restartReactor() }   // switch frame capture on/off
        }
        saveWork?.cancel()
        let id = targetApp
        let w = DispatchWorkItem { Profiles.save(for: id) }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    private func updateServer() {
        if UserDefaults.standard.bool(forKey: Pref.eventAPI) { server.start() } else { server.stop(); apiStatus = nil }
    }

    // MARK: controllers

    var selected: GCController? {
        controllers.indices.contains(selectedIndex) ? controllers[selectedIndex] : nil
    }

    /// Controller battery as "85%" (+ charging flag) and a matching SF Symbol.
    var battery: (text: String, icon: String)? {
        guard let b = selected?.battery, b.batteryState != .unknown else { return nil }
        let pct = Int((min(1, max(0, b.batteryLevel)) * 100).rounded())
        let charging = b.batteryState == .charging
        let icon = charging ? "battery.100.bolt"
            : pct > 87 ? "battery.100" : pct > 62 ? "battery.75" : pct > 37 ? "battery.50"
            : pct > 12 ? "battery.25" : "battery.0"
        return ("\(pct)%" + (charging ? " charging" : ""), icon)
    }

    func refresh() {
        controllers = GCController.controllers()
        let fire = detector.input, input = self.input
        for c in controllers {
            c.extendedGamepad?.valueChangedHandler = { [weak self] pad, _ in
                fire.update(fire: pad.rightTrigger.value > 0.5 || pad.rightShoulder.isPressed)
                var p = InputHaptics.Pad()
                p.r2 = Double(pad.rightTrigger.value); p.l2 = Double(pad.leftTrigger.value)
                p.stickX = Double(pad.leftThumbstick.xAxis.value); p.stickY = Double(pad.leftThumbstick.yAxis.value)
                p.rightX = Double(pad.rightThumbstick.xAxis.value); p.rightY = Double(pad.rightThumbstick.yAxis.value)
                let buttons: [(InputHaptics.Button, Bool)] = [
                    (.a, pad.buttonA.isPressed), (.b, pad.buttonB.isPressed),
                    (.x, pad.buttonX.isPressed), (.y, pad.buttonY.isPressed),
                    (.l1, pad.leftShoulder.isPressed), (.r1, pad.rightShoulder.isPressed),
                    (.l2, pad.leftTrigger.value > 0.3), (.r2, pad.rightTrigger.value > 0.3),
                    (.l3, pad.leftThumbstickButton?.isPressed ?? false),
                    (.r3, pad.rightThumbstickButton?.isPressed ?? false),
                    (.up, pad.dpad.up.isPressed), (.down, pad.dpad.down.isPressed),
                    (.left, pad.dpad.left.isPressed), (.right, pad.dpad.right.isPressed),
                    (.menu, pad.buttonMenu.isPressed),
                ]
                p.pressed = Set(buttons.filter { $0.1 }.map { $0.0 })
                input.update(p, mapping: InputHaptics.mapping(from: PrefCache.shared.current.buttonFX))
                let both = (pad.leftThumbstickButton?.isPressed ?? false)
                    && (pad.rightThumbstickButton?.isPressed ?? false)
                Task { @MainActor in self?.comboChanged(both) }
            }
        }
        if selectedIndex >= controllers.count { selectedIndex = 0 }
        attach()
    }

    private func attach() {
        rumble.attach(selected)
        message = rumble.status
    }

    /// L3 + R3 together toggles pause/resume.
    private func comboChanged(_ both: Bool) {
        if both && !comboDown {
            comboDown = true
            paused.toggle()
            if !paused { mixer.play(.resume, gain: 0.8, bypassGate: true) }
        } else if !both {
            comboDown = false
        }
    }

    // MARK: capture lifecycle

    func refreshApps() {
        Task {
            let r = await AudioReactor.listApps()
            apps = r.apps
            capturePermitted = r.permitted
        }
    }

    private func isRunning(_ id: String) -> Bool {
        !id.isEmpty && NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == id }
    }

    func setReactive(_ on: Bool) {
        reactiveOn = on
        retryWork?.cancel()
        if on { startCapture() } else {
            Task { await reactor.stop(); capturing = false; inputDb = -120; mixer.silence() }
        }
    }

    private func startCapture() {
        let target = targetApp
        Task {
            let watch = UserDefaults.standard.bool(forKey: Pref.screenFX) && !target.isEmpty
            let ok = await reactor.start(targetBundleID: target, watchScreen: watch)
            capturing = ok
            if ok { message = rumble.status }
        }
    }

    private func restartReactor() {
        Task {
            await reactor.stop()
            capturing = false
            startCapture()
        }
    }

    private func captureFailed(_ msg: String, fatal: Bool) {
        message = msg
        capturing = false
        mixer.silence()
        if fatal { return }   // stay on: button / screen-free effects still work without sound
        // The game went away or capture hiccuped: try again shortly if it's still running.
        guard reactiveOn, isRunning(targetApp) else { return }
        retryWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.reactiveOn, !self.capturing else { return }
                self.startCapture()
            }
        }
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func appLaunched(_ id: String?) {
        refreshApps()
        guard let id, id == targetApp else { return }
        if !reactiveOn && UserDefaults.standard.bool(forKey: Pref.autoStart) { reactiveOn = true }
        guard reactiveOn else { return }
        message = "Game started, connecting…"
        // Give the game a moment to open its audio.
        retryWork?.cancel()
        let w = DispatchWorkItem { [weak self] in Task { @MainActor in self?.startCapture() } }
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func appQuit(_ id: String?) {
        refreshApps()
        guard let id, id == targetApp, reactiveOn else { return }
        Task { await reactor.stop() }
        capturing = false
        mixer.silence()
        message = "Game closed. Waiting for it to start again…"
    }

    // MARK: actions

    func testPulse() {
        mixer.play(.test, gain: max(0.5, PrefCache.shared.current.master), bypassGate: true)
        message = rumble.status
    }

    func preview(_ e: GameEvent) {
        mixer.play(HapticPattern.forEvent(e, onset: nil), gain: max(0.5, PrefCache.shared.current.master),
                   bypassGate: true)
    }

    func apply(_ p: Preset) {
        p.apply()
        PrefCache.shared.reload()
        presetName = p.rawValue
        Profiles.save(for: targetApp)
    }

    // MARK: button effects

    func effect(for b: InputHaptics.Button) -> InputHaptics.Effect {
        InputHaptics.Effect(rawValue: buttonFX[b.rawValue] ?? "") ?? .none
    }

    func setEffect(_ e: InputHaptics.Effect, for b: InputHaptics.Button) {
        var fx = buttonFX
        fx[b.rawValue] = e == .none ? nil : e.rawValue
        buttonFX = fx
        UserDefaults.standard.set(fx, forKey: Pref.buttonFX)
        PrefCache.shared.reload()
        if let p = e.pattern { mixer.play(p, gain: max(0.5, PrefCache.shared.current.master), bypassGate: true) }
    }

    func clearButtonEffects() {
        buttonFX = [:]
        UserDefaults.standard.set([String: String](), forKey: Pref.buttonFX)
        PrefCache.shared.reload()
    }

    /// One-line status for the top of the panel.
    var status: (text: String, color: Color) {
        let game = apps.first { $0.id == targetApp }?.name ?? (targetApp.isEmpty ? "all apps" : "the game")
        if !reactiveOn { return ("Off", .secondary) }
        if paused { return ("Paused (L3 + R3 to resume)", .yellow) }
        if !capturePermitted { return ("Buttons only: sound permission needed", .orange) }
        if capturing { return ("Listening to \(game)", .green) }
        return ("Waiting for \(game) to start", .yellow)
    }

    func openPrivacySettings() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(u)
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            message = "Launch at login failed: \(error.localizedDescription). Move the app to /Applications and try again."
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func log(_ e: GameEvent, _ strength: Double) { logName(e.rawValue, strength) }

    private func logName(_ name: String, _ strength: Double) {
        let now = Date()
        // Footsteps etc. can be frequent; keep the list readable.
        if now.timeIntervalSince(lastLogged) < 0.12, events.first?.name == name { return }
        lastLogged = now
        events.insert(LoggedEvent(name: name, strength: strength, time: now), at: 0)
        if events.count > 6 { events.removeLast(events.count - 6) }
    }
}
