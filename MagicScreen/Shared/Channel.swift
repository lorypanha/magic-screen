import Foundation
import Network

/// What a link travels over: the network, an iPad's cable, or an Android device's cable.
protocol Channel: AnyObject {
    /// `changed` gets nil once the channel is open, and a reason when it ends. Both arrive on `queue`, as do the answers below.
    func open(on queue: DispatchQueue, already: Bool, _ changed: @escaping (_ ended: String?) -> Void)
    /// Exactly `n` bytes, or nil and perhaps why.
    func read(_ n: Int, _ done: @escaping (Data?, String?) -> Void)
    func write(_ d: Data, _ failed: @escaping (String) -> Void)
    func cancel()
}

final class NetChannel: Channel {
    private let c: NWConnection
    init(_ c: NWConnection) { self.c = c }
    func open(on queue: DispatchQueue, already: Bool, _ changed: @escaping (String?) -> Void) {
        c.stateUpdateHandler = { s in
            switch s {
            case .ready: changed(nil)
            case .failed(let e): changed(e.localizedDescription)
            case .cancelled: changed("The link was cut.")
            default: break
            }
        }
        if already { queue.async { changed(nil) } } else { c.start(queue: queue) }
    }
    func read(_ n: Int, _ done: @escaping (Data?, String?) -> Void) {
        c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in if let d, d.count == n { done(d, nil) } else { done(nil, e?.localizedDescription) } }
    }
    func write(_ d: Data, _ failed: @escaping (String) -> Void) { c.send(content: d, completion: .contentProcessed { if let e = $0 { failed(e.localizedDescription) } }) }
    func cancel() { c.cancel() }
}
