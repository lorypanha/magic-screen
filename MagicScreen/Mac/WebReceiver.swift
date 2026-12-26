import Foundation
import Network
import CryptoKit
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin

/// Zero-dependency HTTP + RFC 6455 WebSocket server on port 52932 that serves a single-file
/// Universal Web Receiver (HarmonyOS NEXT, Linux, ChromeOS, Windows, iOS/Android browsers).
final class WebReceiver {
    static let port: UInt16 = 52932

    var onConnect: ((_ size: ScreenSize) -> Void)?
    var onSize: ((_ size: ScreenSize) -> Void)?
    var onTouch: ((_ touch: Touch) -> Void)?
    var onNeedKey: (() -> Void)?
    var onDisconnect: (() -> Void)?

    private(set) var urlString: String?
    private(set) var qrImage: NSImage?

    private let queue = DispatchQueue(label: "magicscreen.webreceiver", qos: .userInteractive)
    private var listener: NWListener?
    private var token = ""
    private var wsClient: NWConnection?
    private var wsBuffer = Data()
    private var hasConnected = false
    private var pendingSends = 0

    // fMP4 muxer state for the active WebSocket session
    private var sentInit = false
    private var waitingForKey = false
    private var lastNeedKey: UInt64 = 0
    private var seq: UInt32 = 0
    private var decodeTime: UInt64 = 0
    private var lastWidth = 0
    private var lastHeight = 0
    private var lastSPS = Data()
    private var lastPPS = Data()

    deinit {
        listener?.cancel()
        wsClient?.cancel()
    }

    // MARK: - Public API

    /// Starts the HTTP + WebSocket listener on port 52932 and returns the LAN URL and QR code image.
    func start() -> (url: String, qr: NSImage?)? {
        stop()

        let newToken = Self.randomToken(length: 12)
        let ip = Self.localIPv4Address() ?? "127.0.0.1"
        let url = "http://\(ip):\(Self.port)/#t=\(newToken)"
        let qr = Self.makeQRCode(url)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.serviceClass = .interactiveVideo

        guard let nwPort = NWEndpoint.Port(rawValue: Self.port),
              let newListener = try? NWListener(using: params, on: nwPort) else {
            return nil
        }

        queue.sync {
            self.token = newToken
            self.listener = newListener
        }
        urlString = url
        qrImage = qr

        newListener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        newListener.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.queue.async {
                    if self?.listener === newListener {
                        self?.listener?.cancel()
                        self?.listener = nil
                    }
                }
            }
        }
        newListener.start(queue: queue)
        return (url, qr)
    }

    /// Stops the listener and disconnects any active web client.
    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            closeActiveClient(notify: false)
            token = ""
        }
        urlString = nil
        qrImage = nil
    }

    /// Muxes an H.264 `Frame` into fMP4 and streams it over WebSocket (drops frames under backpressure and requests a fresh keyframe).
    func sendFrame(_ frame: Frame, width: Int, height: Int) {
        queue.async { [weak self] in
            guard let self, let conn = self.wsClient else { return }
            if self.pendingSends >= 6 || (self.pendingSends >= 3 && !frame.isKey) {
                self.waitingForKey = true
                self.requestKeyIfNeeded()
                return
            }
            if self.waitingForKey && !frame.isKey {
                self.requestKeyIfNeeded()
                return
            }

            if frame.isKey && frame.sets.count >= 2 {
                self.waitingForKey = false
                let sps = frame.sets[0]
                let pps = frame.sets[1]
                let needsInit = !self.sentInit
                    || self.lastWidth != width
                    || self.lastHeight != height
                    || self.lastSPS != sps
                    || self.lastPPS != pps

                if needsInit {
                    let codec = FMP4Muxer.codecString(sps: sps)
                    let meta = "{\"type\":\"codec\",\"codec\":\"\(codec)\",\"width\":\(width),\"height\":\(height)}"
                    self.sendWSFrame(conn, opcode: 0x01, payload: Data(meta.utf8))

                    let initSeg = FMP4Muxer.initSegment(sps: sps, pps: pps, width: width, height: height)
                    var packet = Data(capacity: 1 + initSeg.count)
                    packet.append(0x01)
                    packet.append(initSeg)
                    self.sendWSFrame(conn, opcode: 0x02, payload: packet)

                    self.sentInit = true
                    self.lastWidth = width
                    self.lastHeight = height
                    self.lastSPS = sps
                    self.lastPPS = pps
                    self.seq = 0
                    self.decodeTime = 0
                }
            }

            guard self.sentInit else { return }
            self.seq &+= 1
            let dur = FMP4Muxer.defaultFrameDuration
            let seg = FMP4Muxer.mediaSegment(
                avcc: frame.picture,
                isKey: frame.isKey,
                seq: self.seq,
                decodeTime: self.decodeTime,
                duration: dur
            )
            self.decodeTime &+= UInt64(dur)

            var packet = Data(capacity: 1 + seg.count)
            packet.append(0x02)
            packet.append(seg)
            self.sendWSFrame(conn, opcode: 0x02, payload: packet)
        }
    }

    /// Sends normalized cursor coordinates (`0...1`) as a small JSON text message for the CSS cursor overlay.
    func sendPointer(x: Float, y: Float, visible: Bool) {
        queue.async { [weak self] in
            guard let self, let conn = self.wsClient, self.pendingSends < 2 else { return }
            let cx = min(max(x, 0), 1)
            let cy = min(max(y, 0), 1)
            let msg = String(format: "{\"type\":\"ptr\",\"x\":%.4f,\"y\":%.4f,\"v\":%@}", cx, cy, visible ? "true" : "false")
            self.sendWSFrame(conn, opcode: 0x01, payload: Data(msg.utf8))
        }
    }

    // MARK: - HTTP & WebSocket Handshake

    private func accept(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.readHTTPRequest(conn, accumulated: Data())
            case .failed, .cancelled:
                if self.wsClient === conn {
                    self.closeActiveClient(notify: true)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func readHTTPRequest(_ conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard error == nil, let data, !data.isEmpty else {
                conn.cancel()
                return
            }
            var buf = accumulated
            buf.append(data)

            let delimiter = Data("\r\n\r\n".utf8)
            if let range = buf.range(of: delimiter) {
                let headerData = buf.subdata(in: buf.startIndex..<range.lowerBound)
                let leftover = buf.subdata(in: range.upperBound..<buf.endIndex)
                self.handleHTTPRequest(conn, headerData: headerData, leftover: leftover)
            } else if buf.count > 8192 || isComplete {
                conn.cancel()
            } else {
                self.readHTTPRequest(conn, accumulated: buf)
            }
        }
    }

    private func handleHTTPRequest(_ conn: NWConnection, headerData: Data, leftover: Data) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            sendHTTPResponse(conn, status: "400 Bad Request", contentType: "text/plain", body: Data("Bad Request".utf8))
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            conn.cancel()
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            sendHTTPResponse(conn, status: "405 Method Not Allowed", contentType: "text/plain", body: Data("Method Not Allowed".utf8))
            return
        }

        let target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        // Route 1: WebSocket upgrade at /ws?t=<token>
        if target == "/ws" || target.hasPrefix("/ws?") {
            let queryToken = Self.queryParam("t", from: target)
            guard !token.isEmpty, queryToken == token else {
                sendHTTPResponse(conn, status: "403 Forbidden", contentType: "text/plain", body: Data("Invalid token".utf8))
                return
            }
            guard headers["upgrade"]?.lowercased() == "websocket",
                  let key = headers["sec-websocket-key"], !key.isEmpty else {
                sendHTTPResponse(conn, status: "400 Bad Request", contentType: "text/plain", body: Data("Expected WebSocket upgrade".utf8))
                return
            }

            let acceptKey = Self.websocketAcceptKey(for: key)
            let response =
                "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: \(acceptKey)\r\n\r\n"

            // Replace any previous active receiver cleanly
            closeActiveClient(notify: false)
            wsClient = conn
            wsBuffer = leftover
            hasConnected = false
            pendingSends = 0
            resetMuxerState()

            conn.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                if err != nil {
                    if self.wsClient === conn { self.closeActiveClient(notify: false) }
                    return
                }
                if !self.wsBuffer.isEmpty {
                    self.drainWSBuffer(conn)
                }
                self.readWS(conn)
            })
            return
        }

        // Route 2: Receiver HTML at / or /index.html
        if target == "/" || target.hasPrefix("/?") || target == "/index.html" {
            sendHTTPResponse(conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(Self.receiverHTML.utf8))
            return
        }

        sendHTTPResponse(conn, status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
    }

    private func sendHTTPResponse(_ conn: NWConnection, status: String, contentType: String, body: Data) {
        let header =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    // MARK: - RFC 6455 Frame Read / Write

    private func readWS(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self.wsClient === conn else { return }
            if let data, !data.isEmpty {
                self.wsBuffer.append(data)
                self.drainWSBuffer(conn)
            }
            if error != nil || isComplete {
                self.closeActiveClient(notify: true)
            } else if self.wsClient === conn {
                self.readWS(conn)
            }
        }
    }

    private func drainWSBuffer(_ conn: NWConnection) {
        while wsClient === conn {
            guard wsBuffer.count >= 2 else { return }
            let start = wsBuffer.startIndex
            let b0 = wsBuffer[start]
            let b1 = wsBuffer[start + 1]
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            let len7 = Int(b1 & 0x7F)

            var offset = 2
            var payloadLen = len7
            if len7 == 126 {
                guard wsBuffer.count >= offset + 2 else { return }
                payloadLen = (Int(wsBuffer[start + offset]) << 8) | Int(wsBuffer[start + offset + 1])
                offset += 2
            } else if len7 == 127 {
                guard wsBuffer.count >= offset + 8 else { return }
                var v: UInt64 = 0
                for i in 0..<8 { v = (v << 8) | UInt64(wsBuffer[start + offset + i]) }
                guard v <= 65536 else { closeActiveClient(notify: true); return }
                payloadLen = Int(v)
                offset += 8
            }

            let maskLen = masked ? 4 : 0
            guard payloadLen <= 65536 else { closeActiveClient(notify: true); return }
            let totalLen = offset + maskLen + payloadLen
            guard wsBuffer.count >= totalLen else { return }

            var payload = Data(wsBuffer[(start + offset + maskLen)..<(start + totalLen)])
            if masked {
                let m0 = wsBuffer[start + offset]
                let m1 = wsBuffer[start + offset + 1]
                let m2 = wsBuffer[start + offset + 2]
                let m3 = wsBuffer[start + offset + 3]
                let mask = [m0, m1, m2, m3]
                for i in 0..<payload.count {
                    payload[i] ^= mask[i & 3]
                }
            }
            wsBuffer.removeFirst(totalLen)

            switch opcode {
            case 0x01: // Text frame
                handleClientText(payload)
            case 0x08: // Close
                sendWSFrame(conn, opcode: 0x08, payload: Data())
                closeActiveClient(notify: true)
                return
            case 0x09: // Ping -> Pong
                sendWSFrame(conn, opcode: 0x0A, payload: payload)
            case 0x0A: // Pong
                break
            default:
                break
            }
        }
    }

    private func sendWSFrame(_ conn: NWConnection, opcode: UInt8, payload: Data) {
        guard wsClient === conn else { return }
        var frame = Data(capacity: 10 + payload.count)
        frame.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count < 65536 {
            frame.append(126)
            var len = UInt16(count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        } else {
            frame.append(127)
            var len = UInt64(count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)

        pendingSends += 1
        conn.send(content: frame, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.pendingSends = max(0, self.pendingSends - 1)
            if err != nil && self.wsClient === conn {
                self.closeActiveClient(notify: true)
            }
        })
    }

    private func closeActiveClient(notify: Bool) {
        let wasConnected = hasConnected
        if let old = wsClient {
            wsClient = nil
            old.cancel()
        }
        wsBuffer.removeAll(keepingCapacity: false)
        hasConnected = false
        pendingSends = 0
        resetMuxerState()
        if notify && wasConnected {
            onDisconnect?()
        }
    }

    private func requestKeyIfNeeded() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastNeedKey >= 300_000_000 else { return }
        lastNeedKey = now
        onNeedKey?()
    }

    private func resetMuxerState() {
        sentInit = false
        waitingForKey = false
        lastNeedKey = 0
        seq = 0
        decodeTime = 0
        lastWidth = 0
        lastHeight = 0
        lastSPS.removeAll(keepingCapacity: false)
        lastPPS.removeAll(keepingCapacity: false)
    }

    // MARK: - Client Control Messages

    private func handleClientText(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "size":
            guard let w = (obj["width"] as? NSNumber)?.doubleValue,
                  let h = (obj["height"] as? NSNumber)?.doubleValue else { return }
            let rawScale = (obj["scale"] as? NSNumber)?.doubleValue ?? 1.0
            let size = ScreenSize(
                width: min(max(w, 200), 4000),
                height: min(max(h, 200), 4000),
                scale: min(max(rawScale, 1), 4)
            )
            guard size.isSane else { return }
            if !hasConnected {
                hasConnected = true
                onConnect?(size)
            } else {
                onSize?(size)
            }

        case "touch":
            guard let act = Self.parseTouchAct(obj["act"]),
                  let x = (obj["x"] as? NSNumber)?.floatValue,
                  let y = (obj["y"] as? NSNumber)?.floatValue else { return }
            let dx = (obj["dx"] as? NSNumber)?.floatValue ?? 0
            let dy = (obj["dy"] as? NSNumber)?.floatValue ?? 0
            guard x.isFinite, y.isFinite, dx.isFinite, dy.isFinite else { return }
            let touch = Touch(
                act,
                min(max(x, 0), 1),
                min(max(y, 0), 1),
                dx: min(max(dx, -2000), 2000),
                dy: min(max(dy, -2000), 2000)
            )
            onTouch?(touch)

        default:
            break
        }
    }

    private static func parseTouchAct(_ raw: Any?) -> Touch.Act? {
        if let s = raw as? String {
            switch s {
            case "down":   return .down
            case "drag":   return .drag
            case "up":     return .up
            case "right":  return .right
            case "scroll": return .scroll
            case "tap":    return .tap
            case "swipe":  return .swipe
            case "move":   return .move
            case "lift":   return .lift
            case "glide":  return .glide
            default:       return nil
            }
        }
        if let n = (raw as? NSNumber)?.uint8Value {
            return Touch.Act(rawValue: n)
        }
        return nil
    }

    // MARK: - Helpers (Crypto, Network, QR)

    private static func websocketAcceptKey(for key: String) -> String {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        return Data(digest).base64EncodedString()
    }

    private static func queryParam(_ name: String, from target: String) -> String? {
        guard let qIdx = target.firstIndex(of: "?") else { return nil }
        let query = target[target.index(after: qIdx)...]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && kv[0] == name {
                return String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }
        return nil
    }

    private static func randomToken(length: Int) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &rng)] })
    }

    /// Detects the Mac's primary LAN IPv4 address via `getifaddrs`, preferring `en0`, then `en1`, then any other `en*`.
    private static func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var candidates: [(priority: Int, ip: String)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: host)
            guard !ip.hasPrefix("169.254.") else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let priority: Int
            if name == "en0" { priority = 0 }
            else if name == "en1" { priority = 1 }
            else if name.hasPrefix("en") { priority = 2 }
            else { priority = 3 }
            candidates.append((priority, ip))
        }
        return candidates.min(by: { $0.priority < $1.priority })?.ip
    }

    private static func makeQRCode(_ string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    // MARK: - Embedded Single-File Universal Web Receiver

    private static let receiverHTML = """
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<title>Magic Screen</title>
<style>
*{box-sizing:border-box;margin:0;padding:0;-webkit-tap-highlight-color:transparent}
html,body{width:100%;height:100%;overflow:hidden;background:#000;color:#f5f5f7;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","HarmonyOS Sans",system-ui,sans-serif;touch-action:none;user-select:none;-webkit-user-select:none}
#stage{position:fixed;inset:0;display:flex;align-items:center;justify-content:center;background:#000}
video{width:100%;height:100%;object-fit:contain;background:#000;pointer-events:none}
#hud{position:fixed;top:max(14px,env(safe-area-inset-top));left:50%;transform:translateX(-50%);display:flex;align-items:center;gap:10px;padding:7px 12px 7px 14px;border-radius:999px;background:rgba(24,24,27,.72);backdrop-filter:blur(18px);-webkit-backdrop-filter:blur(18px);border:1px solid rgba(255,255,255,.12);font-size:12px;letter-spacing:.01em;z-index:20;transition:opacity .35s ease,transform .35s ease}
#hud.hidden{opacity:0;transform:translate(-50%,-10px);pointer-events:none}
.dot{width:8px;height:8px;border-radius:50%;background:#f59e0b;box-shadow:0 0 8px rgba(245,158,11,.7);flex-shrink:0}
.dot.live{background:#30d158;box-shadow:0 0 8px rgba(48,209,88,.7)}
.dot.err{background:#ff453a;box-shadow:0 0 8px rgba(255,69,58,.7)}
#meta{color:rgba(245,245,247,.62);font-variant-numeric:tabular-nums}
button{appearance:none;border:0;background:rgba(255,255,255,.12);color:#fff;font:inherit;font-size:11px;font-weight:500;padding:5px 10px;border-radius:999px;cursor:pointer;transition:background .15s}
button:hover{background:rgba(255,255,255,.22)}
button:active{transform:scale(.96)}
#cursor{position:fixed;top:0;left:0;width:22px;height:22px;pointer-events:none;z-index:15;opacity:0;will-change:transform;transition:opacity .12s}
</style>
</head>
<body>
<div id="stage">
  <video id="v" autoplay muted playsinline></video>
  <svg id="cursor" viewBox="0 0 24 24" aria-hidden="true">
    <path d="M4 2.5L4 19.5L8.7 15.2L12.1 22L14.5 20.8L11.1 14L17.5 14Z" fill="#fff" stroke="#000" stroke-width="1.5" stroke-linejoin="round"/>
  </svg>
</div>
<div id="hud">
  <span class="dot" id="dot"></span>
  <span id="status">Connecting…</span>
  <span id="meta"></span>
  <button id="fsBtn" type="button">Fullscreen</button>
</div>
<script>
(() => {
  const video = document.getElementById('v');
  const stage = document.getElementById('stage');
  const hud = document.getElementById('hud');
  const dot = document.getElementById('dot');
  const statusEl = document.getElementById('status');
  const metaEl = document.getElementById('meta');
  const fsBtn = document.getElementById('fsBtn');
  const cursorEl = document.getElementById('cursor');

  const token = new URLSearchParams(location.hash.replace(/^#/, '')).get('t') || '';
  const MS = window.ManagedMediaSource || window.MediaSource;
  let ws = null, ms = null, sb = null, msUrl = null;
  let codec = 'avc1.4D4028', streamW = 0, streamH = 0;
  let queue = [], initSeg = null, needInit = true;
  let hudTimer = null, reconnDelay = 500, resizeTimer = null;

  function setStatus(text, state) {
    statusEl.textContent = text;
    dot.className = 'dot' + (state ? ' ' + state : '');
  }
  function showHud(autoHide) {
    hud.classList.remove('hidden');
    clearTimeout(hudTimer);
    if (autoHide) hudTimer = setTimeout(() => hud.classList.add('hidden'), 2600);
  }
  fsBtn.onclick = (e) => {
    e.stopPropagation();
    const doc = document, el = doc.documentElement;
    if (!doc.fullscreenElement && !doc.webkitFullscreenElement) {
      (el.requestFullscreen || el.webkitRequestFullscreen || (() => {})).call(el);
    } else {
      (doc.exitFullscreen || doc.webkitExitFullscreen || (() => {})).call(doc);
    }
    showHud(true);
  };
  document.addEventListener('fullscreenchange', () => {
    fsBtn.textContent = document.fullscreenElement ? 'Exit' : 'Fullscreen';
  });

  function setupMSE(newCodec) {
    if (!MS) { setStatus('MSE unsupported', 'err'); return; }
    codec = newCodec || codec;
    queue = [];
    needInit = true;
    if (msUrl) { URL.revokeObjectURL(msUrl); msUrl = null; }
    ms = new MS();
    sb = null;
    if (window.ManagedMediaSource && ms instanceof window.ManagedMediaSource) {
      video.disableRemotePlayback = true;
      video.srcObject = ms;
    } else {
      msUrl = URL.createObjectURL(ms);
      video.src = msUrl;
    }
    ms.addEventListener('sourceopen', () => {
      const mime = `video/mp4; codecs="${codec}"`;
      if (!MS.isTypeSupported(mime)) { setStatus('H.264 unsupported', 'err'); return; }
      try {
        sb = ms.addSourceBuffer(mime);
        sb.mode = 'segments';
        sb.addEventListener('updateend', onUpdateEnd);
        if (initSeg) { queue.unshift(initSeg); needInit = false; }
        pump();
      } catch (e) { setStatus('Decoder error', 'err'); }
    }, { once: true });
  }

  function trimAndCatchUp() {
    if (!video.buffered.length) return;
    const end = video.buffered.end(video.buffered.length - 1);
    const start = video.buffered.start(0);
    if (end - video.currentTime > 0.15) {
      video.currentTime = Math.max(0, end - 0.03);
    }
    if (sb && !sb.updating && video.currentTime - start > 1.8) {
      try { sb.remove(start, video.currentTime - 1.0); return true; } catch (_) {}
    }
    return false;
  }

  function onUpdateEnd() {
    if (video.paused && video.buffered.length) video.play().catch(() => {});
    if (trimAndCatchUp()) return;
    pump();
  }

  function pump() {
    if (!sb || sb.updating || !queue.length || !ms || ms.readyState !== 'open') return;
    if (queue.length > 4) queue = queue.slice(-2);
    try { sb.appendBuffer(queue.shift()); } catch (_) {}
  }

  function sendJSON(obj) {
    if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj));
  }

  function sendSize() {
    const w = Math.max(200, Math.round(window.innerWidth));
    const h = Math.max(200, Math.round(window.innerHeight));
    const scale = Math.min(4, Math.max(1, window.devicePixelRatio || 1));
    sendJSON({ type: 'size', width: w, height: h, scale });
  }

  function connect() {
    if (!token) { setStatus('Missing token', 'err'); showHud(false); return; }
    setStatus('Connecting…', '');
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    ws = new WebSocket(`${proto}//${location.host}/ws?t=${encodeURIComponent(token)}`);
    ws.binaryType = 'arraybuffer';

    ws.onopen = () => {
      reconnDelay = 500;
      setStatus('Live', 'live');
      showHud(true);
      sendSize();
    };
    ws.onmessage = (ev) => {
      if (typeof ev.data === 'string') {
        try {
          const m = JSON.parse(ev.data);
          if (m.type === 'ptr') {
            updateCursor(m.x, m.y, m.v);
          } else if (m.type === 'codec') {
            streamW = m.width || 0; streamH = m.height || 0;
            metaEl.textContent = streamW && streamH ? `${streamW}×${streamH}` : '';
            initSeg = null;
            setupMSE(m.codec);
          }
        } catch (_) {}
        return;
      }
      const bytes = new Uint8Array(ev.data);
      if (bytes.length < 2) return;
      const kind = bytes[0];
      const payload = bytes.subarray(1);
      if (kind === 1) {
        initSeg = payload;
        if (!ms) setupMSE(codec);
        needInit = false;
        queue.push(payload);
        pump();
      } else if (kind === 2 && !needInit) {
        queue.push(payload);
        pump();
      }
    };
    ws.onclose = () => {
      setStatus('Reconnecting…', 'err');
      showHud(false);
      setTimeout(connect, reconnDelay);
      reconnDelay = Math.min(3000, Math.round(reconnDelay * 1.5));
    };
    ws.onerror = () => { try { ws.close(); } catch (_) {} };
  }

  // Exact video content rect accounting for object-fit:contain
  function videoRect() {
    const vw = video.videoWidth || streamW || stage.clientWidth;
    const vh = video.videoHeight || streamH || stage.clientHeight;
    const sw = stage.clientWidth, sh = stage.clientHeight;
    const vr = vw / vh, sr = sw / sh;
    let w, h, l, t;
    if (sr > vr) { h = sh; w = sh * vr; l = (sw - w) / 2; t = 0; }
    else { w = sw; h = sw / vr; l = 0; t = (sh - h) / 2; }
    return { l, t, w, h };
  }
  function normPos(clientX, clientY) {
    const r = videoRect();
    return [
      Math.min(1, Math.max(0, (clientX - r.l) / (r.w || 1))),
      Math.min(1, Math.max(0, (clientY - r.t) / (r.h || 1)))
    ];
  }
  function updateCursor(nx, ny, visible) {
    if (!visible) { cursorEl.style.opacity = '0'; return; }
    const r = videoRect();
    const px = r.l + nx * r.w, py = r.t + ny * r.h;
    cursorEl.style.transform = `translate3d(${px - 4}px,${py - 2}px,0)`;
    cursorEl.style.opacity = '1';
  }
  function sendTouch(act, x, y, dx = 0, dy = 0) {
    sendJSON({ type: 'touch', act, x, y, dx, dy });
  }

  // Mouse / Pen Pointer Events
  let mouseDown = false, mouseMoved = false, downX = 0, downY = 0;
  stage.addEventListener('pointerdown', (e) => {
    if (e.pointerType === 'touch') return;
    if (e.clientY < 48) showHud(true);
    const [x, y] = normPos(e.clientX, e.clientY);
    if (e.button === 2) { sendTouch('right', x, y); return; }
    if (e.button !== 0) return;
    mouseDown = true; mouseMoved = false; downX = e.clientX; downY = e.clientY;
    stage.setPointerCapture(e.pointerId);
    sendTouch('down', x, y);
  });
  stage.addEventListener('pointermove', (e) => {
    if (e.pointerType === 'touch') return;
    if (e.clientY < 36) showHud(true);
    if (mouseDown) {
      const [x, y] = normPos(e.clientX, e.clientY);
      if (Math.hypot(e.clientX - downX, e.clientY - downY) > 3) mouseMoved = true;
      sendTouch('drag', x, y);
    }
  });
  stage.addEventListener('pointerup', (e) => {
    if (e.pointerType === 'touch' || !mouseDown) return;
    mouseDown = false;
    const [x, y] = normPos(e.clientX, e.clientY);
    sendTouch('up', x, y);
  });
  stage.addEventListener('contextmenu', (e) => e.preventDefault());
  stage.addEventListener('wheel', (e) => {
    e.preventDefault();
    const [x, y] = normPos(e.clientX, e.clientY);
    sendTouch('scroll', x, y, -e.deltaX, -e.deltaY);
  }, { passive: false });

  // Multi-touch (tap, drag, long-press right-click, 2-finger scroll)
  let tMode = null, tStart = null, tLast = null, longTimer = null;
  function clearLong() { if (longTimer) { clearTimeout(longTimer); longTimer = null; } }

  stage.addEventListener('touchstart', (e) => {
    e.preventDefault();
    clearLong();
    if (e.touches.length === 1) {
      const t = e.touches[0];
      if (t.clientY < 44) showHud(true);
      tMode = 'one';
      tStart = { x: t.clientX, y: t.clientY, dragged: false };
      tLast = { x: t.clientX, y: t.clientY };
      longTimer = setTimeout(() => {
        if (tMode === 'one' && tStart && !tStart.dragged) {
          const [nx, ny] = normPos(tStart.x, tStart.y);
          sendTouch('right', nx, ny);
          tMode = 'long';
        }
      }, 450);
    } else if (e.touches.length === 2) {
      tMode = 'two';
      const mx = (e.touches[0].clientX + e.touches[1].clientX) / 2;
      const my = (e.touches[0].clientY + e.touches[1].clientY) / 2;
      tLast = { x: mx, y: my };
    }
  }, { passive: false });

  stage.addEventListener('touchmove', (e) => {
    e.preventDefault();
    if (tMode === 'one' && e.touches.length === 1 && tStart) {
      const t = e.touches[0];
      const [nx, ny] = normPos(t.clientX, t.clientY);
      if (!tStart.dragged && Math.hypot(t.clientX - tStart.x, t.clientY - tStart.y) > 7) {
        clearLong();
        tStart.dragged = true;
        const [sx, sy] = normPos(tStart.x, tStart.y);
        sendTouch('down', sx, sy);
      }
      if (tStart.dragged) sendTouch('drag', nx, ny);
      tLast = { x: t.clientX, y: t.clientY };
    } else if (tMode === 'two' && e.touches.length === 2 && tLast) {
      const mx = (e.touches[0].clientX + e.touches[1].clientX) / 2;
      const my = (e.touches[0].clientY + e.touches[1].clientY) / 2;
      const dx = mx - tLast.x, dy = my - tLast.y;
      tLast = { x: mx, y: my };
      const [nx, ny] = normPos(mx, my);
      sendTouch('scroll', nx, ny, dx * 2, dy * 2);
    }
  }, { passive: false });

  stage.addEventListener('touchend', (e) => {
    e.preventDefault();
    clearLong();
    if (tMode === 'one' && tStart && tLast) {
      const [nx, ny] = normPos(tLast.x, tLast.y);
      sendTouch(tStart.dragged ? 'up' : 'tap', nx, ny);
    }
    if (e.touches.length === 0) { tMode = null; tStart = null; tLast = null; }
  }, { passive: false });

  stage.addEventListener('touchcancel', () => { clearLong(); tMode = null; tStart = null; tLast = null; });

  // ResizeObserver (handles desktop window resize & HarmonyOS NEXT foldables)
  new ResizeObserver(() => {
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(sendSize, 200);
  }).observe(document.documentElement);

  setInterval(trimAndCatchUp, 500);
  connect();
})();
</script>
</body>
</html>
"""
}
