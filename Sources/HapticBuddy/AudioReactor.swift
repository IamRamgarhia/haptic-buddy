import Foundation
import AppKit
import ScreenCaptureKit
import CoreMedia
import AVFoundation
import QuartzCore

/// A sudden jump in loudness: a shot, hit, explosion, footstep...
struct Onset {
    let strength: Double   // 0...1
    let bassRatio: Double  // 0...1, how much of the hit is low frequency
    let brightness: Double // 0...1, how much is high frequency
    let pan: Double        // -1 (left) ... 1 (right)
}

/// Pure DSP: turns stereo samples into a continuous rumble level plus discrete onsets.
/// Processes in 256-sample blocks (~5 ms) so reactions don't wait for whole capture buffers.
final class AudioAnalyzer {
    var onLevels: ((Double, Double, Double) -> Void)?   // left, right, sharpness
    var onOnset: ((Onset) -> Void)?

    private(set) var sampleRate = 48000.0
    private let blockSize = 256

    // Filters
    private var bass1L = 0.0, bass2L = 0.0, bass1R = 0.0, bass2R = 0.0   // 2-pole low-pass (12 dB/oct)
    private var mid1L = 0.0, mid1R = 0.0                                 // 2 kHz low-pass, highs = x - mid
    // Block accumulators
    private var n = 0
    private var aBassL = 0.0, aBassR = 0.0, aFullL = 0.0, aFullR = 0.0, aHigh = 0.0
    // Continuous envelope
    private var envL = 0.0, envR = 0.0, baseL = 0.0, baseR = 0.0, sharp = 0.5
    // Hit detector (multi-band spectral flux) + last measured left/right balance for panning
    let flux = FluxDetector()
    private var eL = 0.0, eR = 0.0   // ~10 ms energy per side, for panning hits

    func reset(sampleRate fs: Double) {
        sampleRate = fs
        bass1L = 0; bass2L = 0; bass1R = 0; bass2R = 0; mid1L = 0; mid1R = 0
        n = 0; aBassL = 0; aBassR = 0; aFullL = 0; aFullR = 0; aHigh = 0
        envL = 0; envR = 0; baseL = 0; baseR = 0; sharp = 0.5
        flux.reset(sampleRate: fs); eL = 0; eR = 0
    }

    /// Feed `count` stereo frames. `settings` is read once per call.
    func process(count: Int, settings s: Settings, sample: (Int) -> (Float, Float)) {
        let fs = sampleRate
        let aBass = 1 - exp(-2 * Double.pi * s.cutoff / fs)
        let aMid = 1 - exp(-2 * Double.pi * 2000 / fs)
        let baseK = s.hitK
        let aPan = 1 - exp(-1 / (0.01 * fs))
        for i in 0..<count {
            let (fl, fr) = sample(i)
            let xl = Double(fl), xr = Double(fr)
            bass1L += aBass * (xl - bass1L); bass2L += aBass * (bass1L - bass2L)
            bass1R += aBass * (xr - bass1R); bass2R += aBass * (bass1R - bass2R)
            mid1L += aMid * (xl - mid1L); mid1R += aMid * (xr - mid1R)
            let hl = xl - mid1L, hr = xr - mid1R
            aBassL += bass2L * bass2L; aBassR += bass2R * bass2R
            aFullL += xl * xl; aFullR += xr * xr
            aHigh += (hl * hl + hr * hr) * 0.5
            n += 1
            eL += aPan * (xl * xl - eL); eR += aPan * (xr * xr - eR)
            if let h = flux.push(Float((xl + xr) * 0.5), baseK: baseK) {
                let l = eL.squareRoot(), r = eR.squareRoot()
                onOnset?(Onset(strength: h.strength, bassRatio: h.low, brightness: h.high,
                               pan: s.stereo ? (r - l) / (r + l + 1e-9) : 0))
            }
            if n >= blockSize { block(s) }
        }
    }

    private func block(_ s: Settings) {
        let c = Double(n)
        let bassL = sqrt(aBassL / c), bassR = sqrt(aBassR / c)
        let fullL = sqrt(aFullL / c), fullR = sqrt(aFullR / c)
        let high = sqrt(aHigh / c)
        let dt = c / sampleRate
        n = 0; aBassL = 0; aBassR = 0; aFullL = 0; aFullR = 0; aHigh = 0

        // --- Continuous layer ---
        let inL = s.bassOnly ? bassL : fullL, inR = s.bassOnly ? bassR : fullR
        let atk = max(1, s.attack) / 1000, rel = max(1, s.release) / 1000
        func follow(_ env: inout Double, _ x: Double) {
            env += (x - env) * (1 - exp(-dt / (x > env ? atk : rel)))
        }
        follow(&envL, inL); follow(&envR, inR)
        let bk = 1 - exp(-dt / (max(100, s.baseline) / 1000))
        baseL += (inL - baseL) * bk; baseR += (inR - baseR) * bk

        func level(_ e: Double, _ b: Double) -> Double {
            let x = s.impact ? max(0, e - b * 1.2) : e
            return Perception.shape(min(1, max(0, x - s.threshold) * s.sensitivity * s.detectionGain * 10), curve: s.curve)
        }
        var l = level(envL, baseL), r = level(envR, baseR)
        if !s.stereo { let m = max(l, r); l = m; r = m }

        // Sharpness follows how bright the sound is (high vs total energy), smoothed ~60 ms.
        let full = (fullL + fullR) * 0.5
        let bright = full > 1e-5 ? min(1, high / full) : 0
        let target = 0.25 + bright * 0.6
        sharp += (target - sharp) * (1 - exp(-dt / 0.06))
        onLevels?(l, r, sharp)

    }
}

/// Perceptual mapping from the research: skin has a narrow dynamic range, so boost quiet
/// parts (power curve) and soft-compress the top to keep headroom for big hits.
enum Perception {
    static func shape(_ x: Double, curve: Double) -> Double {
        guard x > 0 else { return 0 }
        var y = pow(min(1, x), max(0.3, min(1.5, curve)))
        if y > 0.6 { y = 0.6 + (y - 0.6) / 3 * 2.2 }   // ~3:1-ish soft knee, still reaches ~0.9
        return min(1, y)
    }
}

/// Captures one app's (or all) audio with ScreenCaptureKit and runs `AudioAnalyzer` on it.
final class AudioReactor: NSObject, SCStreamOutput, SCStreamDelegate {
    var onLevels: ((Double, Double, Double) -> Void)? {
        get { analyzer.onLevels } set { analyzer.onLevels = newValue }
    }
    var onOnset: ((Onset) -> Void)? {
        get { analyzer.onOnset } set { analyzer.onOnset = newValue }
    }
    /// The hit detector (to plug in context and read its auto-calibration).
    var flux: FluxDetector { analyzer.flux }
    var onAudio: ((AVAudioPCMBuffer) -> Void)?   // mono copy, for the sound classifier
    var onMeter: ((Double) -> Void)?
    /// Raw game loudness in dBFS (about 4x per second), to show whether any sound arrives at all.
    var onInputLevel: ((Double) -> Void)?
    private var inSum = 0.0, inN = 0
    /// message, and whether it was a permission/setup problem (true) or the game just went away (false)
    var onError: ((String, Bool) -> Void)?

    /// Game-picture analysis (flashes, damage, shake). Callbacks run on the video queue.
    let screen = ScreenAnalyzer()

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "HapticBuddy.audio", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "HapticBuddy.video", qos: .userInitiated)
    private var watchingScreen = false
    private let analyzer = AudioAnalyzer()
    private var monoFormat: AVAudioFormat?

    var isRunning: Bool { stream != nil }

    struct AppChoice: Identifiable, Hashable { let id: String; let name: String }

    /// Running apps that can be captured individually. `permitted` is false when macOS refused
    /// (Screen & System Audio Recording not allowed); the list then falls back to open apps.
    static func listApps() async -> (apps: [AppChoice], permitted: Bool) {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false) else {
            let me = Bundle.main.bundleIdentifier
            let open = await MainActor.run {
                NSWorkspace.shared.runningApplications
                    .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != me }
                    .compactMap { a in a.bundleIdentifier.map { AppChoice(id: $0, name: a.localizedName ?? $0) } }
            }
            var seen = Set<String>()
            return (open.filter { seen.insert($0.id).inserted }
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, false)
        }
        let me = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        let list = content.applications
            .filter { !$0.bundleIdentifier.isEmpty && !$0.applicationName.isEmpty
                && $0.bundleIdentifier != me && seen.insert($0.bundleIdentifier).inserted }
            .map { AppChoice(id: $0.bundleIdentifier, name: $0.applicationName) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return (list, true)
    }

    /// targetBundleID nil/empty = all system audio; otherwise only that app's audio.
    @discardableResult
    func start(targetBundleID: String?, watchScreen: Bool = false) async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: false)
            guard var display = content.displays.first else {
                onError?("No display found", true); return false
            }
            let filter: SCContentFilter
            var gameRect: CGRect?
            if let id = targetBundleID, !id.isEmpty {
                guard let app = content.applications.first(where: { $0.bundleIdentifier == id }) else {
                    onError?("Waiting for the game to start…", false)
                    return false
                }
                // The game's biggest visible window decides which display to use and what area to watch.
                let win = content.windows
                    .filter { $0.owningApplication?.bundleIdentifier == id && $0.isOnScreen
                        && $0.frame.width >= 200 && $0.frame.height >= 150 }
                    .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                if let w = win {
                    let center = CGPoint(x: w.frame.midX, y: w.frame.midY)
                    if let d = content.displays.first(where: { $0.frame.contains(center) }) { display = d }
                    let r = w.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                        .intersection(CGRect(origin: .zero, size: display.frame.size))
                    if !r.isNull, r.width < display.frame.width * 0.98 || r.height < display.frame.height * 0.98 {
                        gameRect = r
                    }
                }
                filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
            } else {
                filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            }
            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true
            cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = 48000
            cfg.channelCount = 2
            if watchScreen {
                // Tiny frames are enough to see flashes, red edges and shake; the GPU does the scaling.
                let area = gameRect?.size ?? display.frame.size
                cfg.width = 160
                cfg.height = max(60, min(120, Int((160 * area.height / max(1, area.width)) / 2) * 2))
                if let r = gameRect { cfg.sourceRect = r }
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                cfg.queueDepth = 3
            } else {
                cfg.width = 2
                cfg.height = 2
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            }

            queue.sync { analyzer.reset(sampleRate: 48000); monoFormat = nil }
            videoQueue.sync { screen.reset(); watchingScreen = watchScreen }
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try await s.startCapture()
            stream = s
            return true
        } catch {
            onError?("Audio capture failed: \(error.localizedDescription). "
                     + "Allow Screen & System Audio Recording in System Settings > Privacy & Security.", true)
            return false
        }
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        analyzer.onLevels?(0, 0, 0.5)
        videoQueue.sync { screen.reset(); screen.onShake?(0) }
        onMeter?(0)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        analyzer.onLevels?(0, 0, 0.5)
        onError?("Capture stopped: \(error.localizedDescription)", false)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .screen { frame(sb); return }
        guard type == .audio, sb.isValid, sb.numSamples > 0 else { return }
        let s = PrefCache.shared.current

        if let fd = sb.formatDescription,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
           asbd.mSampleRate > 0, asbd.mSampleRate != analyzer.sampleRate {
            analyzer.reset(sampleRate: asbd.mSampleRate); monoFormat = nil
        }
        let wantMono = s.events && onAudio != nil

        try? sb.withAudioBufferList { abl, _ in
            guard abl.count > 0 else { return }
            var l: UnsafePointer<Float>, r: UnsafePointer<Float>
            var stride = 1, frames: Int
            if abl.count >= 2,
               let a = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let b = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                l = UnsafePointer(a); r = UnsafePointer(b)                       // planar
                frames = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
            } else if let a = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                let ch = max(1, Int(abl[0].mNumberChannels))                     // interleaved
                frames = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size / ch
                l = UnsafePointer(a); r = ch >= 2 ? UnsafePointer(a + 1) : UnsafePointer(a)
                stride = ch
            } else { return }
            guard frames > 0 else { return }

            analyzer.process(count: frames, settings: s) { i in (l[i * stride], r[i * stride]) }

            for i in 0..<frames { let v = Double(l[i * stride] + r[i * stride]) * 0.5; inSum += v * v }
            inN += frames
            if inN >= 12000 {
                onInputLevel?(10 * log10(max(1e-12, inSum / Double(inN))))
                inSum = 0; inN = 0
            }

            if wantMono {
                if monoFormat == nil {
                    monoFormat = AVAudioFormat(standardFormatWithSampleRate: analyzer.sampleRate, channels: 1)
                }
                if let fmt = monoFormat,
                   let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)),
                   let out = buf.floatChannelData?[0] {
                    for i in 0..<frames { out[i] = (l[i * stride] + r[i * stride]) * 0.5 }
                    buf.frameLength = AVAudioFrameCount(frames)
                    onAudio?(buf)
                }
            }
        }
    }

    /// Video queue: analyse complete (changed) frames only.
    private func frame(_ sb: CMSampleBuffer) {
        guard watchingScreen, sb.isValid,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer,
              CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        screen.process(base: base, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb),
                       bytesPerRow: CVPixelBufferGetBytesPerRow(pb), time: CACurrentMediaTime())
    }
}
