import SwiftUI
import Network

#if targetEnvironment(macCatalyst)
private let onMacCopy = true
#else
private let onMacCopy = false
#endif

/// Waits for the Mac, then feeds the pictures to the screen.
@MainActor final class Receiver: ObservableObject {
    enum State: Equatable { case waiting, compare(code: String, name: String, agreed: Bool), on(String) }
    @Published private(set) var state = State.waiting
    @Published private(set) var problem: String?
    let player = Player()
    #if targetEnvironment(macCatalyst)
    static let name = "Stand-in"
    #else
    static let name = UIDevice.current.name
    #endif

    private var listener: NWListener?
    private var link: Link?              // the one on screen
    private var guest: Link?             // one that is still introducing itself
    private var active = false

    init() {
        NotificationCenter.default.addObserver(forName: UIScreen.brightnessDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            // Changed on the iPad itself, so the Mac's slider follows. Our own changes come back here too, and are the same.
            MainActor.assumeIsolated { self?.brightnessLater() }
        }
        player.fingers.on = touch
        player.fingers.send = { [weak self] t in
            guard let l = self?.link else { return }
            let d = t.packed(); l.queue.async { l.send(.touch, d) }
        }
        player.fingers.onThree = { [weak self] in self?.showBar(4) }
        player.onSize = { [weak self] s in
            guard let l = self?.link, let d = try? JSONEncoder().encode(s) else { return }
            l.queue.async { l.send(.size, d) }
        }
    }

    @Published var touch = UserDefaults.standard.object(forKey: "touch") as? Bool ?? true {
        didSet { UserDefaults.standard.set(touch, forKey: "touch"); player.fingers.on = touch }
    }

    /// The Disconnect button, for a few seconds.
    @Published private(set) var bar = false
    private var barTimer: DispatchWorkItem?
    func showBar(_ seconds: Double) {
        bar = true; barTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.bar = false }
        barTimer = w; DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func wake() { active = true; listen() }

    /// In the background iPadOS would freeze the app anyway. Let go cleanly, use nothing, and the Mac waits a moment for us.
    func sleep() {
        active = false
        listener?.cancel(); listener = nil
        guest?.cut(); guest = nil; link?.cut(); link = nil
        end()
    }

    /// Closes the door fully before opening it again: the cable always knocks on the same port, so that port has to be free.
    private func relisten() {
        guard let old = listener else { return listen() }
        listener = nil
        old.newConnectionHandler = { $0.cancel() }
        old.stateUpdateHandler = { [weak self] s in if case .cancelled = s { MainActor.assumeIsolated { self?.listen() } } }
        old.cancel()
    }

    /// While the Mac is connected, only the door for the cable stays open. It isn't announced, so the Wi-Fi radio stays calm.
    private func listen(attempt: Int = 0) {
        guard active, listener == nil else { return }
        let quiet = link != nil, anyPort = !quiet && attempt >= 5          // another app keeps the port: Wi-Fi still works on any other
        let p = Wire.parameters(); p.allowLocalEndpointReuse = true; p.includePeerToPeer = !quiet
        guard let l = try? NWListener(using: p, on: anyPort ? .any : NWEndpoint.Port(rawValue: Wire.port)!) else { return }
        if !quiet { l.service = NWListener.Service(name: Receiver.name, type: Wire.service) }
        l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.greet(c) } }
        l.stateUpdateHandler = { [weak self, weak l] s in
            MainActor.assumeIsolated {
                guard let self, let l, self.listener === l else { return }
                switch s {
                case .ready: self.problem = nil
                case .waiting: self.problem = "Allow Local Network for Magic Screen in Settings to use Wi-Fi. The cable still works."
                case .failed:
                    l.cancel(); self.listener = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.listen(attempt: attempt + 1) }
                default: break
                }
            }
        }
        l.start(queue: .main); listener = l
    }

    private func greet(_ c: NWConnection) {
        // One at a time, and nobody can interrupt while a code is being compared.
        guard guest == nil else { return c.cancel() }
        let size = Player.currentSize(player)
        guard size.isSane else { return c.cancel() }
        let l = Link(c, isMac: false, me: Peer(id: Me.id, name: Receiver.name), size: size, secrets: SavedSecrets())
        guest = l
        let player = player
        l.onEvent = { [weak self, weak l] e in
            guard let l else { return }
            if case .message(.video, let d) = e {
                // Straight to the screen, without waking the rest of the app.
                guard let f = Frame(d) else { return }
                if !player.show(f) { l.send(.needKey) }
                var n = Data(); Frame.put(f.number, &n); l.send(.ack, n)
                return
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(e, l) } }
        }
        l.start()
    }

    private func handle(_ e: Link.Event, _ l: Link) {
        guard l === guest || l === link else { return }
        switch e {
        case .compare(let code, let peer):
            // Someone new can't take over a screen that is in use.
            if link != nil { guest = nil; l.stop() } else { state = .compare(code: code, name: peer.name, agreed: false) }
        case .ready(let peer, _):
            let moving = link != nil          // from Wi-Fi to the cable
            link?.cut(); link = l; guest = nil
            state = .on(peer.name)
            player.isUserInteractionEnabled = true
            if moving { player.fingers.cancel() } else { showBar(5) }
            UIApplication.shared.isIdleTimerDisabled = true
            player.setNeedsLayout(); tellBrightness()
            // Being findable without a network makes the Wi-Fi radio hop between channels, which delays pictures. Stop while in use.
            relisten()
        case .closed:
            if l === guest { guest = nil; if link == nil { state = .waiting; listen() } } else { link = nil; end() }
        case .message(let k, let d):
            guard l === link else { return }
            if k == .pointer { player.pointer(d) } else if k == .cursor { player.cursor(d) }
            else if k == .brightness, d.count == 4 {
                let v = Float(bitPattern: Frame.read(d)); guard v.isFinite else { return }
                if before == nil { before = UIScreen.main.brightness }
                UIScreen.main.brightness = CGFloat(min(max(v, 0), 1))
                if onMacCopy { NSLog("Magic Screen: brightness %.2f", v) }
            }
        }
    }

    func agree() {
        guard case .compare(let c, let n, _) = state else { return }
        state = .compare(code: c, name: n, agreed: true); guest?.agree()
    }
    func stop() { guest?.stop(); guest = nil; link?.stop(); link = nil; end() }

    private var brightnessWait: DispatchWorkItem?
    private func brightnessLater() {
        brightnessWait?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.tellBrightness() } }
        brightnessWait = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }
    // The iPad's own brightness, given back afterwards.
    private var before: CGFloat?
    private func tellBrightness() {
        guard let l = link else { return }
        var d = Data(); Frame.put(Float(UIScreen.main.brightness).bitPattern, &d); l.queue.async { l.send(.brightness, d) }
    }

    private func end() { if let b = before { before = nil; UIScreen.main.brightness = b }; state = .waiting; player.fingers.cancel(); player.isUserInteractionEnabled = false; bar = false; barTimer?.cancel(); player.clear(); UIApplication.shared.isIdleTimerDisabled = false; relisten() }
}
