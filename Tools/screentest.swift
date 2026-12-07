import Foundation
var fails = 0
func check(_ c: Bool, _ m: String) { print((c ? "PASS " : "FAIL ") + m); if !c { fails += 1 } }
let W = 160, H = 90
// Textured world bigger than the frame so we can move a camera over it.
var world = [UInt8](repeating: 0, count: 700 * 500)
var g = SystemRandomNumberGenerator()
for y in 0..<500 { for x in 0..<700 {
    let v = 0.5 + 0.25 * sin(Double(x) * 0.21) * cos(Double(y) * 0.17) + 0.2 * sin(Double(x + 2 * y) * 0.05)
    world[y * 700 + x] = UInt8(max(0, min(255, v * 200 + Double.random(in: 0...20, using: &g)))) } }
func frame(cam: (Double, Double), bright: Double = 0, redEdge: Double = 0, redSide: Int = 0) -> [UInt8] {
    var f = [UInt8](repeating: 255, count: W * H * 4)
    for y in 0..<H { for x in 0..<W {
        // bilinear sample = smooth sub-pixel camera, like a GPU-scaled game frame
        let fx = Double(x) + cam.0 + 100, fy = Double(y) + cam.1 + 100
        let x0 = Int(fx.rounded(.down)), y0 = Int(fy.rounded(.down)), ax = fx - Double(x0), ay = fy - Double(y0)
        func w(_ xx: Int, _ yy: Int) -> Double { Double(world[yy * 700 + xx]) }
        var v = ((w(x0, y0) * (1 - ax) + w(x0 + 1, y0) * ax) * (1 - ay) + (w(x0, y0 + 1) * (1 - ax) + w(x0 + 1, y0 + 1) * ax) * ay) / 255
        v = min(1, v + bright)
        var r = v, gg = v, b = v
        let edge = x < 19 || x >= 141 || y < 11 || y >= 79
        let sideOK = redSide == 0 || (redSide < 0 && x < 80) || (redSide > 0 && x >= 80)
        if edge && sideOK && redEdge > 0 { r = min(1, r * (1 - redEdge) + redEdge); gg *= 1 - redEdge; b *= 1 - redEdge }
        let i = (y * W + x) * 4
        f[i] = UInt8(b * 255); f[i + 1] = UInt8(gg * 255); f[i + 2] = UInt8(r * 255) } }
    return f
}
func run(_ n: Int, _ make: (Int) -> [UInt8]) -> (flash: [Double], dmg: [(Double, Double)], shake: [Double], low: [Bool]) {
    let a = ScreenAnalyzer(); var fl: [Double] = [], dm: [(Double, Double)] = [], sh: [Double] = [], lo: [Bool] = []
    a.onFlash = { fl.append($0) }; a.onDamage = { dm.append(($0, $1)) }; a.onShake = { sh.append($0) }; a.onLowHealth = { lo.append($0) }
    for i in 0..<n { var f = make(i); f.withUnsafeBytes { a.process(base: $0.baseAddress!, width: W, height: H, bytesPerRow: W * 4, time: Double(i) / 30) } }
    return (fl, dm, sh, lo)
}
let still = run(60) { _ in frame(cam: (0, 0)) }
check(still.flash.isEmpty && still.dmg.isEmpty && (still.shake.max() ?? 1) < 0.01, "static scene: nothing")
let flash = run(60) { i in frame(cam: (0, 0), bright: (30...33).contains(i) ? 0.6 : 0) }
check(flash.flash.count == 1 && flash.dmg.isEmpty, "bright flash -> 1 flash (\(flash.flash))")
let hit = run(90) { i in frame(cam: (0, 0), redEdge: (30...40).contains(i) ? 0.6 : 0, redSide: 1) }
check(hit.dmg.count == 1 && (hit.dmg.first?.1 ?? 0) > 0.5, "red right edge -> 1 damage panned right (\(hit.dmg))")
check(hit.low.isEmpty, "short red edge is not low health")
let low = run(90) { i in frame(cam: (0, 0), redEdge: i > 20 ? 0.5 : 0) }
check(low.low == [true], "red edge held >1 s -> low health (\(low.low))")
for (sp, vy) in [(1.5, 0.0), (2.0, 0.7), (0.6, 0.3)] {
  let pan = run(90) { i in frame(cam: (Double(i) * sp, Double(i) * vy)) }
  check((pan.shake.max() ?? 1) < 0.1, String(format: "smooth camera turn %.1f px/frame is not shake (max %.2f)", sp, pan.shake.max() ?? -1)) }
for amp in [0.3, 0.6, 1.0, 2.0] {
  let sh = run(90) { i in frame(cam: (i >= 30 && i < 60 ? (i % 2 == 0 ? amp : -amp) : 0, 0)) }
  print(String(format: "     shake ±%.1f px (of 160) -> level %.2f", amp, sh.shake[35..<60].max() ?? 0)) }
let shake = run(90) { i in frame(cam: (i >= 30 && i < 60 ? (i % 2 == 0 ? 4 : -4) : 0, i >= 30 && i < 60 ? (i % 3 == 0 ? 3 : -2) : 0)) }
let during = shake.shake[35..<60].max() ?? 0, after = shake.shake.last ?? 1
check(during > 0.5 && after < 0.05, String(format: "camera shake detected (%.2f) and fades (%.2f)", during, after))
let cuts = run(60) { i in frame(cam: (Double((i * 37) % 90), Double((i * 53) % 90))) }
check((cuts.shake.max() ?? 1) < 0.3, String(format: "random scene cuts don't count as shake (max %.2f)", cuts.shake.max() ?? -1))
let t0 = Date(); _ = run(300) { _ in frame(cam: (1, 1)) }; print(String(format: "     300 frames (incl. synth) in %.2f s", Date().timeIntervalSince(t0)))
var f = frame(cam: (0, 0)); let a = ScreenAnalyzer(); let t1 = Date()
for i in 0..<300 { f.withUnsafeBytes { a.process(base: $0.baseAddress!, width: W, height: H, bytesPerRow: W * 4, time: Double(i) / 30) } }
print(String(format: "     analysis only: %.2f ms per frame", Date().timeIntervalSince(t1) / 300 * 1000))
print(fails == 0 ? "ALL PASSED" : "\(fails) FAILED"); exit(fails == 0 ? 0 : 1)
