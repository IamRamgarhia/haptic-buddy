import Foundation
import IOKit
import IOKit.hid

/// Direct HD Rumble for Nintendo Switch controllers (Pro Controller 057E:2009, Joy-Con L 2006 / R 2007)
/// via raw HID output reports. macOS's GameController framework exposes no haptics for these pads.
///
/// Protocol: report 0x01 + subcommand 0x48 enables vibration; report 0x10 carries 2x4 bytes of HD rumble
/// (left, right), and must be re-sent regularly or the motors stop. Packets are paced to ≥20 ms (USB)
/// / ≥30 ms (Bluetooth): faster than ~25 ms is known to make the controller drop the connection.
final class ProControllerHID {
    private static let products: [Int: String] = [0x2009: "Pro Controller", 0x2006: "Joy-Con (L)",
                                                  0x2007: "Joy-Con (R)"]

    private final class Pad {
        let device: IOHIDDevice
        let product: Int
        let interval: Double
        var goodSize: Int?
        var nextSend = 0.0
        var lastWasZero = true
        init(_ d: IOHIDDevice, product: Int, bluetooth: Bool) {
            device = d; self.product = product; interval = bluetooth ? 0.030 : 0.020
        }
    }

    private var manager: IOHIDManager?
    private var pads: [Pad] = []
    private var counter: UInt8 = 0
    private let queue = DispatchQueue(label: "HapticBuddy.hid", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var left = 0.0, right = 0.0, sharp = 0.5
    private var _status = ""
    var status: String { lock.lock(); defer { lock.unlock() }; return _status }
    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return !pads.isEmpty }

    private func setStatus(_ s: String) { lock.lock(); _status = s; lock.unlock() }

    // MARK: connect / disconnect

    @discardableResult
    func connect() -> Bool {
        disconnect()
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match = Self.products.keys.map { [kIOHIDVendorIDKey: 0x057E, kIOHIDProductIDKey: $0] as [String: Any] }
        IOHIDManagerSetDeviceMatchingMultiple(mgr, match as CFArray)
        let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        if r != kIOReturnSuccess {
            if UInt32(bitPattern: r) == 0xe00002e2 {
                setStatus("macOS blocked HID access. Allow HapticBuddy in System Settings > Privacy & Security > Input Monitoring, then reopen the app.")
            } else {
                setStatus(String(format: "Could not open HID (0x%08x).", UInt32(bitPattern: r)))
            }
            return false
        }
        let devs = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>) ?? []
        var opened: [Pad] = []
        var lastErr: IOReturn = kIOReturnSuccess
        for dev in devs {
            let o = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            guard o == kIOReturnSuccess else { lastErr = o; continue }
            let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int) ?? 0
            let transport = (IOHIDDeviceGetProperty(dev, kIOHIDTransportKey as CFString) as? String) ?? ""
            let pad = Pad(dev, product: pid, bluetooth: transport.lowercased().contains("bluetooth"))
            // Enable vibration (subcommand 0x48), then confirm a rumble packet is accepted.
            let enable = send(pad, reportID: 0x01, payload: [nextCounter()] + neutral + neutral + [0x48, 0x01])
            let probe = send(pad, reportID: 0x10, payload: [nextCounter()] + neutral + neutral)
            if enable != kIOReturnSuccess && probe != kIOReturnSuccess {
                lastErr = probe
                IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
                continue
            }
            opened.append(pad)
        }
        guard !opened.isEmpty else {
            if devs.isEmpty {
                setStatus("No Switch controller found over HID.")
            } else {
                setStatus(String(format: "Could not open the controller (0x%08x). Another app may hold it.",
                                 UInt32(bitPattern: lastErr)))
            }
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            return false
        }
        manager = mgr
        lock.lock(); pads = opened; lock.unlock()
        let names = opened.map { Self.products[$0.product] ?? "Switch pad" }.joined(separator: " + ")
        setStatus("Direct HD Rumble active on \(names).")
        startTimer()
        return true
    }

    func disconnect() {
        timer?.cancel(); timer = nil
        lock.lock(); let old = pads; pads = []; left = 0; right = 0; lock.unlock()
        for p in old {
            _ = send(p, reportID: 0x10, payload: [nextCounter()] + neutral + neutral)
            IOHIDDeviceClose(p.device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        if let m = manager { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)) }
        manager = nil
    }

    // MARK: levels

    func set(left l: Double, right r: Double, sharpness s: Double = 0.5) {
        lock.lock()
        left = min(1, max(0, l)); right = min(1, max(0, r)); sharp = min(1, max(0, s))
        lock.unlock()
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        lock.lock(); let l = left, r = right, s = sharp, list = pads; lock.unlock()
        let now = ProcessInfo.processInfo.systemUptime
        let hasL = list.contains { $0.product == 0x2006 }, hasR = list.contains { $0.product == 0x2007 }
        for p in list where now >= p.nextSend {
            // A Joy-Con pair splits left/right; a single Joy-Con gets the stronger side.
            var pl = l, pr = r
            if p.product == 0x2006 { pl = hasR ? l : max(l, r); pr = pl }
            if p.product == 0x2007 { pr = hasL ? r : max(l, r); pl = pr }
            let zero = pl == 0 && pr == 0
            if zero && p.lastWasZero { continue }
            p.lastWasZero = zero
            p.nextSend = now + p.interval
            let rc = send(p, reportID: 0x10, payload: [nextCounter()] + Self.encode(pl, sharp: s) + Self.encode(pr, sharp: s))
            if rc != kIOReturnSuccess {
                setStatus(String(format: "Rumble write failed (0x%08x).", UInt32(bitPattern: rc)))
            }
        }
    }

    // MARK: encoding

    private let neutral: [UInt8] = [0x00, 0x01, 0x40, 0x40]

    /// level 0...1 + sharpness 0...1 -> 4 bytes of HD rumble.
    /// Frequencies stay in the skin's sensitive range: low band 100–220 Hz, high band 250–390 Hz
    /// (sharpness 0.5 = 160 / 320 Hz). Amplitude is capped at the safe maximum (HA 0xC8).
    static func encode(_ level: Double, sharp: Double = 0.5) -> [UInt8] {
        if level <= 0.01 { return [0x00, 0x01, 0x40, 0x40] }
        let s = min(1, max(0, sharp))
        let hf = 250 + 140 * s, lf = 100 + 120 * s
        let hfCode = UInt16((Int((32 * log2(hf / 10)).rounded()) - 0x60) * 4)
        let lfCode = UInt8(Int((32 * log2(lf / 10)).rounded()) - 0x40)
        let idx = min(100, max(0, Int((25 + level * 75).rounded())))   // floor so small values are still felt
        let hfAmp = UInt8(idx * 2)                                        // 0...200, even
        let lfAmp = UInt16(0x40 + idx / 2) | (idx % 2 == 1 ? 0x8000 : 0)
        return [UInt8(hfCode & 0xFF), hfAmp | UInt8(hfCode >> 8),
                lfCode | UInt8((lfAmp >> 8) & 0x80), UInt8(lfAmp & 0xFF)]
    }

    private func nextCounter() -> UInt8 {
        lock.lock(); defer { lock.unlock() }
        counter = (counter &+ 1) & 0x0F
        return counter
    }

    // MARK: sending

    private func send(_ p: Pad, reportID: UInt8, payload: [UInt8]) -> IOReturn {
        let packet = [reportID] + payload
        let sizes: [Int] = p.goodSize.map { [$0] } ?? [49, 64, packet.count]
        var last: IOReturn = kIOReturnError
        for size in sizes {
            var buf = packet
            if size > buf.count { buf += [UInt8](repeating: 0, count: size - buf.count) }
            last = buf.withUnsafeBufferPointer {
                IOHIDDeviceSetReport(p.device, kIOHIDReportTypeOutput, CFIndex(reportID), $0.baseAddress!, buf.count)
            }
            if last == kIOReturnSuccess { p.goodSize = size; return last }
        }
        return last
    }
}
