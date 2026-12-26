import SwiftUI
import Network
import IOKit.pwr_mgt

/// Lets this Mac receive an extra screen from another Mac or PC.
@MainActor final class MacReceiver: ObservableObject {
    enum State: Equatable { case idle, waiting, compare(code: String, name: String, agreed: Bool), on(String) }
    @Published private(set) var state = State.idle
    @Published private(set) var problem: String?
    let player = MacPlayer()

    private var listener: NWListener?
    private var link: Link?
    private var guest: Link?
    private var active = false
    private var awake: IOPMAssertionID = 0

    init() {
        player.onSize = { [weak self] s in
            guard let l = self?.link, let d = try? JSONEncoder().encode(s) else { return }
            l.queue.async { l.send(.size, d) }
        }
        player.onTouch = { [weak self] t in
            guard let l = self?.link else { return }
            let d = t.packed()
            l.queue.async { l.send(.touch, d) }
        }
    }

    func start() {
        guard !active else { return }
        active = true; problem = nil; state = .waiting
        listen()
    }

    func stop() {
        active = false; problem = nil
        listener?.newConnectionHandler = { $0.cancel() }
        listener?.stateUpdateHandler = nil
        listener?.cancel(); listener = nil
        guest?.stop(); guest = nil
        link?.stop(); link = nil
        releaseAwake()
        player.clear()
        state = .idle
    }

    func disconnect() {
        guest?.stop(); guest = nil
        link?.stop(); link = nil
        end()
    }

    func agree() {
        guard case .compare(let c, let n, _) = state else { return }
        state = .compare(code: c, name: n, agreed: true)
        guest?.agree()
    }

    private func relisten() {
        guard active else { return }
        guard let old = listener else { return listen() }
        listener = nil
        old.newConnectionHandler = { $0.cancel() }
        old.stateUpdateHandler = { [weak self] s in if case .cancelled = s { MainActor.assumeIsolated { self?.listen() } } }
        old.cancel()
    }

    private func listen(attempt: Int = 0) {
        guard active, listener == nil else { return }
        let quiet = link != nil, anyPort = !quiet && attempt >= 5
        let p = Wire.parameters(); p.allowLocalEndpointReuse = true; p.includePeerToPeer = !quiet
        guard let l = try? NWListener(using: p, on: anyPort ? .any : NWEndpoint.Port(rawValue: Wire.port)!) else { return }
        let name = Host.current().localizedName ?? "Mac"
        if !quiet { l.service = NWListener.Service(name: name, type: Wire.service) }
        l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.greet(c) } }
        l.stateUpdateHandler = { [weak self, weak l] s in
            MainActor.assumeIsolated {
                guard let self, let l, self.listener === l else { return }
                switch s {
                case .ready: self.problem = nil
                case .waiting: self.problem = "Allow Local Network for Magic Screen in System Settings to receive over Wi-Fi."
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
        guard active, guest == nil else { return c.cancel() }
        let size = MacPlayer.currentSize(player)
        guard size.isSane else { return c.cancel() }
        let l = Link(c, isMac: false, me: Peer(id: Me.id, name: Host.current().localizedName ?? "Mac"), size: size, secrets: SavedSecrets())
        guest = l
        let player = player
        l.onEvent = { [weak self, weak l] e in
            guard let l else { return }
            if case .message(.video, let d) = e {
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
            if link != nil { guest = nil; l.stop() } else { state = .compare(code: code, name: peer.name, agreed: false) }
        case .ready(let peer, _):
            link?.cut(); link = l; guest = nil
            state = .on(peer.name)
            keepAwake()
            player.needsLayout = true
            relisten()
        case .closed:
            if l === guest { guest = nil; if link == nil { state = active ? .waiting : .idle; listen() } }
            else { link = nil; end() }
        case .message(let k, let d):
            guard l === link else { return }
            if k == .pointer { player.pointer(d) } else if k == .cursor { player.cursor(d) }
        }
    }

    private func keepAwake() {
        guard awake == 0 else { return }
        var a: IOPMAssertionID = 0
        if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Magic Screen is receiving an extra display" as CFString, &a) == kIOReturnSuccess { awake = a }
    }

    private func releaseAwake() {
        if awake != 0 { IOPMAssertionRelease(awake); awake = 0 }
    }

    private func end() {
        releaseAwake()
        player.clear()
        state = active ? .waiting : .idle
        if active { relisten() }
    }
}
