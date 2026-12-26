import SwiftUI
import Network
import ScreenCaptureKit
import CoreMedia

/// Finds iPads, links to one, and keeps the extra display going.
@MainActor final class Sharing: ObservableObject {
    enum State: Equatable { case looking, connecting(String), compare(code: String, name: String, agreed: Bool), on(String), returning(String) }
    struct Pad: Identifiable, Equatable { let id: String, name: String, cable: Cable.Device?, endpoint: NWEndpoint? }
    enum Size: String, CaseIterable { case larger = "Larger", standard = "Standard", more = "More space"
        var factor: Double { self == .larger ? 0.8 : self == .standard ? 1 : 1.25 } }

    @Published private(set) var state = State.looking
    @Published private(set) var pads: [Pad] = []
    @Published private(set) var problem: String?
    @Published private(set) var onCable = false
    @Published private(set) var allowed = CGPreflightScreenCaptureAccess()
    @Published private(set) var webURL: String?
    @Published private(set) var webQR: NSImage?
    private var web: WebReceiver?
    private let webQueue = DispatchQueue(label: "magicscreen.web", qos: .userInteractive)
    @Published var size = Size(rawValue: UserDefaults.standard.string(forKey: "size") ?? "") ?? .standard {
        didSet {
            guard size != oldValue else { return }
            UserDefaults.standard.set(size.rawValue, forKey: "size")
            if !peerID.isEmpty { UserDefaults.standard.set(size.rawValue, forKey: "size \(peerID)") }
            if !loadingSize, case .on = state { if web != nil { showWeb() } else { show() } }
        }
    }
    private var loadingSize = false
    private var wakeObserver: NSObjectProtocol?

    private var wifi: [Pad] = [], wired: [Pad] = []
    private var browser: NWBrowser?
    private var cableTimer: Timer?
    private var link: Link?
    private var streamer: Streamer?
    private var display: VirtualDisplay?
    private var padSize: ScreenSize?
    private var attempt = 0, failures = 0
    private var trying: Pad?, gaveUp: String?
    private var giveUp: DispatchWorkItem?
    private var chosen: String?          // the iPad to go back to after a break: its Bonjour name, or "cable" and its number

    init() {
        #if TESTCOPY
        if CommandLine.arguments.contains("--pattern") { allowed = true }
        #endif
        chosen = UserDefaults.standard.string(forKey: "chosen")
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated {
                guard let self, case .on = self.state, self.link != nil else { return }
                self.show()
            } }
        }
        look()
    }

    // MARK: Finding

    private func look() {
        guard allowed, browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: Wire.service, domain: nil), using: Wire.parameters())
        let me = Host.current().localizedName ?? "Mac"
        b.browseResultsChangedHandler = { [weak self] r, _ in
            MainActor.assumeIsolated {
                self?.wifi = r.compactMap { if case .service(let n, _, _, _) = $0.endpoint, n != me { return Pad(id: n, name: n, cable: nil, endpoint: $0.endpoint) }; return nil }.sorted { $0.name < $1.name }
                self?.refresh()
            }
        }
        b.stateUpdateHandler = { [weak self] s in
            if case .waiting = s { MainActor.assumeIsolated { self?.problem = "Magic Screen can't look on your network. Allow it in System Settings, Privacy & Security, Local Network. The cable still works." } }
        }
        b.start(queue: .main); browser = b
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkCable() } }
        t.tolerance = 1; RunLoop.main.add(t, forMode: .common); cableTimer = t
        checkCable()
    }

    /// While an iPad is connected nothing is searched for.
    private func stopLooking() { browser?.cancel(); browser = nil; cableTimer?.invalidate(); cableTimer = nil; wifi = []; wired = []; pads = [] }
    func pauseLooking() { stopWeb(); stopLooking() }
    func resumeLooking() { if link == nil { look() } }

    private func checkCable() {
        Cable.find { found in DispatchQueue.main.async { MainActor.assumeIsolated {
            guard self.browser != nil else { return }
            let before = self.wired.map(\.id)
            self.wired = found.map { Pad(id: "cable \($0.serial)", name: "\($0.kind) on the cable", cable: $0, endpoint: nil) }
            // It stopped trying, but plugging the cable in is a clear wish to go on.
            if let g = self.gaveUp, let c = UserDefaults.standard.string(forKey: "lastCable"), !before.contains(c), self.wired.contains(where: { $0.id == c }) { self.chosen = g; self.gaveUp = nil }
            self.refresh()
        } } }
    }

    private func refresh() {
        if pads != wired + wifi { pads = wired + wifi }
        switch state {
        case .looking, .returning, .connecting:
            guard let p = favourite else { return }
            // Some networks list a device but don't let anyone reach it. Don't wait for that when the cable is there.
            if link != nil, let t = trying, t.cable == nil, p.cable != nil {
                link?.cut(); link = nil; attempt += 1
                if case .connecting = state { state = .looking }
            }
            connect(p)
        default: break
        }
    }

    /// The iPad to go back to. The cable comes first: it is faster and steadier than Wi-Fi.
    private var favourite: Pad? {
        guard let c = chosen else { return nil }
        let d = UserDefaults.standard, cable = d.string(forKey: "lastCable"), name = d.string(forKey: "lastName")
        return pads.first { $0.cable != nil && ($0.id == c || $0.id == cable) } ?? pads.first { $0.cable == nil && ($0.id == c || $0.id == name) }
    }

    // MARK: Moving from Wi-Fi to the cable

    private var plugTimer: Timer?, tried: Set<String> = [], newcomer: Link?

    /// On Wi-Fi, looks now and then for a cable. On the cable there is nothing better to look for.
    private func watchForCable() {
        plugTimer?.invalidate(); plugTimer = nil; tried = []
        newcomer?.stop(); newcomer = nil
        #if TESTCOPY
        // Pulls the pretend plug.
        if onCable, let f = Cable.pretend {
            plugTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in MainActor.assumeIsolated { if !FileManager.default.fileExists(atPath: f) { t.invalidate(); self?.link?.cut("The link was cut.") } } }
            return
        }
        #endif
        guard !onCable, link != nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tryCable() } }
        t.tolerance = 0.7; RunLoop.main.add(t, forMode: .common); plugTimer = t
    }

    private func tryCable() {
        Cable.list { found in DispatchQueue.main.async { MainActor.assumeIsolated {
            // Unplugging gives a device a fresh chance.
            self.tried.formIntersection(found.map(\.serial))
            guard case .on = self.state, !self.onCable, self.newcomer == nil, let d = found.first(where: { !self.tried.contains($0.serial) && self.fits($0) }) else { return }
            self.tried.insert(d.serial)
            let wanted = self.peerID
            Cable.connect(d) { c in DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let c else { return }
                guard case .on = self.state, !self.onCable, self.newcomer == nil, self.peerID == wanted else { return c.cancel() }
                let l = self.makeLink(c); self.newcomer = l
                l.onEvent = { [weak self, weak l] e in DispatchQueue.main.async { MainActor.assumeIsolated {
                    guard let self, let l, self.newcomer === l else { return }
                    switch e {
                    // Only the very same iPad, proven by the secret both keep, may take over.
                    case .ready(let peer, let size) where peer.id == wanted:
                        self.newcomer = nil
                        let old = self.link; self.link = l
                        let p = Pad(id: "cable \(d.serial)", name: peer.name, cable: d, endpoint: nil)
                        l.onEvent = { [weak self, weak l] e in DispatchQueue.main.async { MainActor.assumeIsolated { if let self, let l, self.link === l { self.handle(e, p) } } } }
                        self.handle(.ready(peer: peer, size: size), p)
                        old?.cut()
                    case .closed: self.newcomer = nil
                    default: self.newcomer = nil; l.stop()
                    }
                } } }
                l.start(alreadyOpen: true)
            } } }
        } } }
    }

    /// Knocking on an Android device opens the app on it, so never do that to some other phone that is only charging.
    private func fits(_ d: Cable.Device) -> Bool {
        guard let m = peerModel else { return !d.android }
        guard d.android else { return false }
        func plain(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let a = plain(m), b = plain(d.kind)
        return "cable \(d.serial)" == UserDefaults.standard.string(forKey: "lastCable") || (a.count > 3 && b.count > 3 && (a.contains(b) || b.contains(a)))
    }

    private func makeLink(_ c: Channel) -> Link { Link(c, isMac: true, me: Peer(id: Me.id, name: Host.current().localizedName ?? "Mac"), secrets: SavedSecrets()) }
    private var peerID = "", peerModel: String?, peerCodec: String?, peerMaxDecode: [Int]?

    // MARK: Linking

    func connect(_ p: Pad) {
        guard link == nil else { return }
        if case .connecting = state { return }
        problem = nil; attempt += 1; trying = p; let mine = attempt
        if case .returning = state {} else { state = .connecting(p.name) }
        let open: (Channel, Bool) -> Void = { c, already in
            guard mine == self.attempt, self.link == nil else { return c.cancel() }
            let l = self.makeLink(c)
            self.link = l
            l.onEvent = { [weak self, weak l] e in
                DispatchQueue.main.async { MainActor.assumeIsolated { if let self, let l, self.link === l { self.handle(e, p) } } }
            }
            l.start(alreadyOpen: already)
        }
        if let d = p.cable {
            Cable.connect(d) { c in DispatchQueue.main.async { MainActor.assumeIsolated {
                if let c { open(c, true) } else if mine == self.attempt { self.lost(d.android ? "No answer. Open Magic Screen on it, and allow the USB accessory if it asks." : "Magic Screen isn't open on it.") }
            } } }
        } else if let e = p.endpoint { open(NetChannel(NWConnection(to: e, using: Wire.parameters())), false) }
    }

    private func handle(_ e: Link.Event, _ p: Pad) {
        #if TESTCOPY
        FileHandle.standardError.write(Data("\(Date()) \(e)\n".utf8))
        #endif
        switch e {
        case .compare(let code, let peer): state = .compare(code: code, name: peer.name, agreed: false)
        case .ready(let peer, let size):
            giveUp?.cancel(); padSize = size; failures = 0; gaveUp = nil
            chosen = p.id; UserDefaults.standard.set(p.id, forKey: "chosen")
            // The same iPad, reached either way.
            if peer.id != UserDefaults.standard.string(forKey: "lastPeer") { UserDefaults.standard.removeObject(forKey: "lastCable") }
            UserDefaults.standard.set(peer.id, forKey: "lastPeer"); UserDefaults.standard.set(peer.name, forKey: "lastName")
            if p.cable != nil { UserDefaults.standard.set(p.id, forKey: "lastCable") }
            peerID = peer.id; peerModel = peer.model; peerCodec = peer.codec; peerMaxDecode = peer.maxDecode; onCable = p.cable != nil
            if let saved = UserDefaults.standard.string(forKey: "size \(peer.id)"), let s = Size(rawValue: saved), s != self.size {
                loadingSize = true; self.size = s; loadingSize = false
            }
            state = .on(peer.name); deviceName = peer.name; stopLooking()
            serial = peer.id.utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) } | 1
            show(); watchForCable()
        case .message(let kind, let body):
            if kind == .size, let s = try? JSONDecoder().decode(ScreenSize.self, from: body), s.isSane, s != padSize { padSize = s; show() }
            if kind == .brightness, body.count == 4 { let v = Double(Float(bitPattern: Frame.read(body))); if v.isFinite { brightness = min(max(v, 0), 1) } }
        case .closed(let why):
            if why == nil, case .on = state { return stop() }       // ended on the iPad
            lost(why)
        }
    }

    func agree() {
        guard case .compare(let c, let n, _) = state else { return }
        state = .compare(code: c, name: n, agreed: true); link?.agree()
    }

    /// Ends it on purpose. It won't come back by itself.
    func stop() {
        stopWeb()
        chosen = nil; gaveUp = nil; UserDefaults.standard.removeObject(forKey: "chosen")
        attempt += 1; giveUp?.cancel()
        link?.stop(); link = nil; watchForCable()
        endPicture(); display = nil
        letGo()
        state = .looking; look(); refresh()
    }

    /// Gives an Android device on the cable back to file transfer, once the goodbye has left.
    private func letGo() { if peerModel != nil, onCable { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Android.release() } } }

    /// The link broke. If it was running, the display stays for a little while, so windows on it don't jump about.
    private func lost(_ why: String?) {
        link?.stop(); link = nil; attempt += 1; watchForCable()
        endPicture()
        if display != nil {
            if case .on(let n) = state {
                state = .returning(n)
                let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.display = nil; self?.state = .looking; self?.problem = "Lost \(n). It reconnects when Magic Screen is open on it." } }
                giveUp = w; DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
            }
        } else {
            state = .looking; problem = why
            // Don't keep knocking: stop after a refusal, or three tries that lead nowhere.
            failures += 1
            if why == nil || failures >= 3 { gaveUp = why == nil ? nil : chosen; chosen = nil; failures = 0 }
        }
        // Start a fresh search, a moment later, so an old answer isn't used again.
        stopLooking()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self.link == nil { self.look() } }
    }

    // MARK: The picture

    private var serial: UInt32 = 1, deviceName = "iPad"
    private var showing = 0
    private var pointer: Pointer?
    @Published private(set) var touchAllowed = AXIsProcessTrusted()

    /// Makes or changes the display, then starts sending it.
    private func show() {
        guard let s = padSize, let link else { return }
        endPicture()
        showing += 1; let mine = showing
        func even(_ v: Double) -> Int { Int(v / 2) * 2 }
        // Half the device's real pixels: an iPad's own size, and a roomier desktop than an iPhone's tiny one, both perfectly sharp.
        // Android tablets often have fewer pixels, and half of those would leave a tiny desktop. Must match Fingers.tell in the Android app.
        let side = max(s.width, s.height) * s.scale / 2, roomier = peerModel != nil ? max(1, 1120 / side) : 1
        let k = max(1.0, s.scale / 2) * size.factor * roomier
        let points = CGSize(width: even(s.width * k), height: even(s.height * k))
        if let d = display { if d.points != points, !d.resize(points) { display = nil } }
        if display == nil { display = VirtualDisplay(name: deviceName, serial: serial, points: points) }
        guard let display else { stop(); problem = "macOS would not add an extra display."; return }
        let st = Streamer(queue: link.queue); streamer = st
        st.onFrame = { [weak link] f in link?.send(.video, f.packed()) }
        st.onStop = { [weak self] byPerson in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.showing == mine else { return }
                if byPerson { self.stop() } else { self.lost(nil) }
            } }
        }
        let id = display.id, hand = Pointer { CGDisplayBounds(id) }; pointer = hand
        let aim = Aim()
        hand.target = { aim.target($0, inside: $1) }; hand.drags = { aim.drags($0) }
        let a = Arrow(bounds: { CGDisplayBounds(id) }) { [weak link] k, d in link?.queue.async { link?.send(k, d) } }; arrow = a
        hand.onTouch = { [weak a] in DispatchQueue.main.async { MainActor.assumeIsolated { a?.hide() } } }
        keys = BrightnessKeys(mine: { CGDisplayBounds(id).contains(CGEvent(source: nil)?.location ?? .zero) }) { [weak self] d in self?.setBrightness((self?.brightness ?? 0.5) + d) }
        keys?.start()
        #if TESTCOPY
        hand.allowed = { true }
        hand.post = { e in FileHandle.standardError.write(Data("touch \(e.type.rawValue) at \(Int(e.location.x - CGDisplayBounds(id).minX)),\(Int(e.location.y - CGDisplayBounds(id).minY)) clicks \(e.getIntegerValueField(.mouseEventClickState)) wheel \(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))\n".utf8)) }
        #endif
        link.queue.async { [weak st] in link.onFast = { k, d in
            if k == .touch { if let t = Touch(d) { hand.queue.async { hand.handle(t) } } } else if k == .ack { st?.confirm(Frame.read(d)) } else if k == .needKey { st?.restartPicture() }
        } }
        // Never more pixels than the device has, or than its hardware decoder can sustain at 60 fps.
        let rawW = even(min(s.width * s.scale, points.width * 2)), rawH = even(min(s.height * s.scale, points.height * 2))
        let (w, h) = Sharing.fitSize(width: rawW, height: rawH, limit: peerMaxDecode)
        let codec: CMVideoCodecType = peerCodec == "avc" ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        Task {
            do { try await st.start(display: display.id, width: w, height: h, codec: codec) }
            catch {
                guard self.showing == mine else { return }
                self.stop()
                self.allowed = CGPreflightScreenCaptureAccess()
                self.problem = error.localizedDescription
            }
        }
        #if TESTCOPY
        report(st)
        if CommandLine.arguments.contains("--demo") {
            // A pretend mouse in the middle for a few seconds, in place of the real one; and a dimmer screen.
            a.stop(); var n = 0
            Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { t in MainActor.assumeIsolated {
                n += 1; if n > 32 { t.invalidate() }
                let b = CGDisplayBounds(id); a.moved(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: b.midX, y: b.midY), mouseButton: .left)); if n == 8 { self.setBrightness(0.2) }
            } }
        }
        #endif
    }

    /// Fits a capture size inside the device's hardware decode ceiling, preserving aspect ratio and even 4:2:0 dimensions.
    nonisolated static func fitSize(width: Int, height: Int, limit: [Int]?) -> (Int, Int) {
        guard let limit, limit.count == 2, limit[0] >= 320, limit[1] >= 240 else { return (width, height) }
        // Match the ceiling's orientation to the capture: a decoder's budget is pixel area per second, regardless of rotation.
        let (maxW, maxH) = (height > width) == (limit[1] > limit[0]) ? (limit[0], limit[1]) : (limit[1], limit[0])
        guard width > maxW || height > maxH else { return (width, height) }
        let k = min(Double(maxW) / Double(width), Double(maxH) / Double(height))
        let w = max(16, Int((Double(width) * k).rounded()) & ~1)
        let h = max(16, Int((Double(height) * k).rounded()) & ~1)
        return (w, h)
    }

    private func endPicture() {
        showing += 1
        if let p = pointer { pointer = nil; p.queue.async { p.release(); p.onTouch = nil } }
        arrow?.stop(); arrow = nil; keys?.stop(); keys = nil
        guard let s = streamer else { return }
        streamer = nil; s.finish()
    }

    private var arrow: Arrow?, keys: BrightnessKeys?

    /// 0 to 1, as the device last told or was told.
    @Published private(set) var brightness = 0.5
    func setBrightness(_ v: Double) {
        let new = min(max(v, 0), 1)
        guard let link, new != brightness else { return }
        brightness = new
        link.queue.async { link.send(.brightness, Arrow.pack([new])) }
    }

    // MARK: Universal Web Receiver (HarmonyOS 5+, Linux, ChromeOS, any browser)

    func startWeb() {
        guard web == nil, link == nil else { return }
        let w = WebReceiver()
        w.onConnect = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.web === w else { return }
                self.padSize = s; self.peerID = "web"; self.peerModel = nil; self.peerCodec = "avc"; self.peerMaxDecode = [1920, 1080]
                self.onCable = false; self.deviceName = "Browser"; self.serial = 0x57454201
                self.state = .on("Browser"); self.stopLooking(); self.showWeb()
            } }
        }
        w.onSize = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.web === w, s.isSane, s != self.padSize else { return }
                self.padSize = s; self.showWeb()
            } }
        }
        w.onTouch = { [weak self] t in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, let hand = self.pointer else { return }
                hand.queue.async { hand.handle(t) }
            } }
        }
        w.onDisconnect = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.web === w else { return }
                self.stop()
            } }
        }
        guard let info = w.start() else { problem = "Could not start the browser receiver on port \(WebReceiver.port)."; return }
        web = w; webURL = info.url; webQR = info.qr; problem = nil
    }

    func stopWeb() {
        guard let w = web else { return }
        web = nil; webURL = nil; webQR = nil
        w.onConnect = nil; w.onSize = nil; w.onTouch = nil; w.onDisconnect = nil; w.onNeedKey = nil
        w.stop()
    }

    private func showWeb() {
        guard let s = padSize, let web else { return }
        endPicture()
        showing += 1; let mine = showing
        func even(_ v: Double) -> Int { Int(v / 2) * 2 }
        let k = max(1.0, s.scale / 2) * size.factor
        let points = CGSize(width: max(even(s.width * k), 640), height: max(even(s.height * k), 360))
        if let d = display { if d.points != points, !d.resize(points) { display = nil } }
        if display == nil { display = VirtualDisplay(name: "Browser", serial: serial, points: points) }
        guard let display else { stop(); problem = "macOS would not add an extra display."; return }
        let rawW = even(min(s.width * s.scale, points.width * 2)), rawH = even(min(s.height * s.scale, points.height * 2))
        let (w, h) = Sharing.fitSize(width: rawW, height: rawH, limit: peerMaxDecode)
        let st = Streamer(queue: webQueue); streamer = st
        web.onNeedKey = { [weak st, weak self] in self?.webQueue.async { st?.restartPicture() } }
        st.onFrame = { [weak web, weak st] f in
            web?.sendFrame(f, width: w, height: h)
            st?.confirm(f.number)
        }
        st.onStop = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { guard let self, self.showing == mine else { return }; self.stop() } }
        }
        let id = display.id, hand = Pointer { CGDisplayBounds(id) }; pointer = hand
        let aim = Aim(); hand.target = { aim.target($0, inside: $1) }; hand.drags = { aim.drags($0) }
        let a = Arrow(bounds: { CGDisplayBounds(id) }) { [weak web] kind, d in
            guard kind == .pointer else { return }
            if d.count >= 8 {
                let x = Float(bitPattern: Frame.read(d)), y = Float(bitPattern: Frame.read(d.dropFirst(4)))
                web?.sendPointer(x: x, y: y, visible: true)
            } else { web?.sendPointer(x: 0, y: 0, visible: false) }
        }
        arrow = a
        hand.onTouch = { [weak a] in DispatchQueue.main.async { MainActor.assumeIsolated { a?.hide() } } }
        Task {
            do { try await st.start(display: display.id, width: w, height: h, codec: kCMVideoCodecType_H264) }
            catch {
                guard self.showing == mine else { return }
                self.stop(); self.allowed = CGPreflightScreenCaptureAccess(); self.problem = error.localizedDescription
            }
        }
    }

    // MARK: Permission

    func askPermission() {
        if CGRequestScreenCaptureAccess() { allowed = true; look(); return }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
    func askTouch() {
        touchAllowed = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        // Switched on in System Settings while we wait: notice it, then stop looking.
        guard !touchAllowed else { return }
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in MainActor.assumeIsolated {
            tries += 1
            if let s = self, AXIsProcessTrusted() { s.touchAllowed = true; s.keys?.start(); t.invalidate() } else if tries > 120 || self == nil { t.invalidate() }
        } }
    }
    func checkPermission() { touchAllowed = AXIsProcessTrusted(); if !allowed, CGPreflightScreenCaptureAccess() { allowed = true; look() } }
    func reopen() {
        let c = NSWorkspace.OpenConfiguration(); c.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: c) { _, _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
    /// Says goodbye, but remembers the iPad for next time.
    func quit() { stopWeb(); link?.stop(); display = nil; let cable = peerModel != nil && onCable; letGo(); DispatchQueue.main.asyncAfter(deadline: .now() + (cable ? 1 : 0.2)) { NSApp.terminate(nil) } }

    #if TESTCOPY
    private func report(_ s: Streamer) {
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak s] t in
            guard let s else { return t.invalidate() }
            FileHandle.standardError.write(Data("pictures \(s.encoded) KB \(s.bytes / 1000) average trip \(String(format: "%.1f", s.trips * 1000 / Double(max(s.confirmed, 1)))) ms, slowest \(Int(s.worstTrip * 1000)) ms\n".utf8))
        }
    }
    #endif
}
