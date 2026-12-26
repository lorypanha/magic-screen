import Foundation

/// One USB transfer at a time, in both directions.
protocol Transfers: AnyObject {
    func read(_ to: UnsafeMutableRawPointer, _ most: Int) -> Int          // blocks; below zero at the end
    func write(_ d: Data, wait ms: UInt32) -> Bool
    func abort()
}

private final class USBTransfers: Transfers {
    private let l: OpaquePointer
    init?(_ id: UInt64) { guard let l = ms_usb_open(id) else { return nil }; self.l = l }
    func read(_ to: UnsafeMutableRawPointer, _ most: Int) -> Int { Int(ms_usb_read(l, to, UInt32(most))) }
    func write(_ d: Data, wait ms: UInt32) -> Bool { d.withUnsafeBytes { ms_usb_write(l, $0.baseAddress, UInt32($0.count), ms) } >= 0 }
    func abort() { ms_usb_abort(l) }
    deinit { ms_usb_close(l) }
}

/// Reaches the Android app through the USB cable, by being an "accessory" to it. That needs no developer mode on the device and no driver here.
enum Android {
    static func list() -> [Cable.Device] {
        var d = [ms_usb_device](repeating: ms_usb_device(), count: 8)
        let n = Int(ms_usb_list(&d, 8))
        return d.prefix(n).map { x in
            func text<T>(_ t: T) -> String { withUnsafeBytes(of: t) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
            let name = text(x.name), serial = text(x.serial)
            return Cable.Device(number: Int(bitPattern: UInt(x.id)), serial: serial.isEmpty ? "android" : serial, kind: name.isEmpty || x.accessory && name == "Android Accessory" ? "Android device" : String(name.prefix(40)), android: true, ready: x.accessory)
        }
    }

    private static let work = DispatchQueue(label: "magicscreen.android", attributes: .concurrent)

    /// Asks the device to open Magic Screen, then waits for the app to answer. The person may have to tap OK there first.
    static func connect(_ d: Cable.Device, _ done: @escaping (Channel?) -> Void) {
        work.async {
            var now = d
            if !d.ready {
                guard ms_usb_ask(UInt64(UInt(bitPattern: d.number))) == 0 else { return done(nil) }
                var found: Cable.Device?
                for _ in 0..<40 where found == nil { usleep(200_000); found = list().first { $0.ready && ($0.serial == d.serial || d.serial == "android") } }
                guard let found else { return done(nil) }
                now = found
            }
            // macOS needs a moment to set a new device up.
            var t: Transfers?
            for _ in 0..<15 where t == nil { t = USBTransfers(UInt64(UInt(bitPattern: now.number))); if t == nil { usleep(200_000) } }
            guard let t else { return done(nil) }
            CableChannel.meet(t, patience: d.ready ? 6 : 30, done)
        }
    }

    /// Back to normal, so file transfer works again.
    static func release() { work.async { for d in list() where d.ready { ms_usb_reset(UInt64(UInt(bitPattern: d.number))) } } }
}

/// Every USB transfer is one packet: kind, session, length, bytes. Must match Accessory.java in the Android app.
final class CableChannel: Channel {
    private enum Kind { static let open: UInt8 = 1, opened: UInt8 = 2, data: UInt8 = 3, close: UInt8 = 4 }
    private static let head = 5, most = 16_000

    private let t: Transfers, session = UInt16.random(in: 1...UInt16.max)
    private let writer = DispatchQueue(label: "magicscreen.cable.out", qos: .userInteractive)
    private let lock = NSCondition()
    private var queue: DispatchQueue?, changed: ((String?) -> Void)?
    private var got = Data(), wanted: (n: Int, done: (Data?, String?) -> Void)?
    private var answered = false, over = false

    private init(_ t: Transfers) { self.t = t }

    static func meet(_ t: Transfers, patience: Double, _ done: @escaping (Channel?) -> Void) {
        let c = CableChannel(t)
        Thread { c.listen() }.with(.userInteractive).start()
        let end = Date().addingTimeInterval(patience)
        while Date() < end {
            _ = c.put(Kind.open, Data(), wait: 900)
            c.lock.lock()
            if !c.answered && !c.over { c.lock.wait(until: Date().addingTimeInterval(0.6)) }
            let ok = c.answered && !c.over, dead = c.over
            c.lock.unlock()
            if ok { return done(c) }
            if dead { break }
        }
        c.cancel(); done(nil)
    }

    private func put(_ kind: UInt8, _ body: Data, wait ms: UInt32) -> Bool {
        var d = Data([kind, UInt8(session >> 8), UInt8(session & 255), UInt8(body.count >> 8), UInt8(body.count & 255)]) + body
        if d.count % 512 == 0 { d.append(0) }          // a transfer that fills its last USB packet exactly would not be seen as finished
        return t.write(d, wait: ms)
    }

    private func listen() {
        let room = 16384, b = UnsafeMutableRawPointer.allocate(byteCount: room, alignment: 16); defer { b.deallocate() }
        while true {
            let n = t.read(b, room)
            if n < 0 { break }
            guard n >= Self.head else { continue }
            let p = b.assumingMemoryBound(to: UInt8.self), len = Int(p[3]) << 8 | Int(p[4])
            guard UInt16(p[1]) << 8 | UInt16(p[2]) == session, len <= n - Self.head else { continue }          // left over from an earlier link
            if p[0] == Kind.opened { lock.lock(); answered = true; lock.broadcast(); lock.unlock() }
            else if p[0] == Kind.data { lock.lock(); got.append(p + Self.head, count: len); lock.unlock(); serve() }
            else if p[0] == Kind.close { break }
        }
        end("The link was cut.")
    }

    /// Hands over what was asked for, once it is all there.
    private func serve() {
        lock.lock()
        guard let w = wanted, got.count >= w.n, let q = queue else { lock.unlock(); return }
        wanted = nil
        let d = Data(got.prefix(w.n)); got = Data(got.dropFirst(w.n))
        lock.unlock()
        q.async { w.done(d, nil) }
    }

    private func end(_ why: String?) {
        lock.lock()
        guard !over else { lock.unlock(); return }
        over = true
        let w = wanted, q = queue, c = changed; wanted = nil; changed = nil
        lock.broadcast(); lock.unlock()
        t.abort()
        q?.async { if let w { w.done(nil, why) } else { c?(why) } }
    }

    func open(on queue: DispatchQueue, already: Bool, _ changed: @escaping (String?) -> Void) {
        lock.lock(); self.queue = queue; let dead = over; if !dead { self.changed = changed }; lock.unlock()
        queue.async { changed(dead ? "The link was cut." : nil) }
    }
    func read(_ n: Int, _ done: @escaping (Data?, String?) -> Void) {
        lock.lock(); let dead = over; if !dead { wanted = (n, done) }; lock.unlock()
        if dead { queue?.async { done(nil, "The link was cut.") } } else { serve() }
    }
    func write(_ d: Data, _ failed: @escaping (String) -> Void) {
        writer.async {
            var at = d.startIndex
            while at < d.endIndex {
                let to = min(at + Self.most, d.endIndex)
                guard !self.over, self.put(Kind.data, d.subdata(in: at..<to), wait: 5000) else { self.queue?.async { failed("The link was cut.") }; return }
                at = to
            }
        }
    }
    func cancel() { writer.async { if !self.over { _ = self.put(Kind.close, Data(), wait: 300) }; self.end(nil) } }
}

private extension Thread { func with(_ q: QualityOfService) -> Thread { qualityOfService = q; return self } }

#if TESTCOPY
/// A pretend cable to the test copy of the Android app: each transfer travels over a socket with its length in front.
final class SocketTransfers: Transfers {
    private let s: Int32
    init?(port: UInt16) {
        s = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var on: Int32 = 1; setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &on, 4); setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { Darwin.close(s); return nil }
    }
    private func all(_ p: UnsafeMutableRawPointer, _ n: Int) -> Bool { var at = 0; while at < n { let r = recv(s, p + at, n - at, 0); if r <= 0 { return false }; at += r }; return true }
    func read(_ to: UnsafeMutableRawPointer, _ most: Int) -> Int {
        var h: UInt32 = 0; guard all(&h, 4) else { return -1 }
        let n = Int(UInt32(bigEndian: h)); return n <= most && all(to, n) ? n : -1
    }
    func write(_ d: Data, wait ms: UInt32) -> Bool {
        let b = withUnsafeBytes(of: UInt32(d.count).bigEndian) { Data($0) } + d
        return b.withUnsafeBytes { p in var at = 0; while at < p.count { let r = send(s, p.baseAddress! + at, p.count - at, 0); if r <= 0 { return false }; at += r }; return true }
    }
    func abort() { shutdown(s, SHUT_RDWR) }
    deinit { Darwin.close(s) }
}
#endif
