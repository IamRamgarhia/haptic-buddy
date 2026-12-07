import Foundation
import Accelerate

/// Hit detector based on multi-band log spectral flux (SuperFlux-style), following the research:
///  - 1024-sample FFT every 256 samples (~5 ms at 48 kHz), log magnitude log(1 + 10|X|) so game
///    volume matters little
///  - 3-bin max filter on the previous frame before differencing: engines and music that slide in
///    pitch don't look like new hits
///  - 3 bands: low 30–150 Hz (thump), mid 150–1500 Hz, high 2–8 kHz (crunch, glass, metal);
///    a hit needs ≥2 bands rising together, one of them low or high (crashes are broadband;
///    engines, speech and music usually aren't)
///  - adaptive threshold: median + k·MAD over the last ~1.2 s, plus a floor; k comes from the
///    Sensitivity slider, context (dialogue/music raises it, shots/explosions lower it) and an
///    automatic loop that keeps busy scenes at a sane number of events
///  - strength relative to the game's own recent big hits (95th percentile over ~20 s)
final class FluxDetector {
    struct Hit {
        let strength: Double    // 0...1 (≈0.5 = a typical big moment for this game)
        let low: Double, mid: Double, high: Double   // share of the rise per band
    }

    /// k multiplier and whether the low band must take part (from the sound classifier).
    var context: () -> (k: Double, needLow: Bool) = { (1, false) }

    private let n = 1024, hop = 256
    private var fs = 48000.0
    private var setup: vDSP_DFT_Setup?
    private var window: [Float]
    private var ring: [Float]            // last n mono samples
    private var ringPos = 0, filled = 0, sinceHop = 0
    private var prevLog: [Float]
    private var hasPrev = false
    private var lowBins = 1...3, midBins = 4...32, highBins = 43...170

    // Adaptive statistics
    private var hist = RingStats(capacity: 225)              // detection value, ~1.2 s
    private var bandHist = [RingStats(capacity: 225), RingStats(capacity: 225), RingStats(capacity: 225)]
    private var longHist = RingStats(capacity: 3800)         // ~20 s, for strength scaling
    private var sinceHit = 1.0, lastStrength = 0.0, lockout = 0.0, hitDb = -100.0

    // Automatic rate control
    private var eventTimes: [Double] = []
    private var clock = 0.0, lastLoud = -100.0, lastAdjust = 0.0
    private(set) var autoK = 1.0

    init() {
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        ring = [Float](repeating: 0, count: n)
        prevLog = [Float](repeating: 0, count: n / 2)
        setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(n), .FORWARD)
    }

    deinit { if let s = setup { vDSP_DFT_DestroySetup(s) } }

    func reset(sampleRate: Double) {
        fs = sampleRate
        let bw = fs / Double(n)
        func bin(_ hz: Double) -> Int { max(1, min(n / 2 - 1, Int((hz / bw).rounded()))) }
        lowBins = bin(30)...max(bin(30), bin(150))
        midBins = (bin(150) + 1)...bin(1500)
        highBins = bin(2000)...bin(8000)
        ring = [Float](repeating: 0, count: n); ringPos = 0; filled = 0; sinceHop = 0
        prevLog = [Float](repeating: 0, count: n / 2); hasPrev = false
        hist.clear(); longHist.clear(); for i in 0..<3 { bandHist[i].clear() }
        sinceHit = 1; lastStrength = 0; lockout = 0
        eventTimes = []; clock = 0; lastLoud = -100; lastAdjust = 0
        // autoK is kept on purpose: it's learned per game and survives restarts of capture.
    }

    func resetAuto() { autoK = 1 }

    /// Feed one mono sample. Returns a hit when one is detected on this sample's hop.
    /// `k` = base threshold multiplier from the Sensitivity slider (≈5 few … ≈2 many).
    @inline(__always)
    func push(_ x: Float, baseK: Double) -> Hit? {
        ring[ringPos] = x
        ringPos = (ringPos + 1) % n
        filled = min(n, filled + 1)
        sinceHop += 1
        guard sinceHop >= hop, filled == n else { return nil }
        sinceHop = 0
        return frame(baseK: baseK)
    }

    private func frame(baseK: Double) -> Hit? {
        let dt = Double(hop) / fs
        clock += dt; sinceHit += dt; lockout = max(0, lockout - dt)

        // Windowed frame in time order -> split even/odd for the real DFT.
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        var energy: Float = 0
        for i in 0..<(n / 2) {
            let a = ring[(ringPos + 2 * i) % n], b = ring[(ringPos + 2 * i + 1) % n]
            energy += a * a + b * b
            re[i] = a * window[2 * i]; im[i] = b * window[2 * i + 1]
        }
        var or = [Float](repeating: 0, count: n / 2), oi = [Float](repeating: 0, count: n / 2)
        guard let setup = setup else { return nil }
        vDSP_DFT_Execute(setup, re, im, &or, &oi)

        var logMag = [Float](repeating: 0, count: n / 2)
        for k in 1..<(n / 2) {
            let m = (or[k] * or[k] + oi[k] * oi[k]).squareRoot() / Float(n / 2)
            logMag[k] = log1pf(10 * m)
        }
        let rmsDb = 10 * log10(max(1e-12, Double(energy) / Double(n)))
        if rmsDb > -50 { lastLoud = clock }
        // Lockout only covers a crash's continuing debris: once the sound drops away (gaps between
        // gunshots), the next hit is free to fire.
        if lockout > 0 && rmsDb < hitDb - 12 { lockout = 0 }

        defer { prevLog = logMag; hasPrev = true }
        guard hasPrev else { return nil }

        // SuperFlux: positive difference vs. 3-bin max-filtered previous frame, mean per band.
        func band(_ r: ClosedRange<Int>) -> Double {
            var s: Float = 0
            for k in r {
                let p = max(prevLog[max(1, k - 1)], prevLog[k], prevLog[min(n / 2 - 1, k + 1)])
                s += max(0, logMag[k] - p)
            }
            return Double(s) / Double(r.count)
        }
        let b = [band(lowBins), band(midBins), band(highBins)]
        let d = b[0] + b[1] + b[2]

        let ctx = context()
        let k = baseK * ctx.k * autoK
        let (med, mad) = hist.medianMAD()
        let threshold = med + k * max(mad, 0.002) + 0.01
        var active = [Bool](repeating: false, count: 3)
        for i in 0..<3 {
            let (bm, bd) = bandHist[i].medianMAD()
            active[i] = b[i] > bm + 2 * max(bd, 0.002) + 0.004
        }
        hist.add(d); for i in 0..<3 { bandHist[i].add(b[i]) }
        longHist.add(d)
        adjustRate()

        let broadband = active.filter { $0 }.count >= 2 && (active[0] || active[2])
        guard rmsDb > -55, d > threshold, broadband, !ctx.needLow || active[0], sinceHit > 0.05 else { return nil }

        let p95 = max(longHist.count > 600 ? longHist.percentile(0.95) : threshold * 1.5, 0.02)
        let strength = min(1, 0.5 * (d / p95).squareRoot())
        // After a big crash, debris can only make it stronger, not start a new hit (no machine-gun).
        if lockout > 0 && strength < lastStrength * 1.2 { return nil }
        sinceHit = 0
        lastStrength = strength
        hitDb = rmsDb
        if strength > 0.6 { lockout = 0.2 }
        eventTimes.append(clock)
        let total = max(1e-9, d)
        return Hit(strength: strength, low: b[0] / total, mid: b[1] / total, high: b[2] / total)
    }

    /// Keep busy scenes at ≤ ~2.5 hits/s; slowly get more sensitive if nothing fires for a minute.
    private func adjustRate() {
        guard clock - lastAdjust >= 1 else { return }
        lastAdjust = clock
        eventTimes.removeAll { clock - $0 > 60 }
        let recent = eventTimes.filter { clock - $0 <= 10 }.count
        if recent > 25 { autoK = min(2.0, autoK * 1.15) }
        else if eventTimes.isEmpty && clock - lastLoud < 1 && clock > 60 { autoK = max(0.7, autoK * 0.97) }
    }
}

/// Fixed-size history with median / MAD / percentile.
struct RingStats {
    private var buf: [Double]
    private var pos = 0
    private(set) var count = 0
    init(capacity: Int) { buf = [Double](repeating: 0, count: capacity) }

    mutating func clear() { pos = 0; count = 0 }
    mutating func add(_ v: Double) { buf[pos] = v; pos = (pos + 1) % buf.count; count = min(buf.count, count + 1) }

    func medianMAD() -> (Double, Double) {
        guard count > 8 else { return (0, 0.01) }
        let s = Array(buf[0..<count]).sorted()
        let med = s[count / 2]
        let dev = s.map { abs($0 - med) }.sorted()
        return (med, dev[count / 2])
    }

    func percentile(_ p: Double) -> Double {
        guard count > 0 else { return 0 }
        let s = Array(buf[0..<count]).sorted()
        return s[min(count - 1, Int(Double(count - 1) * p))]
    }
}
