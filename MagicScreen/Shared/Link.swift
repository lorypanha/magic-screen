import Foundation
import Network
import CryptoKit

/// The agreed names and numbers, the same in both apps.
enum Wire {
    static let service = "_magicscreen._tcp"
    static let port: UInt16 = 52931      // fixed, so the Mac can find the iPad through the cable
    /// Apps from the stores are updated at different times, so any two must be able to talk. The older one's version is spoken.
    /// Leave this alone for new features: send a new `Kind` instead, which older apps skip. Raise it only if the greeting itself has to change,
    /// and then keep speaking the old one too.
    static let version = 4, oldest = 4

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = true       // works without a shared Wi-Fi network too, when both have Wi-Fi on
        p.serviceClass = .interactiveVideo
        return p
    }
}

/// What travels once the link is locked.
enum Kind: UInt8 { case proof = 1, agree, video, ack, size, needKey, ping, bye, touch, pointer, cursor, brightness }

struct ScreenSize: Codable, Equatable {
    var width: Double, height: Double, scale: Double     // points, and pixels per point
    var isSane: Bool { width.isFinite && height.isFinite && scale.isFinite && (200...4000).contains(width) && (200...4000).contains(height) && (1...4).contains(scale) }
}

struct Peer: Equatable {
    let id: String, name: String
    var model: String?          // only from Android devices
    var codec: String?          // "avc" when a device asks for H.264; nil means HEVC
    var maxDecode: [Int]?       // [width, height] the device's hardware decoder can sustain at 60 fps
}

/// One encrypted connection between a Mac and an iPad.
///
/// Both sides make a one-time key. The Mac first commits to its key, then the iPad shows its own, then the Mac reveals, so nobody in between can
/// steer the six-digit code. The first time, people compare that code. After that, a secret kept on both devices proves they are the same two.
final class Link {
    enum Event {
        case compare(code: String, peer: Peer)
        case ready(peer: Peer, size: ScreenSize?)
        case message(Kind, Data)
        case closed(String?)             // a reason worth showing, or nil
    }
    private struct Hello: Codable { var v: Int, id: String, name: String, commit: Data, codecs: [String]? = nil }
    private struct Reply: Codable { var v: Int, id: String, name: String, key: Data, nonce: Data, size: ScreenSize, os: String? = nil, model: String? = nil, codec: String? = nil, maxW: Int? = nil, maxH: Int? = nil }
    private struct Reveal: Codable { var key: Data, nonce: Data }
    private enum Stage { case hello, reply, reveal, proof, comparing, ready, closed }

    let queue = DispatchQueue(label: "magicscreen.link", qos: .userInteractive)
    var onEvent: ((Event) -> Void)?      // called on `queue`

    /// Confirmations and requests for a whole picture, handled on `queue` so 60 a second never wake the window.
    var onFast: ((Kind, Data) -> Void)?

    private let conn: Channel
    private let isMac: Bool
    private let me: Peer
    private let mySize: ScreenSize?
    private let secrets: SecretStore
    private let key = Curve25519.KeyAgreement.PrivateKey()
    private let nonce = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    private var stage: Stage
    private var peer: Peer?
    private var peerSize: ScreenSize?
    private var commit = Data()
    private var transcript = Data()
    private var sendKey: SymmetricKey?, receiveKey: SymmetricKey?
    private var sent: UInt64 = 0, received: UInt64 = 0
    private var newSecret = Data(), code = ""
    private var iAgree = false, theyAgree = false
    private var lastHeard = Date()
    private var timer: DispatchSourceTimer?

    convenience init(_ c: NWConnection, isMac: Bool, me: Peer, size: ScreenSize? = nil, secrets: SecretStore) { self.init(NetChannel(c), isMac: isMac, me: me, size: size, secrets: secrets) }
    init(_ c: Channel, isMac: Bool, me: Peer, size: ScreenSize? = nil, secrets: SecretStore) {
        conn = c; self.isMac = isMac; self.me = me; mySize = size; self.secrets = secrets
        stage = isMac ? .reply : .hello
    }

    /// `alreadyOpen` is for the cable, where the connection was opened by talking to the Mac's USB service first.
    func start(alreadyOpen: Bool = false) {
        startTimer()
        conn.open(on: queue, already: alreadyOpen) { [weak self] ended in if let ended { self?.close(ended) } else { self?.opened() } }
    }

    var speaks = Wire.version            // changed only by the tests, to play a newer app
    private var didOpen = false
    private func opened() {
        guard !didOpen, stage != .closed else { return }
        didOpen = true; lastHeard = Date()
        if isMac {
            let c = Data(SHA256.hash(data: key.publicKey.rawRepresentation + nonce))
            sendPlain(Hello(v: speaks, id: me.id, name: me.name, commit: c, codecs: ["hevc", "avc"]))
        }
        readLength()
    }

    // MARK: Reading

    private func readLength() {
        conn.read(4) { [weak self] d, e in
            guard let self, self.stage != .closed else { return }
            guard let d else { return self.close(e ?? "The link was cut.") }
            let n = d.reduce(0) { $0 << 8 | Int($1) }
            // Strangers get to send very little.
            guard n > 0, n <= (self.stage == .ready ? 24_000_000 : 4096) else { return self.close("The other device sent something unexpected.") }
            self.conn.read(n) { [weak self] d, e in
                guard let self, self.stage != .closed else { return }
                guard let d else { return self.close(e ?? "The link was cut.") }
                self.lastHeard = Date()
                do { try self.handle(d) } catch { return self.close("The link could not be secured. Try again.") }
                if self.stage != .closed { self.readLength() }
            }
        }
    }

    private struct Bad: Error {}

    private func handle(_ d: Data) throws {
        switch stage {
        case .hello:
            let h = try JSONDecoder().decode(Hello.self, from: d)
            guard h.v >= Wire.oldest else {
                // Answer first, so the Mac can say so too.
                sendPlain(Reply(v: speaks, id: me.id, name: me.name, key: Data(), nonce: Data(), size: mySize!))
                return close("Update Magic Screen on both devices.")
            }
            peer = Peer(id: h.id, name: String(h.name.prefix(60))); commit = h.commit; transcript += d
            stage = .reveal
            sendPlain(Reply(v: min(h.v, speaks), id: me.id, name: me.name, key: key.publicKey.rawRepresentation, nonce: nonce, size: mySize!))
        case .reply:
            let r = try JSONDecoder().decode(Reply.self, from: d)
            guard r.v >= Wire.oldest, r.v <= speaks, !r.key.isEmpty else { return close("Update Magic Screen on both devices.") }
            guard r.size.isSane else { throw Bad() }
            let maxDecode: [Int]? = (r.maxW.flatMap { w in r.maxH.flatMap { h in (320...8192).contains(w) && (240...8192).contains(h) ? [w, h] : nil } })
            peer = Peer(id: r.id, name: String(r.name.prefix(60)), model: r.os == "android" ? String((r.model ?? "").prefix(60)) : nil, codec: r.codec == "avc" ? "avc" : nil, maxDecode: maxDecode); peerSize = r.size; transcript += d
            sendPlain(Reveal(key: key.publicKey.rawRepresentation, nonce: nonce))
            try lock(theirKey: r.key, macNonce: nonce, padNonce: r.nonce)
        case .reveal:
            let r = try JSONDecoder().decode(Reveal.self, from: d)
            guard Data(SHA256.hash(data: r.key + r.nonce)) == commit else { throw Bad() }
            transcript += d
            try lock(theirKey: r.key, macNonce: r.nonce, padNonce: nonce)
        case .proof, .comparing, .ready:
            let plain = try open(d)
            guard let f = plain.first else { throw Bad() }
            guard let kind = Kind(rawValue: f) else { if stage == .ready { return }; throw Bad() }      // from a newer app: skip it
            let body = Data(plain.dropFirst())
            if kind == .ping { return }
            if kind == .bye { return close(nil) }
            switch (stage, kind) {
            case (.proof, .proof):
                if let s = secrets.secret(for: peer!.id),
                   HMAC<SHA256>.isValidAuthenticationCode(body, authenticating: proofText(mac: !isMac), using: SymmetricKey(data: s)) {
                    theyKnowUs = true
                }
                // Both must know the other. One byte tells the other side how it went.
                send(.agree, Data([theyKnowUs ? 1 : 0]))
                stage = .comparing; judged = false
                settle()
            case (.proof, .agree), (.comparing, .agree):
                if body.first == 1, !peerJudged { theyTrustOldSecret = true }
                else if body.first == 2 { theyAgree = true }
                peerJudged = true
                settle()
            case (.ready, .ack), (.ready, .needKey), (.ready, .touch): onFast?(kind, body)
            case (.ready, _): onEvent?(.message(kind, body))
            default: throw Bad()
            }
        case .closed: break
        }
    }

    // MARK: Trust

    private var theyKnowUs = false, theyTrustOldSecret = false, peerJudged = false, judged = false

    private func proofText(mac: Bool) -> Data { Data((mac ? "mac" : "ipad").utf8) + transcript }

    private func lock(theirKey: Data, macNonce: Data, padNonce: Data) throws {
        let shared = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirKey))
        transcript = Data(SHA256.hash(data: transcript))
        func derive(_ what: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: macNonce + padNonce, sharedInfo: Data("magic screen 1 \(what)".utf8) + transcript, outputByteCount: 32)
        }
        sendKey = derive(isMac ? "to ipad" : "to mac"); receiveKey = derive(isMac ? "to mac" : "to ipad")
        newSecret = derive("remember").withUnsafeBytes { Data($0) }
        let n = derive("code").withUnsafeBytes { $0.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } } % 1_000_000
        code = String(format: "%03d %03d", Int(n / 1000), Int(n % 1000))
        stage = .proof
        let old = secrets.secret(for: peer!.id) ?? Data(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
        send(.proof, Data(HMAC<SHA256>.authenticationCode(for: proofText(mac: isMac), using: SymmetricKey(data: old))))
    }

    private func settle() {
        guard stage == .comparing, peerJudged else { return }
        if theyKnowUs && theyTrustOldSecret { return becomeReady() }
        if iAgree && theyAgree {
            secrets.save(newSecret, for: peer!.id)
            return becomeReady()
        }
        if !judged { judged = true; onEvent?(.compare(code: code, peer: peer!)) }
    }

    private func becomeReady() { stage = .ready; onEvent?(.ready(peer: peer!, size: peerSize)) }

    /// The person says the codes match.
    func agree() { queue.async { guard self.stage == .comparing, !self.iAgree else { return }; self.iAgree = true; self.send(.agree, Data([2])); self.settle() } }

    // MARK: Sending

    private func sendPlain<T: Encodable>(_ v: T) {
        let e = JSONEncoder(); e.outputFormatting = .sortedKeys
        guard let d = try? e.encode(v) else { return }
        // The transcript holds the messages in the order they crossed. Received ones are added on arrival.
        transcript += d
        write(d)
    }

    /// Call on `queue`.
    func send(_ kind: Kind, _ body: Data = Data()) { send(raw: kind.rawValue, body) }
    func send(raw kind: UInt8, _ body: Data) {
        guard let k = sendKey, stage != .closed else { return }
        guard let box = try? AES.GCM.seal(Data([kind]) + body, using: k, nonce: Link.nonce(sent)) else { return close(nil) }
        sent += 1
        write(box.ciphertext + box.tag)
    }

    private func open(_ d: Data) throws -> Data {
        guard let k = receiveKey, d.count > 16 else { throw Bad() }
        let box = try AES.GCM.SealedBox(nonce: Link.nonce(received), ciphertext: d.dropLast(16), tag: d.suffix(16))
        received += 1
        return try AES.GCM.open(box, using: k)
    }

    private static func nonce(_ n: UInt64) -> AES.GCM.Nonce { try! .init(data: Data(count: 4) + withUnsafeBytes(of: n.bigEndian) { Data($0) }) }

    private func write(_ d: Data) {
        let head = withUnsafeBytes(of: UInt32(d.count).bigEndian) { Data($0) }
        conn.write(head + d) { [weak self] e in self?.close(e) }
    }

    // MARK: Ending

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1.5, repeating: 1.5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // Silence means the Wi-Fi went, or the iPad was locked.
            if Date().timeIntervalSince(self.lastHeard) > (self.didOpen ? 6 : 12) { return self.close("The other device stopped answering.") }
            if self.stage == .comparing || self.stage == .ready { self.send(.ping) }
        }
        t.resume(); timer = t
    }

    /// Ends the link on purpose, telling the other side.
    func stop() {
        queue.async {
            guard self.stage != .closed else { return }
            self.send(.bye)
            self.close(nil)
        }
    }

    /// Ends the link without a goodbye, so the Mac waits for this device to come back.
    func cut(_ why: String? = nil) { queue.async { self.close(why) } }

    private func close(_ why: String?) {
        guard stage != .closed else { return }
        stage = .closed; timer?.cancel(); timer = nil
        // A moment for the goodbye to leave.
        let c = conn; queue.asyncAfter(deadline: .now() + 0.3) { c.cancel() }
        let tell = onEvent; onEvent = nil; onFast = nil
        tell?(.closed(why))
    }
}
