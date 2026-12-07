import Foundation
import AVFoundation
import SoundAnalysis
import QuartzCore

/// What kind of thing just happened in the game.
enum GameEvent: String, CaseIterable {
    case gunshot = "Gunshot", explosion = "Explosion", impact = "Impact", crash = "Crash", glass = "Glass break",
         footstep = "Footstep", whoosh = "Swing", hit = "Hit", custom = "Mod event",
         damage = "Damage (screen)", flash = "Flash (screen)", lowHealth = "Low health (screen)"
}

/// Recent controller input, written from the GameController handler, read from the audio thread.
final class InputTracker {
    private let lock = NSLock()
    private var lastFire = -1.0
    private var fireHeld = false

    /// Call with the current state of the fire buttons (R2 / R1).
    func update(fire: Bool) {
        lock.lock(); defer { lock.unlock() }
        if fire && !fireHeld { lastFire = CACurrentMediaTime() }
        fireHeld = fire
    }

    /// Fire pressed within `window` seconds, or being held (automatic weapons).
    func firing(within window: Double) -> (recent: Bool, held: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (CACurrentMediaTime() - lastFire < window, fireHeld)
    }
}

/// Recognises sounds with Apple's built-in classifier (≈300 sound types) and combines that with
/// fast onsets and trigger presses to decide which designed pattern to play.
///
/// The classifier needs ≥0.5 s of audio, so it is never waited on: onsets fire immediately and use
/// the *recent* classification as context ("we're in a gunfight", "music is playing").
final class EventDetector: NSObject, SNResultsObserving {
    enum Category: CaseIterable { case gun, explosion, impact, glass, footsteps, whoosh, vehicle, speech, music }

    private static let labels: [Category: Set<String>] = [
        .gun: ["gunshot_gunfire", "artillery_fire", "firecracker"],
        .explosion: ["boom", "eruption", "fireworks", "thunder", "thunderstorm"],
        .impact: ["thump_thud", "slap_smack", "bowling_impact", "door_slam", "hammer", "knock",
                  "crushing", "wood_cracking", "chopping_wood", "basketball_bounce"],
        .glass: ["glass_breaking", "glass_clink"],
        .footsteps: ["person_walking", "person_running", "person_shuffling"],
        .whoosh: ["whoosh_swoosh_swish"],
        .vehicle: ["engine", "engine_accelerating_revving", "engine_idling", "engine_starting",
                   "race_car", "car_passing_by", "motorcycle", "vehicle_skidding", "truck",
                   "motorboat_speedboat", "aircraft", "helicopter"],
        .speech: ["speech", "shout", "yell", "battle_cry", "whispering", "laughter", "screaming",
                  "chatter", "crowd", "babble"],
        .music: ["music", "singing", "drum_kit", "drum", "bass_drum", "snare_drum", "synthesizer",
                 "orchestra", "electric_guitar", "bass_guitar", "piano", "rapping", "cymbal", "hi_hat"],
    ]
    private static let labelToCategory: [String: Category] = {
        var m: [String: Category] = [:]
        for (c, ls) in labels { for l in ls { m[l] = c } }
        return m
    }()

    let input = InputTracker()
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "HapticBuddy.classifier", qos: .userInitiated)
    private var analyzer: SNAudioStreamAnalyzer?
    private var analyzerRate = 0.0
    private var framePos: AVAudioFramePosition = 0
    private var failed = false

    private let lock = NSLock()
    private var scores: [Category: (value: Double, time: Double)] = [:]
    private let hold = 1.2   // seconds a classification stays relevant
    private var lastFlash = (time: -10.0, strength: 0.0)
    private var lastOnset = -10.0

    // MARK: screen fusion

    /// A screen flash was seen. Returns true if a sound hit happened just before it, i.e. it was
    /// probably an explosion we already started playing as a plain hit (the picture lags the sound).
    func noteFlash(_ strength: Double) -> Bool {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        lastFlash = (now, strength)
        return now - lastOnset < 0.15
    }

    // MARK: classifier

    func feed(_ buf: AVAudioPCMBuffer) {
        queue.async { [self] in
            guard !failed else { return }
            if analyzer == nil || analyzerRate != buf.format.sampleRate {
                do {
                    let a = SNAudioStreamAnalyzer(format: buf.format)
                    let req = try SNClassifySoundRequest(classifierIdentifier: .version1)
                    req.windowDuration = CMTime(seconds: 0.5, preferredTimescale: 48000)
                    req.overlapFactor = 0.8          // a fresh answer every ~100 ms
                    try a.add(req, withObserver: self)
                    analyzer = a; analyzerRate = buf.format.sampleRate; framePos = 0
                } catch {
                    failed = true
                    onError?("Sound recognition unavailable: \(error.localizedDescription)")
                    return
                }
            }
            analyzer?.analyze(buf, atAudioFramePosition: framePos)
            framePos += AVAudioFramePosition(buf.frameLength)
        }
    }

    func reset() {
        queue.async { [self] in analyzer?.removeAllRequests(); analyzer = nil; framePos = 0; failed = false }
        lock.lock(); scores = [:]; lock.unlock()
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        var best: [Category: Double] = [:]
        for c in r.classifications where c.confidence > 0.05 {
            if let cat = Self.labelToCategory[c.identifier] {
                best[cat] = max(best[cat] ?? 0, c.confidence)
            }
        }
        let now = CACurrentMediaTime()
        lock.lock()
        for cat in Category.allCases {
            let v = best[cat] ?? 0
            if v >= decayed(cat, now) { scores[cat] = (v, now) }   // peak-hold with decay
        }
        lock.unlock()
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        onError?("Sound recognition stopped: \(error.localizedDescription)")
    }

    private func decayed(_ c: Category, _ now: Double) -> Double {
        guard let s = scores[c] else { return 0 }
        return s.value * exp(-(now - s.time) / hold)
    }

    func context() -> [Category: Double] {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        var out: [Category: Double] = [:]
        for c in Category.allCases { out[c] = decayed(c, now) }
        return out
    }

    // MARK: decisions

    /// Context nudges the hit threshold instead of deciding on its own (research: dialogue rumble is
    /// the #1 complaint about audio haptics). Returns a k multiplier and whether bass must take part.
    func thresholdContext(_ s: Settings) -> (k: Double, needLow: Bool) {
        let c = context()
        let action = max(c[.gun]!, c[.explosion]!, c[.impact]!)
        if action > 0.3 { return (0.75, false) }                     // fight / crash going on: easier
        if s.duckVoice && max(c[.speech]!, c[.music]!) > 0.6 { return (1.5, true) }   // talking/music: harder
        return (1, false)
    }

    /// Fire button pressed just before (your own shot) — otherwise a gunshot is probably enemy fire.
    func playerFired(_ s: Settings) -> Bool { s.useTriggers && input.firing(within: 0.15).recent }

    /// How much to turn the continuous rumble down (1 = not at all) because of dialogue/soundtrack.
    func duckFactor(_ s: Settings) -> Double {
        guard s.duckVoice && s.events else { return 1 }
        let c = context()
        let action = max(c[.gun]!, c[.explosion]!, c[.impact]!, c[.vehicle]!)
        guard action < 0.3 else { return 1 }
        let talky = max(c[.speech]!, c[.music]!)
        return 1 - 0.75 * min(1, max(0, (talky - 0.3) / 0.5))
    }

    /// Decide which event an onset is. nil = ignore it (e.g. a drum hit in the soundtrack).
    func classify(_ o: Onset, _ s: Settings) -> GameEvent? {
        let c = context()
        let now = CACurrentMediaTime()
        lock.lock(); lastOnset = now; let flash = lastFlash; lock.unlock()
        let flashed = s.screenFX && now - flash.time < 0.15 && flash.strength > 0.3
        let fire = s.useTriggers ? input.firing(within: 0.15) : (recent: false, held: false)

        if c[.gun]! > 0.25 || fire.recent || (fire.held && c[.gun]! > 0.1) { return .gunshot }
        if c[.explosion]! > 0.25 && (o.strength > 0.3 || o.bassRatio > 0.35) { return .explosion }
        if flashed && o.bassRatio > 0.3 { return .explosion }   // bright flash + bassy hit
        if c[.glass]! > 0.3 { return .glass }
        if c[.impact]! > 0.25 { return o.strength > 0.6 && o.bassRatio > 0.2 ? .crash : .impact }
        if c[.footsteps]! > 0.3 && o.strength < 0.6 { return .footstep }
        if c[.whoosh]! > 0.3 && o.strength < 0.7 { return .whoosh }

        // Soundtrack beats and dialogue are not game actions, unless the hit is huge.
        let action = max(c[.gun]!, c[.explosion]!, c[.impact]!, c[.vehicle]!)
        if s.duckVoice, max(c[.music]!, c[.speech]!) > 0.45, action < 0.2, o.strength < 0.8 { return nil }
        // Very big low hit with no context is most likely an explosion.
        if o.strength > 0.85 && o.bassRatio > 0.4 { return .explosion }
        // A big broadband hit with weight in it is a crash (hitting a car, a wall…).
        if o.strength > 0.6 && o.bassRatio > 0.2 { return .crash }
        return .hit
    }
}
