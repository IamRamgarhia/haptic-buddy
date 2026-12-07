import Foundation

/// Watches small, scaled-down game frames (~160x90, 30 fps) for things that sound alone can't tell:
///  - **flash**: the whole picture suddenly gets much brighter (explosions, muzzle flash, lightning)
///  - **damage**: red appears around the screen edges (the usual "you got hit" vignette), with direction
///  - **low health**: that red edge stays for more than a second
///  - **camera shake**: the picture jitters back and forth (impacts, earthquakes, rough terrain);
///    smooth camera turns are ignored because only *changes* in movement count
final class ScreenAnalyzer {
    var onFlash: ((Double) -> Void)?             // strength 0...1
    var onDamage: ((Double, Double) -> Void)?    // strength 0...1, pan -1...1
    var onShake: ((Double) -> Void)?             // level 0...1, every frame
    var onLowHealth: ((Bool) -> Void)?

    static let gw = 128, gh = 72                 // analysis grid
    private var luma = [Float](repeating: 0, count: gw * gh)
    private var prev = [Float](repeating: 0, count: gw * gh)
    private var hasPrev = false
    private var lastTime = 0.0

    private var prevMean = 0.0, slowMean = 0.0
    private var slowVig = 0.0, vigSince = -1.0, lowHealth = false
    private var lastFlash = -10.0, lastDamage = -10.0, damageArmed = true
    private var t1 = (0.0, 0.0), t2 = (0.0, 0.0), motionFrames = 0
    private var shakeEnv = 0.0

    func reset() {
        hasPrev = false; lastTime = 0; prevMean = 0; slowMean = 0; slowVig = 0; vigSince = -1
        lastFlash = -10; lastDamage = -10; damageArmed = true; t1 = (0, 0); t2 = (0, 0); motionFrames = 0; shakeEnv = 0
        if lowHealth { lowHealth = false; onLowHealth?(false) }
    }

    /// `base` points at BGRA pixels. `time` in seconds (monotonic).
    func process(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, time: Double) {
        guard width >= 16, height >= 16 else { return }
        let gw = Self.gw, gh = Self.gh
        let dt = lastTime > 0 ? min(0.2, max(0.005, time - lastTime)) : 1.0 / 30
        lastTime = time

        var sum = 0.0
        var redL = 0.0, redR = 0.0, nEdgeL = 0.0, nEdgeR = 0.0, redC = 0.0, nC = 0.0
        let px = base.assumingMemoryBound(to: UInt8.self)
        for gy in 0..<gh {
            let y = min(height - 1, (gy * height + height / 2) / gh)
            let row = px + y * bytesPerRow
            let fy = Double(gy) / Double(gh)
            for gx in 0..<gw {
                // Average a 2x2 patch (less aliasing than single pixels -> steadier motion estimate).
                let x = min(width - 2, (gx * width + width / 2) / gw)
                let p = row + x * 4, q = (y + 1 < height ? row + bytesPerRow : row) + x * 4
                let b = (Double(p[0]) + Double(p[4]) + Double(q[0]) + Double(q[4])) / 1020
                let g = (Double(p[1]) + Double(p[5]) + Double(q[1]) + Double(q[5])) / 1020
                let r = (Double(p[2]) + Double(p[6]) + Double(q[2]) + Double(q[6])) / 1020
                let l = 0.299 * r + 0.587 * g + 0.114 * b
                luma[gy * gw + gx] = Float(l)
                sum += l
                let red = max(0, r - (g + b) * 0.5)
                let fx = Double(gx) / Double(gw)
                if fx < 0.12 || fx >= 0.88 || fy < 0.12 || fy >= 0.88 {
                    if fx < 0.5 { redL += red; nEdgeL += 1 } else { redR += red; nEdgeR += 1 }
                } else if fx > 0.25 && fx < 0.75 && fy > 0.25 && fy < 0.75 {
                    redC += red; nC += 1
                }
            }
        }
        let mean = sum / Double(gw * gh)
        let edgeL = redL / max(1, nEdgeL), edgeR = redR / max(1, nEdgeR)
        let vig = max(0, (edgeL + edgeR) * 0.5 - redC / max(1, nC))

        // Flash: big brightness jump both frame-to-frame and over the recent average.
        if hasPrev, mean - prevMean > 0.10, mean - slowMean > 0.15, time - lastFlash > 0.15 {
            lastFlash = time
            onFlash?(min(1, (mean - slowMean) / 0.4))
        }
        slowMean += (mean - slowMean) * (1 - exp(-dt / 0.5))
        prevMean = mean

        // Damage: red edge vignette rising quickly.
        // Re-arms only once the red has faded, so one lingering vignette = one hit.
        if hasPrev, damageArmed, vig - slowVig > 0.06, time - lastDamage > 0.3 {
            lastDamage = time; damageArmed = false
            onDamage?(min(1, (vig - slowVig) / 0.25), (edgeR - edgeL) / (edgeR + edgeL + 1e-6))
        } else if vig - slowVig < 0.03 || vig < 0.03 {
            damageArmed = true
        }
        slowVig += (vig - slowVig) * (1 - exp(-dt / 1.5))
        // Low health: red edge present for > 1 s.
        if vig > 0.08 { if vigSince < 0 { vigSince = time } } else { vigSince = -1 }
        let low = vigSince >= 0 && time - vigSince > 1.0
        if low != lowHealth { lowHealth = low; onLowHealth?(low) }

        // Camera shake: estimate frame-to-frame translation, then look at its *acceleration*.
        if hasPrev {
            let (dx, dy, err) = translation()
            if err > 0.12 {
                motionFrames = 0                                 // scene cut / menu: forget history
            } else {
                motionFrames += 1
                if motionFrames >= 3 {
                    let ax = dx - 2 * t1.0 + t2.0, ay = dy - 2 * t1.1 + t2.1
                    let acc = (ax * ax + ay * ay).squareRoot()
                    shakeEnv = acc > shakeEnv ? acc : shakeEnv + (acc - shakeEnv) * (1 - exp(-dt / 0.15))
                }
                t2 = t1; t1 = (dx, dy)
            }
        }
        if motionFrames < 3 { shakeEnv *= exp(-dt / 0.15) }
        onShake?(min(1, max(0, (shakeEnv - 0.8) / 6)))

        swap(&luma, &prev)
        hasPrev = true
    }

    /// Best shift (in grid pixels, sub-pixel) of the current frame vs the previous one, plus match error.
    private func translation() -> (Double, Double, Double) {
        let gw = Self.gw, gh = Self.gh, r = 4
        var best = Float.greatestFiniteMagnitude, bx = 0, by = 0
        var sad = [Float](repeating: 0, count: (2 * r + 1) * (2 * r + 1))
        // Compare a centre crop (skips HUD-heavy edges) with stride 2 for speed.
        luma.withUnsafeBufferPointer { cur in
            prev.withUnsafeBufferPointer { old in
                for sy in -r...r {
                    for sx in -r...r {
                        var s: Float = 0, n: Float = 0
                        var y = 10
                        while y < gh - 10 {
                            let rc = y * gw, ro = (y + sy) * gw
                            var x = 12
                            while x < gw - 12 {
                                s += abs(cur[rc + x] - old[ro + x + sx]); n += 1
                                x += 2
                            }
                            y += 2
                        }
                        let v = s / n
                        sad[(sy + r) * (2 * r + 1) + sx + r] = v
                        if v < best { best = v; bx = sx; by = sy }
                    }
                }
            }
        }
        func refine(_ a: Float, _ b: Float, _ c: Float) -> Double {
            let d = Double(a - 2 * b + c)
            return d > 1e-6 ? max(-0.5, min(0.5, 0.5 * Double(a - c) / d)) : 0
        }
        let w = 2 * r + 1
        func at(_ x: Int, _ y: Int) -> Float { sad[(y + r) * w + x + r] }
        let fx = abs(bx) < r ? refine(at(bx - 1, by), at(bx, by), at(bx + 1, by)) : 0
        let fy = abs(by) < r ? refine(at(bx, by - 1), at(bx, by), at(bx, by + 1)) : 0
        // Shift that maps old -> current is the negative of the search offset.
        return (-(Double(bx) + fx), -(Double(by) + fy), Double(best))
    }
}
