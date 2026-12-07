import Foundation
import AVFoundation
var fails = 0
func check(_ c: Bool, _ m: String) { print((c ? "PASS " : "FAIL ") + m); if !c { fails += 1 } }

// 1. HID encoding: sharpness 0.5 must equal the original fixed 320/160 Hz encoding.
func oldEncode(_ level: Double) -> [UInt8] {
    if level <= 0.01 { return [0x00, 0x01, 0x40, 0x40] }
    let idx = min(100, max(0, Int((25 + level * 75).rounded())))
    let hfAmp = UInt8(idx * 2)
    let lfAmp = UInt16(0x40 + idx / 2) | (idx % 2 == 1 ? 0x8000 : 0)
    return [0x00, hfAmp | 0x01, 0x40 | UInt8((lfAmp >> 8) & 0x80), UInt8(lfAmp & 0xFF)]
}
var same = true, safe = true
for i in 0...100 {
    let l = Double(i) / 100
    if ProControllerHID.encode(l, sharp: 0.5) != oldEncode(l) { same = false }
    for s in [0.0, 0.25, 0.75, 1.0] {
        let b = ProControllerHID.encode(l, sharp: s)
        if (b[1] & 0xFE) > 0xC8 { safe = false }          // amplitude cap
    }
}
check(same, "HD rumble at sharpness 0.5 is byte-identical to the old encoder")
check(safe, "HD rumble amplitude never exceeds safe max 0xC8")
func decode(_ b: [UInt8]) -> (hf: Double, lf: Double) {
    let hfCode = Int(b[0]) | (Int(b[1] & 0x01) << 8)
    let lfCode = Int(b[2] & 0x7F)
    return (10 * pow(2, Double(hfCode / 4 + 0x60) / 32), 10 * pow(2, Double(lfCode + 0x40) / 32))
}
let lo = decode(ProControllerHID.encode(0.8, sharp: 0)), hi = decode(ProControllerHID.encode(0.8, sharp: 1))
print(String(format: "     freq sharp0: hf %.0f lf %.0f | sharp1: hf %.0f lf %.0f", lo.hf, lo.lf, hi.hf, hi.lf))
check(abs(lo.hf - 250) < 6 && abs(hi.hf - 390) < 9 && abs(lo.lf - 100) < 3 && abs(hi.lf - 220) < 5, "HD rumble frequency follows sharpness")

// 2. Audio analyzer with synthetic audio.
let fs = 48000.0
func run(_ seconds: Double, _ gen: (Int) -> (Float, Float), settings: Settings = Settings()) -> (onsets: [Onset], levels: [Double], sharp: [Double]) {
    let a = AudioAnalyzer(); a.reset(sampleRate: fs)
    var on: [Onset] = [], lv: [Double] = [], sh: [Double] = []
    a.onOnset = { on.append($0) }
    a.onLevels = { l, r, s in lv.append(max(l, r)); sh.append(s) }
    let total = Int(seconds * fs); var pos = 0
    while pos < total {
        let n = min(1024, total - pos); let base = pos
        a.process(count: n, settings: settings) { gen(base + $0) }
        pos += n
    }
    return (on, lv, sh)
}
let silence = run(1) { _ in (0, 0) }
check(silence.onsets.isEmpty && (silence.levels.max() ?? 0) == 0, "silence -> no onsets, no rumble")

// 60 Hz bursts (40 ms) every 400 ms = 5 per 2 s
var rng = SystemRandomNumberGenerator()
let bursts = run(2) { i in
    let t = Double(i) / fs, ph = (t + 0.2).truncatingRemainder(dividingBy: 0.4)
    let v = ph < 0.04 ? Float(0.6 * sin(2 * .pi * 60 * t)) : 0
    return (v, v) }
check(bursts.onsets.count == 5, "5 bass bursts -> \(bursts.onsets.count) onsets")
check(bursts.onsets.allSatisfy { $0.bassRatio > 0.4 }, "bass bursts have high bassRatio (\(bursts.onsets.map { String(format: "%.2f", $0.bassRatio) }))")

// White-noise bursts: bright
let noise = run(2) { i in
    let t = Double(i) / fs, ph = (t + 0.2).truncatingRemainder(dividingBy: 0.4)
    let v = ph < 0.03 ? Float.random(in: -0.5...0.5, using: &rng) : 0
    return (v, v) }
check(noise.onsets.count == 5, "5 noise bursts -> \(noise.onsets.count) onsets")
let nb = noise.onsets.map(\.brightness).reduce(0, +) / Double(max(1, noise.onsets.count))
let bb = bursts.onsets.map(\.brightness).reduce(0, +) / Double(max(1, bursts.onsets.count))
print("     noise bassRatio", noise.onsets.map { String(format: "%.2f", $0.bassRatio) }); check(nb > bb + 0.3, String(format: "noise brighter than bass (%.2f vs %.2f)", nb, bb))

// Pan: burst only on right channel
let right = run(1) { i in
    let t = Double(i) / fs, ph = (t + 0.2).truncatingRemainder(dividingBy: 0.4)
    let v = ph < 0.03 ? Float(0.6 * sin(2 * .pi * 60 * t)) : 0
    return (0, v) }
check(right.onsets.first.map { $0.pan > 0.9 } ?? false, "right-only hit pans right")

// Steady 50 Hz tone with "hits only": rumble fades out; without it, stays
let tone: (Int) -> (Float, Float) = { i in let v = Float(0.4 * sin(2 * .pi * 50 * Double(i) / fs)); return (v, v) }
var s1 = Settings(); s1.impact = true
var s2 = Settings(); s2.impact = false
let t1 = run(3, tone, settings: s1), t2 = run(3, tone, settings: s2)
check((t1.levels.last ?? 1) < 0.05, String(format: "steady engine tone fades with hits-only (%.3f)", t1.levels.last ?? -1))
check((t2.levels.last ?? 0) > 0.5, String(format: "steady tone keeps rumbling without hits-only (%.3f)", t2.levels.last ?? -1))
check(t1.onsets.count <= 1, "steady engine tone -> no repeated hits (\(t1.onsets.count))")

// Fast repeated shots (every 100 ms, machine gun) all detected
let mg = run(1) { i in
    let t = Double(i) / fs, ph = (t + 0.05).truncatingRemainder(dividingBy: 0.1)
    let v = ph < 0.015 ? Float.random(in: -0.6...0.6, using: &rng) : 0
    return (v, v) }
check(mg.onsets.count >= 9, "machine-gun bursts every 100 ms -> \(mg.onsets.count) onsets (want ≥9)")

// 3. Perception curve
check(Perception.shape(0.1, curve: 0.7) > 0.15 && Perception.shape(1, curve: 0.7) < 0.95 && Perception.shape(0, curve: 0.7) == 0,
      "curve boosts quiet, leaves headroom at top")

// 4. Patterns
let g = HapticPattern.gunshot
check(g.value(at: 0).amp == 1 && g.value(at: 0.2).amp == 0 && abs(g.duration - 0.13) < 1e-9, "gunshot pattern shape")
let e = HapticPattern.explosion
check(e.value(at: 0.3).amp > 0.2 && e.value(at: 0.3).amp < 0.5 && e.duration < 1, "explosion decays (\(e.value(at: 0.3).amp))")

// 5. Mod events
let srv = EventServer(); var got: [(GameEvent, Double, Double)] = []
srv.onEvent = { ev, _, gain, pan in got.append((ev, gain, pan)) }
srv.handle(#"{"event":"explosion","intensity":0.7,"pan":-0.5}"#.data(using: .utf8)!)
srv.handle(#"{"left":0.2,"right":0.6,"duration":0.3}"#.data(using: .utf8)!)
srv.handle(#"not json"#.data(using: .utf8)!)
srv.handle(#"{"event":"nope"}"#.data(using: .utf8)!)
check(got.count == 2 && got[0].0 == .explosion && got[0].1 == 0.7 && got[1].0 == .custom && got[1].2 > 0, "mod event JSON parsing")

// 6. Sound classifier runs with 0.5 s windows and produces results quickly
let det = EventDetector()
let fmt = AVAudioFormat(standardFormatWithSampleRate: fs, channels: 1)!
var err: String?
det.onError = { err = $0 }
for _ in 0..<60 {   // ~1.3 s of noise
    let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1024)!
    for i in 0..<1024 { b.floatChannelData![0][i] = Float.random(in: -0.3...0.3) }
    b.frameLength = 1024
    det.feed(b)
}
Thread.sleep(forTimeInterval: 1.5)
let ctx = det.context()
print("     classifier context:", ctx.filter { $0.value > 0.01 }.map { "\($0.key)=\(String(format: "%.2f", $0.value))" })
check(err == nil, "classifier initialised (\(err ?? "ok"))")
var st = Settings()
let o = Onset(strength: 0.9, bassRatio: 0.8, brightness: 0.1, pan: 0)
print("     big bass onset classified as:", det.classify(o, st).map(\.rawValue) ?? "ignored")
det.input.update(fire: true)
check(det.classify(Onset(strength: 0.5, bassRatio: 0.3, brightness: 0.5, pan: 0), st) == .gunshot, "trigger pull + onset -> gunshot")
st.useTriggers = false
check(det.classify(Onset(strength: 0.5, bassRatio: 0.3, brightness: 0.5, pan: 0), st) != .gunshot || ctx[.gun]! > 0.25, "trigger ignored when disabled")

// 7. Screen fusion: a bright flash just before a bassy hit makes it an explosion.
var sf = Settings(); sf.useTriggers = false
let det2 = EventDetector()
_ = det2.noteFlash(0.8)
check(det2.classify(Onset(strength: 0.5, bassRatio: 0.45, brightness: 0.2, pan: 0), sf) == .explosion, "flash + bass hit -> explosion")
sf.screenFX = false
let det3 = EventDetector(); _ = det3.noteFlash(0.8)
check(det3.classify(Onset(strength: 0.5, bassRatio: 0.45, brightness: 0.2, pan: 0), sf) == .hit, "flash ignored when screen effects off")
let det4 = EventDetector(); _ = det4.classify(Onset(strength: 0.5, bassRatio: 0.45, brightness: 0.2, pan: 0), sf)
check(det4.noteFlash(0.8), "flash right after a hit is reported as confirming it")
check(HapticPattern.heartbeat.duration < 0.85 && HapticPattern.damage.color != nil, "heartbeat fits its 0.85 s period; damage flashes red")

// 8. Controller: button effects + racing engine (no sound needed)
import QuartzCore
let ih = InputHaptics()
var fired: [(InputHaptics.Button, InputHaptics.Effect)] = []
ih.onButton = { fired.append(($0, $1)) }
let map = InputHaptics.mapping(from: ["A": "Surge", "R2": "Recoil", "X": "Rumble while held", "B": "None"])
var pad = InputHaptics.Pad()
pad.pressed = [.a]; ih.update(pad, mapping: map); ih.update(pad, mapping: map)   // held: fires once
pad.pressed = []; ih.update(pad, mapping: map)
pad.pressed = [.b]; ih.update(pad, mapping: map)                                  // "None": nothing
pad.pressed = [.r2]; pad.r2 = 1; ih.update(pad, mapping: map)
check(fired.count == 2 && fired[0] == (.a, .surge) && fired[1] == (.r2, .recoil),
      "buttons fire their effect once per press (\(fired.map { "\($0.0.rawValue)=\($0.1.rawValue)" }))")
check(ih.buttonEffectRecently(), "button effect suppresses a duplicate sound hit right after")
pad = InputHaptics.Pad(); pad.pressed = [.x]; ih.update(pad, mapping: map)
check(ih.heldLevel() == 1, "'Rumble while held' is on while X is held")
pad.pressed = []; ih.update(pad, mapping: map)
check(ih.heldLevel() == 0, "…and off when released")

var now0 = CACurrentMediaTime() + 1
let eng = InputHaptics()
func run(_ secs: Double, _ step: (Double) -> Void = { _ in }) -> (l: Double, r: Double, sharp: Double) {
    var out = (l: 0.0, r: 0.0, sharp: 0.0); var t = 0.0
    while t < secs { now0 += 0.01; t += 0.01; step(t); out = eng.racingFrame(now: now0, engineLevel: 0.5) }
    return out
}
check(run(0.5).l == 0, "no input -> no engine rumble")
pad = InputHaptics.Pad(); pad.r2 = 1; eng.update(pad, mapping: [:]); let full = run(0.6)
pad = InputHaptics.Pad(); eng.update(pad, mapping: [:]); let cruise = run(0.6)
print(String(format: "     engine: full throttle %.2f, hands-off cruise %.2f", full.l, cruise.l))
check(full.l > 0.4 && cruise.l > 0.25, "throttle drives engine; keeps cruising until pause")
pad.stickX = 1; eng.update(pad, mapping: [:]); let turn = run(0.3)
check(turn.l > turn.r, "steering right loads the left (outside) side")
pad = InputHaptics.Pad(); pad.pressed = [.menu]; eng.update(pad, mapping: [:])
pad.pressed = []; eng.update(pad, mapping: [:])
check(run(3).l < 0.02, "Menu/Start button stops the engine")
pad.l2 = 0.8; eng.update(pad, mapping: [:]); pad.l2 = 0; eng.update(pad, mapping: [:])
check(run(1).l > 0.2, "brake/throttle restarts it")
eng.stopDriving(); check(run(4).l < 0.02, "app pause / leaving the game stops it")
let pd = UserDefaults(suiteName: "hb.selftest")!; pd.removePersistentDomain(forName: "hb.selftest")
for (k, v) in Preset.racing.values { pd.set(v, forKey: k) }
check(Preset.matching(pd) == .racing && (Preset.racing.values[Pref.buttonFX] as? [String: String]) == ["A": "Surge"],
      "Racing preset recognised; maps A to nitro surge")
pd.removePersistentDomain(forName: "hb.selftest")

// 9. Events-only (PlayStation style) vs constant rumble, through the real mixer.
func mixRun(eventsOnly: Bool, _ act: (HapticMixer) -> Void) -> Double {
    UserDefaults.standard.set(eventsOnly, forKey: Pref.eventsOnly)
    UserDefaults.standard.set(false, forKey: Pref.playGate)
    PrefCache.shared.reload()
    let m = HapticMixer(rumble: RumbleOutput(), input: InputHaptics(), allowed: { true })
    var peak = 0.0; let lk = NSLock()
    m.onOutput = { v in lk.lock(); peak = max(peak, v); lk.unlock() }
    act(m); Thread.sleep(forTimeInterval: 0.3)
    lk.lock(); defer { lk.unlock() }; return peak
}
let steadyEv = mixRun(eventsOnly: true) { $0.setContinuous(left: 0.8, right: 0.8, sharpness: 0.3) }
let crashEv = mixRun(eventsOnly: true) { $0.play(.impact, gain: 0.8) }
let steadyCo = mixRun(eventsOnly: false) { $0.setContinuous(left: 0.8, right: 0.8, sharpness: 0.3) }
let smallShake = mixRun(eventsOnly: true) { $0.setShake(0.2) }
print(String(format: "     hits-only: steady sound %.2f, crash %.2f, small shake %.2f | constant mode: steady %.2f", steadyEv, crashEv, smallShake, steadyCo))
check(steadyEv == 0 && smallShake == 0 && crashEv > 0.5 && steadyCo > 0.5, "hits-only ignores steady sound and small shake, still plays crashes")
UserDefaults.standard.removeObject(forKey: Pref.eventsOnly); UserDefaults.standard.removeObject(forKey: Pref.playGate)

print(fails == 0 ? "ALL PASSED" : "\(fails) FAILED")
exit(fails == 0 ? 0 : 1)
