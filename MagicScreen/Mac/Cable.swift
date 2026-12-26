import Foundation
import Network

/// Reaches the iPad app through the USB cable, using the service on every Mac that already talks to plugged-in iPads.
enum Cable {
    struct Device: Equatable {
        let number: Int, serial: String, kind: String
        var android = false, ready = false          // ready: an Android device that already treats this Mac as an accessory
    }
    static let queue = DispatchQueue(label: "magicscreen.cable")

    #if TESTCOPY
    // Pretends that the stand-in is on a cable for as long as this file exists.
    static var pretend: String? { CommandLine.arguments.firstIndex(of: "--cable").map { CommandLine.arguments[$0 + 1] } }
    #endif

    /// The devices that are plugged in, whether or not Magic Screen is open on them. Asks only this Mac, so it is quick and wakes nothing.
    static func list(_ done: @escaping ([Device]) -> Void) {
        #if TESTCOPY
        if let f = pretend { return queue.async { done(FileManager.default.fileExists(atPath: f) ? [Device(number: 1, serial: "test", kind: "iPad")] : []) } }
        #endif
        ask(["MessageType": "ListDevices"]) { c, r in
            c?.cancel()
            done(Android.list() + (r?["DeviceList"] as? [[String: Any]] ?? []).compactMap { d -> Device? in
                guard let p = d["Properties"] as? [String: Any], p["ConnectionType"] as? String == "USB", let n = d["DeviceID"] as? Int else { return nil }
                return Device(number: n, serial: p["SerialNumber"] as? String ?? "\(n)", kind: p["ProductID"] as? Int == 0x12A8 ? "iPhone" : "iPad")
            })
        }
    }

    /// The plugged-in devices on which Magic Screen is open.
    static func find(_ done: @escaping ([Device]) -> Void) {
        list { ids in
            let g = DispatchGroup(); var open: [Device] = []
            // Asking an Android device would open the app on it, so that waits until the person chooses it.
            open = ids.filter(\.android)
            for i in ids where !i.android { g.enter(); knock(i.number) { c in if let c { open.append(i); c.cancel() }; g.leave() } }
            g.notify(queue: queue) { done(open.sorted { $0.serial < $1.serial }) }
        }
    }

    /// On success the connection leads straight to the iPad app.
    static func connect(_ d: Device, _ done: @escaping (Channel?) -> Void) {
        #if TESTCOPY
        if CommandLine.arguments.contains("--accessory") { return queue.async { if let t = SocketTransfers(port: 52932) { CableChannel.meet(t, patience: 6, done) } else { done(nil) } } }
        #endif
        if d.android { Android.connect(d, done) } else { knock(d.number) { done($0.map(NetChannel.init)) } }
    }
    private static func knock(_ device: Int, _ done: @escaping (NWConnection?) -> Void) {
        #if TESTCOPY
        if pretend != nil {
            let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Wire.port)!, using: .tcp)
            c.stateUpdateHandler = { s in
                switch s {
                case .ready: c.stateUpdateHandler = nil; done(c)
                case .waiting, .failed: c.stateUpdateHandler = nil; c.cancel(); done(nil)
                default: break
                }
            }
            return c.start(queue: queue)
        }
        #endif
        ask(["MessageType": "Connect", "DeviceID": device, "PortNumber": Int(Wire.port.bigEndian)]) { c, r in
            if r?["Number"] as? Int == 0 { done(c) } else { c?.cancel(); done(nil) }
        }
    }

    private static func ask(_ message: [String: Any], _ done: @escaping (NWConnection?, [String: Any]?) -> Void) {
        let c = NWConnection(to: .unix(path: "/var/run/usbmuxd"), using: .tcp)
        var over = false
        func finish(_ r: [String: Any]?) {
            guard !over else { return }
            over = true; c.stateUpdateHandler = nil
            if r == nil { c.cancel(); done(nil, nil) } else { done(c, r) }
        }
        var m = message; m["ClientVersionString"] = "Magic Screen"; m["ProgName"] = "Magic Screen"
        guard let body = try? PropertyListSerialization.data(fromPropertyList: m, format: .xml, options: 0) else { return done(nil, nil) }
        var d = Data()
        for n in [UInt32(16 + body.count), 1, 8, 1] { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } }
        c.stateUpdateHandler = { s in
            switch s {
            case .ready:
                c.send(content: d + body, completion: .contentProcessed { if $0 != nil { finish(nil) } })
                c.receive(minimumIncompleteLength: 16, maximumLength: 16) { h, _, _, _ in
                    guard let h, h.count == 16 else { return finish(nil) }
                    let n = h.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) } - 16
                    guard n > 0, n < 1_000_000 else { return finish(nil) }
                    c.receive(minimumIncompleteLength: n, maximumLength: n) { b, _, _, _ in
                        guard let b, b.count == n else { return finish(nil) }
                        finish((try? PropertyListSerialization.propertyList(from: b, format: nil)) as? [String: Any])
                    }
                }
            case .failed, .waiting, .cancelled: finish(nil)
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 4) { finish(nil) }
    }
}
