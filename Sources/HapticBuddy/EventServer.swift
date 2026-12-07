import Foundation
import Network

/// Lets game mods, scripts or telemetry bridges trigger vibration directly.
/// Listens on UDP 127.0.0.1:47800 (this Mac only). One JSON object per packet, e.g.
///   {"event":"explosion","intensity":0.8,"pan":-0.3}
///   {"event":"gunshot"}
///   {"left":0.6,"right":0.2,"duration":0.25,"sharpness":0.3}
/// Event names: gunshot, explosion, impact, glass, footstep, swing, hit.
final class EventServer {
    static let port: UInt16 = 47800

    /// pattern, gain, pan
    var onEvent: ((GameEvent, HapticPattern, Double, Double) -> Void)?
    var onStatus: ((String) -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "HapticBuddy.events")

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.udp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1",
                                                     port: NWEndpoint.Port(rawValue: Self.port)!)
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] st in
                if case .failed(let e) = st { self?.onStatus?("Mod events off: \(e.localizedDescription)") }
                if case .ready = st { self?.onStatus?("Listening for mod events on UDP 127.0.0.1:\(Self.port)") }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            onStatus?("Mod events off: \(error.localizedDescription)")
        }
    }

    func stop() { listener?.cancel(); listener = nil }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, err in
            if let d = data { self?.handle(d) }
            if err == nil { self?.receive(c) } else { c.cancel() }
        }
    }

    func handle(_ data: Data) {
        guard data.count < 4096,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let gain = (o["intensity"] as? Double) ?? 1
        let pan = (o["pan"] as? Double) ?? 0
        if let name = (o["event"] as? String)?.lowercased() {
            let map: [String: GameEvent] = ["gunshot": .gunshot, "shot": .gunshot, "explosion": .explosion,
                                            "impact": .impact, "crash": .impact, "glass": .glass,
                                            "footstep": .footstep, "swing": .whoosh, "hit": .hit]
            guard let e = map[name] else { return }
            onEvent?(e, HapticPattern.forEvent(e, onset: nil), gain, pan)
        } else if o["left"] != nil || o["right"] != nil {
            let l = (o["left"] as? Double) ?? 0, r = (o["right"] as? Double) ?? 0
            let m = max(l, r)
            guard m > 0 else { return }
            let p = HapticPattern.custom(duration: (o["duration"] as? Double) ?? 0.2,
                                         sharp: (o["sharpness"] as? Double) ?? 0.5)
            onEvent?(.custom, p, m, (r - l) / (l + r))
        }
    }
}
