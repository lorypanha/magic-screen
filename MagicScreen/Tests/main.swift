import AppKit
// Runs both ends of the link on this Mac: first meeting, second meeting, a stranger pretending to be a known device, and damaged pictures.
import Foundation
import Network
import CoreGraphics
final class Mem: SecretStore { var d: [String: Data] = [:]; func secret(for id: String) -> Data? { d[id] }; func save(_ s: Data, for id: String) { d[id] = s } }
var failed = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "ok  " : "FAIL", what); if !ok { failed += 1 } }
func spin(_ s: Double, until done: () -> Bool) { let e = Date() + s; while Date() < e && !done() { RunLoop.main.run(until: Date() + 0.01) } }

let macMem = Mem(), padMem = Mem()
struct Result { var macCode: String?, padCode: String?, macReady = false, padReady = false, size: ScreenSize?, got: Data?, macClosed = false, padClosed = false }

func meet(mac: Mem, pad: Mem, agreeMac: Bool = true, agreePad: Bool = true, macSpeaks: Int = Wire.version, padSpeaks: Int = Wire.version) -> Result {
    var r = Result(); var padLink: Link?
    let l = try! NWListener(using: Wire.parameters(), on: .any)
    var port: NWEndpoint.Port?
    l.stateUpdateHandler = { if case .ready = $0 { DispatchQueue.main.async { port = l.port } } }
    l.newConnectionHandler = { c in
        let k = Link(c, isMac: false, me: Peer(id: "pad", name: "iPad"), size: ScreenSize(width: 1194, height: 834, scale: 2), secrets: pad)
        padLink = k; k.speaks = padSpeaks
        k.onEvent = { e in DispatchQueue.main.async {
            switch e {
            case .compare(let c, _): r.padCode = c; if agreePad { k.agree() }
            case .ready: r.padReady = true
            case .message(_, let d): r.got = d
            case .closed: r.padClosed = true
            } } }
        k.start()
    }
    l.start(queue: .main); spin(3) { port != nil }
    let k = Link(NWConnection(host: "127.0.0.1", port: port!, using: Wire.parameters()), isMac: true, me: Peer(id: "mac", name: "Mac"), secrets: mac)
    k.onEvent = { e in DispatchQueue.main.async {
        switch e {
        case .compare(let c, _): r.macCode = c; if agreeMac { k.agree() }
        case .ready(_, let s): r.macReady = true; r.size = s; k.queue.async { k.send(raw: 200, Data([1, 2, 3])); k.send(.video, Data(repeating: 7, count: 3_000_000)) }
        case .closed: r.macClosed = true
        default: break
        } } }
    k.speaks = macSpeaks; k.start()
    spin(3) { r.got != nil || r.macClosed }
    k.stop(); spin(2) { r.padClosed && r.macClosed }
    l.cancel(); _ = padLink
    return r
}

var r = meet(mac: macMem, pad: padMem)
check(r.macCode != nil && r.macCode == r.padCode, "first meeting shows the same code on both (\(r.macCode ?? "-") / \(r.padCode ?? "-"))")
check(r.macReady && r.padReady && r.got?.count == 3_000_000, "then links and carries a large picture")
check(r.size?.width == 1194, "Mac learns the iPad's size")
check(r.padClosed && r.macClosed, "goodbye reaches the other side")
check(macMem.d["pad"] != nil && macMem.d["pad"] == padMem.d["mac"], "both remember the same secret")
r = meet(mac: macMem, pad: padMem)
check(r.macCode == nil && r.padCode == nil && r.macReady && r.padReady, "second meeting needs no code")
r = meet(mac: macMem, pad: Mem(), agreeMac: false)
check(!r.macReady && !r.padReady && r.macCode != nil, "a stranger using a known iPad's name still needs a code")
r = meet(mac: Mem(), pad: Mem(), agreePad: false)
check(!r.macReady && !r.padReady, "one side alone cannot approve")
let bad = Mem(); bad.d["mac"] = Data(repeating: 1, count: 32)
r = meet(mac: macMem, pad: bad, agreeMac: false)
check(!r.macReady && !r.padReady && r.macCode == r.padCode, "a wrong secret is not accepted")

check(meet(mac: Mem(), pad: Mem()).got?.count == 3_000_000, "something only a newer app knows is skipped, and the link goes on")
r = meet(mac: Mem(), pad: Mem(), macSpeaks: 9); check(r.macCode == r.padCode && r.macReady && r.padReady && r.got != nil, "a newer Mac works with this app")
r = meet(mac: Mem(), pad: Mem(), padSpeaks: 9); check(r.macCode == r.padCode && r.macReady && r.padReady && r.got != nil, "a newer device works with this Mac")
r = meet(mac: Mem(), pad: Mem(), macSpeaks: 3); check(!r.macReady && !r.padReady && r.macClosed && r.padClosed, "one from before the stores is asked to update")

let f = Frame(number: 70000, sets: [Data([1, 2]), Data([3])], picture: Data([9, 9, 9]))
let g = Frame(f.packed())
check(g?.number == 70000 && g?.sets == f.sets && g?.picture == f.picture, "a picture survives packing")
check((0..<f.packed().count - 3).allSatisfy { Frame(f.packed().prefix($0)) == nil }, "a cut-off picture is refused")
let t0 = Touch(.scroll, 0.25, 0.75, dx: -3.5, dy: 12)
check(Touch(t0.packed()) == t0 && Touch(t0.packed().dropLast()) == nil && Touch(Data(repeating: 0xFF, count: 17)) == nil, "a touch survives packing, damaged ones are refused")
struct Seen { var type: CGEventType, at: CGPoint, clicks: Int64, phase: Int64, glide: Int64, y: Int64, mark: Int64 }
var log: [Seen] = []
let hand = Pointer { CGRect(x: -1180, y: 100, width: 1180, height: 820) }
hand.post = { e in       // nothing reaches the Mac
    let wheel = e.type == .scrollWheel
    log.append(Seen(type: e.type, at: e.location, clicks: wheel ? 0 : e.getIntegerValueField(.mouseEventClickState), phase: wheel ? e.getIntegerValueField(.scrollWheelEventScrollPhase) : 0,
                    glide: wheel ? e.getIntegerValueField(.scrollWheelEventMomentumPhase) : 0, y: wheel ? e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) : 0, mark: e.getIntegerValueField(.eventSourceUserData)))
}
hand.allowed = { true }
var touched = 0; hand.onTouch = { touched += 1 }
func names() -> [CGEventType] { defer { log = [] }; return log.map(\.type) }
let click: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp]
hand.handle(Touch(.tap, 0, 0), now: 1)
check(log.last!.at == CGPoint(x: -1180, y: 100) && log.last!.clicks == 1 && log.allSatisfy { $0.mark == Pointer.mark } && names() == click, "a tap clicks once in the right corner, marked as ours")
hand.handle(Touch(.tap, 0.015, 0.01), now: 1.2)
check(log.last!.clicks == 2 && log.last!.at == CGPoint(x: -1180, y: 100), "a second quick tap nearby double-clicks the same spot"); log = []
hand.handle(Touch(.tap, 1, 1), now: 1.4)
check(log.last!.at == CGPoint(x: -1, y: 919) && log.last!.clicks == 1, "a quick tap elsewhere is a new click, and the far corner stays on the display"); log = []
hand.target = { p, _ in CGPoint(x: p.x + 10, y: p.y) }
hand.handle(Touch(.tap, 0, 0), now: 9); check(log.last!.at.x == -1170, "a near miss is moved onto the button"); log = []
hand.drags = { _ in true }
hand.handle(Touch(.swipe, 0.5, 0.5)); hand.handle(Touch(.move, 0.6, 0.6, dx: 9, dy: 9)); hand.handle(Touch(.lift, 0.6, 0.6, dx: 1)); hand.handle(Touch(.glide, 0.5, 0.5, dy: 9))
check(names() == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp], "a swipe on a title bar drags, and nothing glides after")
hand.drags = { _ in false }
hand.handle(Touch(.swipe, 0.5, 0.5)); hand.handle(Touch(.move, 0.5, 0.6, dy: 9)); hand.handle(Touch(.move, 0.5, 0.7, dy: 9)); hand.handle(Touch(.lift, 0.5, 0.7, dx: 1))
hand.handle(Touch(.glide, 0.5, 0.5, dy: 5)); hand.handle(Touch(.glide, 0.5, 0.5, dy: 4)); hand.handle(Touch(.glide, 0.5, 0.5))
check(log.dropFirst().map(\.phase) == [1, 2, 4, 0, 0, 0] && log.dropFirst().map(\.glide) == [0, 0, 0, 1, 2, 3] && log.allSatisfy { $0.type != .leftMouseDown }, "a swipe on a page scrolls, glides and ends like a trackpad"); log = []
hand.handle(Touch(.scroll, 0.5, 0.5, dy: 0.4)); hand.handle(Touch(.scroll, 0.5, 0.5, dy: 0.7)); hand.handle(Touch(.lift, 0.5, 0.5))
check(names() == [.mouseMoved, .scrollWheel, .scrollWheel], "slow scrolling adds up instead of getting lost")
hand.handle(Touch(.down, 0.5, 0.5)); hand.handle(Touch(.drag, 0.6, 0.5)); log = []; hand.release(); hand.release()
check(names() == [.leftMouseUp], "a lost link lets go of the button, once")
hand.handle(Touch(.drag, 0.5, 0.5)); hand.handle(Touch(.up, 0.5, 0.5)); hand.handle(Touch(.move, 0.5, 0.5, dy: 9)); check(names().isEmpty, "a late drag does nothing")
hand.handle(Touch(.right, 0.5, 0.5)); check(names() == [.mouseMoved, .rightMouseDown, .rightMouseUp], "hold right-clicks")
check(touched > 10, "touching hides the pointer"); touched = 0
hand.allowed = { false }; hand.handle(Touch(.tap, 0.5, 0.5)); check(names().isEmpty && touched == 0, "without the permission nothing is clicked")
func key(_ code: Int, _ down: Bool) -> CGEvent { NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: code << 16 | (down ? 0x0a : 0x0b) << 8, data2: -1)!.cgEvent! }
let system = CGEventType(rawValue: 14)!
check(BrightnessKeys.read(system, key(2, true)).map { $0.up && $0.down } == true && BrightnessKeys.read(system, key(3, false)).map { !$0.up && !$0.down } == true, "the brightness keys are recognised")
check(BrightnessKeys.read(system, key(0, true)) == nil && BrightnessKeys.read(.keyDown, CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!) == nil, "volume and letters are left alone")
check(BrightnessKeys.read(.keyDown, CGEvent(keyboardEventSource: nil, virtualKey: 145, keyDown: true)!).map { !$0.up && $0.down } == true, "so are they on keyboards that send them as ordinary keys")
check(Sharing.fitSize(width: 2560, height: 1600, limit: nil) == (2560, 1600), "no decode limit leaves capture size alone")
check(Sharing.fitSize(width: 1920, height: 1080, limit: [1920, 1080]) == (1920, 1080), "capture already within decode limit is untouched")
check(Sharing.fitSize(width: 2560, height: 1600, limit: [100, 100]) == (2560, 1600), "invalid decode limit is ignored")
check(Sharing.fitSize(width: 2560, height: 1600, limit: [1920, 1200]) == (1920, 1200), "decode limit scales down keeping aspect ratio")
check(Sharing.fitSize(width: 1600, height: 2560, limit: [1920, 1200]) == (1200, 1920), "decode limit transposes for portrait orientation")
check(Sharing.fitSize(width: 2880, height: 1800, limit: [1920, 1080]) == (1728, 1080), "clamped dimensions stay even for 4:2:0")

// Verify Hello advertises codecs on Wire v4 and stays compatible with hosts omitting codecs.
final class SpyChannel: Channel {
    let inner: Channel; var firstWrite: Data?
    init(_ inner: Channel) { self.inner = inner }
    func open(on queue: DispatchQueue, already: Bool, _ changed: @escaping (String?) -> Void) { inner.open(on: queue, already: already, changed) }
    func read(_ n: Int, _ done: @escaping (Data?, String?) -> Void) { inner.read(n, done) }
    func write(_ d: Data, _ failed: @escaping (String) -> Void) { if firstWrite == nil { firstWrite = d }; inner.write(d, failed) }
    func cancel() { inner.cancel() }
}
do {
    let l = try! NWListener(using: Wire.parameters(), on: .any)
    var port: NWEndpoint.Port?, padReady = false, macReady = false
    var padLink: Link?
    l.stateUpdateHandler = { if case .ready = $0 { DispatchQueue.main.async { port = l.port } } }
    l.newConnectionHandler = { c in
        let k = Link(c, isMac: false, me: Peer(id: "pad", name: "iPad"), size: ScreenSize(width: 1194, height: 834, scale: 2), secrets: Mem())
        padLink = k
        k.onEvent = { e in DispatchQueue.main.async {
            if case .compare = e { k.agree() }
            if case .ready = e { padReady = true }
        } }
        k.start()
    }
    l.start(queue: .main); spin(3) { port != nil }
    let spy = SpyChannel(NetChannel(NWConnection(host: "127.0.0.1", port: port!, using: Wire.parameters())))
    let k = Link(spy, isMac: true, me: Peer(id: "mac", name: "Mac"), secrets: Mem())
    k.onEvent = { e in DispatchQueue.main.async {
        if case .compare = e { k.agree() }
        if case .ready = e { macReady = true }
    } }
    k.start(); spin(3) { macReady && padReady }
    let helloJSON = spy.firstWrite.flatMap { $0.count > 4 ? try? JSONSerialization.jsonObject(with: $0.dropFirst(4)) as? [String: Any] : nil }
    check(Wire.version == 4 && (helloJSON?["v"] as? Int) == 4 && (helloJSON?["codecs"] as? [String]) == ["hevc", "avc"] && macReady && padReady, "Wire v4 Hello advertises hevc+avc codecs and completes handshake")
    k.stop(); l.cancel(); _ = padLink
}
do {
    // Older Wire v4 host omitting `codecs` still gets a valid Reply from a receiver.
    let l = try! NWListener(using: Wire.parameters(), on: .any)
    var port: NWEndpoint.Port?, gotReply = false, closed = false, padLink: Link?
    l.stateUpdateHandler = { if case .ready = $0 { DispatchQueue.main.async { port = l.port } } }
    l.newConnectionHandler = { c in
        let k = Link(c, isMac: false, me: Peer(id: "pad", name: "iPad"), size: ScreenSize(width: 1194, height: 834, scale: 2), secrets: Mem())
        padLink = k
        k.onEvent = { e in DispatchQueue.main.async { if case .closed = e { closed = true } } }
        k.start()
    }
    l.start(queue: .main); spin(3) { port != nil }
    let raw = NWConnection(host: "127.0.0.1", port: port!, using: Wire.parameters())
    raw.stateUpdateHandler = { s in
        if case .ready = s {
            let body = Data("{\"commit\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\",\"id\":\"old\",\"name\":\"OldMac\",\"v\":4}".utf8)
            let head = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
            raw.send(content: head + body, completion: .contentProcessed { _ in
                raw.receive(minimumIncompleteLength: 4, maximumLength: 4) { d, _, _, _ in
                    guard let d, d.count == 4 else { return }
                    let n = d.reduce(0) { $0 << 8 | Int($1) }
                    raw.receive(minimumIncompleteLength: n, maximumLength: n) { b, _, _, _ in
                        if let b, let obj = try? JSONSerialization.jsonObject(with: b) as? [String: Any], (obj["v"] as? Int) == 4, (obj["key"] as? String)?.isEmpty == false {
                            DispatchQueue.main.async { gotReply = true }
                        }
                    }
                }
            })
        }
    }
    raw.start(queue: .main); spin(3) { gotReply || closed }
    check(gotReply && !closed, "receiver accepts Wire v4 Hello without codecs")
    raw.cancel(); padLink?.stop(); l.cancel()
}
print(failed == 0 ? "All passed" : "\(failed) FAILED"); exit(failed == 0 ? 0 : 1)
