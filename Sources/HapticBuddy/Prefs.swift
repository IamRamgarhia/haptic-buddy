import Foundation

/// UserDefaults keys. Defaults live in `register()` only; views use these same values.
enum Pref {
    static let master = "master"            // 0...1
    static let sensitivity = "sensitivity"  // 0.2...5
    static let threshold = "threshold"      // 0...0.1 noise gate
    static let cutoff = "cutoff"            // Hz, bass low-pass
    static let attack = "attack"            // ms
    static let release = "release"          // ms
    static let stereo = "stereo"            // left/right split
    static let bassOnly = "bassOnly"
    static let frontOnly = "frontOnly"      // only vibrate while the chosen app is in front
    static let impact = "impact"            // react to sudden hits only
    static let baseline = "baseline"        // ms, how fast "steady sound" is learned
    static let curve = "curve"              // intensity curve exponent (<1 = boosts quiet parts)

    static let events = "events"            // smart event detection + designed patterns
    static let eventStrength = "eventStrength" // 0...1.5
    static let duckVoice = "duckVoice"      // turn rumble down during speech / soundtrack
    static let useTriggers = "useTriggers"  // trigger pulls help recognise gunshots
    static let triggerFX = "triggerFX"      // trigger motors / DualSense trigger vibration
    static let lightFX = "lightFX"          // light bar flashes on events
    static let autoStart = "autoStart"      // start listening when the chosen game launches
    static let eventAPI = "eventAPI"        // accept events from mods on UDP 127.0.0.1:47800
    static let screenFX = "screenFX"        // watch the game picture: flashes, damage, camera shake
    static let screenStrength = "screenStrength" // 0...1.5
    static let heartbeat = "heartbeat"      // heartbeat pulse while the low-health red edge is shown
    static let inputLayout = "inputLayout"  // controller-driven effects: "Off" / "Racing"
    static let buttonFX = "buttonFX"        // [button name: effect name], e.g. ["A": "Surge", "R2": "Recoil"]
    static let buttonStrength = "buttonStrength" // 0...1.5
    static let detection = "detection"      // 0 = fewer vibrations (only big hits) ... 1 = more (small hits too)
    static let engineLevel = "engineLevel"  // 0...1, controller-driven engine rumble
    static let playGate = "playGate"        // react to sound only while the player is using the controller
    static let engineHold = "engineHold"    // engine stays on until a pause (Menu button / L3+R3)
    static let eventsOnly = "eventsOnly"    // PlayStation-style: vibrate only on hits/crashes/shots, no constant rumble

    static let defaults: [String: Any] = [
        master: 0.8, sensitivity: 1.0, threshold: 0.005, cutoff: 120.0,
        attack: 5.0, release: 80.0, stereo: true, bassOnly: true,
        impact: true, baseline: 600.0, frontOnly: true, curve: 0.7,
        events: true, eventStrength: 1.0, duckVoice: true, useTriggers: true,
        triggerFX: true, lightFX: true, autoStart: true, eventAPI: false,
        screenFX: true, screenStrength: 1.0, heartbeat: true,
        inputLayout: "Off", buttonFX: [String: String](), buttonStrength: 1.0, detection: 0.5,
        engineLevel: 0.35, playGate: true, engineHold: true, eventsOnly: true,
    ]

    /// Settings saved per game (profile) and set by presets.
    static let tuningKeys = [master, sensitivity, threshold, cutoff, attack, release, stereo,
                             bassOnly, impact, baseline, curve, events, eventStrength, duckVoice,
                             useTriggers, triggerFX, lightFX, screenFX, screenStrength, heartbeat, inputLayout, buttonFX, buttonStrength, detection, engineLevel, playGate, engineHold, eventsOnly]

    static func register() { UserDefaults.standard.register(defaults: defaults) }
}

/// Snapshot of all settings, so real-time code never touches UserDefaults per audio buffer.
struct Settings {
    var master = 0.8, sensitivity = 1.0, threshold = 0.005, cutoff = 120.0
    var attack = 5.0, release = 80.0, baseline = 600.0, curve = 0.7, eventStrength = 1.0, screenStrength = 1.0
    var stereo = true, bassOnly = true, impact = true, frontOnly = true
    var events = true, duckVoice = true, useTriggers = true, triggerFX = true, lightFX = true
    var screenFX = true, heartbeat = true, playGate = true, engineHold = true, eventsOnly = true
    var inputLayout = "Off", engineLevel = 0.35, buttonStrength = 1.0, detection = 0.5
    var buttonFX: [String: String] = [:]

    // One "Sensitivity" slider drives several thresholds (0 = only big hits, 1 = small hits too).
    /// Gain applied on top of the preset's sensitivity (0.5x ... 2x).
    var detectionGain: Double { pow(2, (detection - 0.5) * 2) }
    /// Hit threshold in "how unusual is this rise" units (k·MAD above the median): 5 = only big hits … 2 = small ones too.
    var hitK: Double { 5 - 3 * detection }
    /// Minimum strength of an unrecognised hit in hits-only mode.
    var minHit: Double { 0.55 - 0.4 * detection }
    /// Minimum strength of a recognised hit (crash, shot, explosion) in hits-only mode.
    var minKnownHit: Double { 0.2 - 0.16 * detection }
    /// Camera shake below this is ignored in hits-only mode.
    var minShake: Double { 0.45 - 0.3 * detection }

    static func load(_ d: UserDefaults = .standard) -> Settings {
        var s = Settings()
        s.master = d.double(forKey: Pref.master)
        s.sensitivity = d.double(forKey: Pref.sensitivity)
        s.threshold = d.double(forKey: Pref.threshold)
        s.cutoff = d.double(forKey: Pref.cutoff)
        s.attack = d.double(forKey: Pref.attack)
        s.release = d.double(forKey: Pref.release)
        s.baseline = d.double(forKey: Pref.baseline)
        s.curve = d.double(forKey: Pref.curve)
        s.eventStrength = d.double(forKey: Pref.eventStrength)
        s.stereo = d.bool(forKey: Pref.stereo)
        s.bassOnly = d.bool(forKey: Pref.bassOnly)
        s.impact = d.bool(forKey: Pref.impact)
        s.frontOnly = d.bool(forKey: Pref.frontOnly)
        s.events = d.bool(forKey: Pref.events)
        s.duckVoice = d.bool(forKey: Pref.duckVoice)
        s.useTriggers = d.bool(forKey: Pref.useTriggers)
        s.triggerFX = d.bool(forKey: Pref.triggerFX)
        s.lightFX = d.bool(forKey: Pref.lightFX)
        s.screenFX = d.bool(forKey: Pref.screenFX)
        s.heartbeat = d.bool(forKey: Pref.heartbeat)
        s.screenStrength = d.double(forKey: Pref.screenStrength)
        s.playGate = d.bool(forKey: Pref.playGate)
        s.engineHold = d.bool(forKey: Pref.engineHold)
        s.eventsOnly = d.bool(forKey: Pref.eventsOnly)
        s.inputLayout = d.string(forKey: Pref.inputLayout) ?? "Off"
        s.buttonFX = (d.dictionary(forKey: Pref.buttonFX) as? [String: String]) ?? [:]
        s.buttonStrength = d.double(forKey: Pref.buttonStrength)
        s.detection = d.double(forKey: Pref.detection)
        s.engineLevel = d.double(forKey: Pref.engineLevel)
        return s
    }
}

/// Thread-safe, always-current copy of `Settings`.
final class PrefCache {
    static let shared = PrefCache()
    private let lock = NSLock()
    private var value: Settings

    private init() {
        Pref.register()
        value = Settings.load()
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.reload() }
    }

    func reload() {
        let s = Settings.load()
        lock.lock(); value = s; lock.unlock()
    }

    var current: Settings { lock.lock(); defer { lock.unlock() }; return value }
}

/// Starting points for different kinds of games.
enum Preset: String, CaseIterable, Identifiable {
    case balanced = "Balanced", shooter = "Shooter", racing = "Racing", action = "Action / Adventure",
         horror = "Horror", rhythm = "Rhythm / Music"
    var id: String { rawValue }

    var values: [String: Any] {
        var v = Pref.defaults.filter { Pref.tuningKeys.contains($0.key) }
        switch self {
        case .balanced: break
        case .shooter:
            v[Pref.attack] = 2.0; v[Pref.release] = 60.0; v[Pref.baseline] = 400.0
            v[Pref.cutoff] = 140.0; v[Pref.eventStrength] = 1.2
            v[Pref.buttonFX] = ["R2": "Recoil"]        // fire
        case .racing:
            // Engine rumble is the point: keep steady sound, wider bass band.
            v[Pref.inputLayout] = "Racing"
            v[Pref.buttonFX] = ["A": "Surge"]          // nitro
            v[Pref.impact] = true; v[Pref.baseline] = 800.0; v[Pref.cutoff] = 160.0; v[Pref.release] = 120.0
            v[Pref.sensitivity] = 1.2; v[Pref.eventStrength] = 0.9; v[Pref.curve] = 0.8
            v[Pref.useTriggers] = false   // R2 is the accelerator here, not a gun
            v[Pref.screenStrength] = 1.2  // camera shake = bumps, curbs, crashes
        case .action:
            v[Pref.sensitivity] = 1.2; v[Pref.release] = 100.0; v[Pref.cutoff] = 160.0
        case .horror:
            v[Pref.threshold] = 0.002; v[Pref.baseline] = 1500.0; v[Pref.release] = 200.0
            v[Pref.cutoff] = 90.0; v[Pref.eventStrength] = 1.3; v[Pref.curve] = 0.6
        case .rhythm:
            // The music IS the game: don't duck it, react to every beat quickly.
            v[Pref.duckVoice] = false; v[Pref.events] = false; v[Pref.attack] = 1.0
            v[Pref.release] = 50.0; v[Pref.baseline] = 300.0; v[Pref.cutoff] = 100.0
            v[Pref.screenFX] = false
            v[Pref.eventsOnly] = false   // here the beat itself should be felt
        }
        return v
    }

    /// Which preset the current settings match, or nil if they've been customised.
    static func matching(_ d: UserDefaults = .standard) -> Preset? {
        allCases.first { p in
            p.values.allSatisfy { k, v in
                let cur = d.object(forKey: k)
                if let a = v as? Double, let b = cur as? Double { return abs(a - b) < 1e-6 }
                if let a = v as? Bool, let b = cur as? Bool { return a == b }
                if let a = v as? String, let b = cur as? String { return a == b }
                if let a = v as? [String: String] { return a == ((cur as? [String: String]) ?? [:]) }
                return false
            }
        }
    }

    func apply() {
        for (k, val) in values { UserDefaults.standard.set(val, forKey: k) }
    }
}

/// Per-game settings, keyed by bundle ID.
enum Profiles {
    private static func key(_ id: String) -> String { "profile." + (id.isEmpty ? "_all" : id) }

    static func save(for id: String) {
        let d = UserDefaults.standard
        var dict: [String: Any] = [:]
        for k in Pref.tuningKeys { if let v = d.object(forKey: k) { dict[k] = v } }
        // Skip identical writes: every write posts didChangeNotification, which would loop back here.
        if let old = d.dictionary(forKey: key(id)), NSDictionary(dictionary: old).isEqual(to: dict) { return }
        d.set(dict, forKey: key(id))
    }

    /// Returns false if this game has no saved profile yet.
    @discardableResult
    static func load(for id: String) -> Bool {
        let d = UserDefaults.standard
        guard let dict = d.dictionary(forKey: key(id)) else { return false }
        for (k, v) in dict where Pref.tuningKeys.contains(k) { d.set(v, forKey: k) }
        return true
    }
}
