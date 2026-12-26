import UIKit

/// Reads fingers and the Pencil, to feel like an iPad: swipe to scroll, tap to click, hold for a right-click, hold and move to drag. The Mac decides what a swipe does on a title bar or slider.
/// The Pencil drags at once, for drawing. Two fingers always scroll, and tapping with three brings up the Disconnect button.
final class Fingers {
    var send: ((Touch) -> Void)?
    var onThree: (() -> Void)?
    /// Off: nothing reaches the Mac. Three fingers still bring up the Disconnect button.
    var on = true { willSet { if !newValue { cancel() } } }

    private enum Mode { case none, waiting, ready, dragging, swiping, scrolling, three, done }
    private var mode = Mode.none
    private var start = CGPoint.zero, last = CGPoint.zero, moved = 0.0, pencil = false
    private var lock = CGPoint(x: 1, y: 1)          // a mostly straight swipe stays straight
    private var hold: DispatchWorkItem?
    private var speed = CGPoint.zero, lastTime = 0.0
    private var glide: CADisplayLink?, swallow = false
    private weak var view: UIView?
    private let ring = CAShapeLayer()

    init(_ v: UIView) {
        view = v
        ring.path = UIBezierPath(ovalIn: CGRect(x: -34, y: -34, width: 68, height: 68)).cgPath
        ring.fillColor = UIColor(white: 1, alpha: 0.18).cgColor; ring.strokeColor = UIColor(white: 1, alpha: 0.7).cgColor; ring.lineWidth = 2; ring.opacity = 0
        v.layer.addSublayer(ring)
    }

    private func tell(_ a: Touch.Act, _ p: CGPoint, dx: Double = 0, dy: Double = 0) {
        guard on, let b = (view as? Player)?.videoRect ?? view?.bounds, b.width > 0, b.height > 0 else { return }
        let x = min(max((p.x - b.minX) / b.width, 0), 1)
        let y = min(max((p.y - b.minY) / b.height, 0), 1)
        send?(Touch(a, Float(x), Float(y), dx: Float(dx), dy: Float(dy)))
    }
    private func live(_ e: UIEvent?) -> [UITouch] { (e?.allTouches ?? []).filter { $0.view === view && $0.phase != .ended && $0.phase != .cancelled } }
    private func centre(_ t: [UITouch]) -> CGPoint {
        let p = t.map { $0.location(in: view) }
        return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
    }
    /// Shows that the hold was noticed: lift for a right-click, or move to drag.
    private func showRing(_ show: Bool) {
        guard show || ring.opacity > 0 else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true); if show { ring.position = start }; CATransaction.commit()
        CATransaction.begin(); CATransaction.setAnimationDuration(0.15); ring.opacity = show && on ? 1 : 0; CATransaction.commit()
    }

    func began(_ e: UIEvent?) {
        let t = live(e)
        guard !t.isEmpty else { return }
        switch t.count {
        case 1:
            swallow = glide != nil; stopGlide()          // touching a page that is still gliding only stops it
            mode = .waiting; start = centre(t); last = start; moved = 0; pencil = t[0].type == .pencil
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.mode == .waiting else { return }
                self.mode = .ready; self.showRing(true)
            }
            hold = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
        case 2 where mode == .waiting || mode == .none:
            hold?.cancel(); stopGlide()
            mode = .scrolling; start = centre(t); last = start; moved = 0; speed = .zero; lock = CGPoint(x: 1, y: 1); lastTime = e?.timestamp ?? 0
        case 3 where mode == .waiting || (mode == .scrolling && moved < 12) || mode == .none: hold?.cancel(); mode = .three
        default: break
        }
    }

    func moved(_ e: UIEvent?) {
        let t = live(e)
        guard !t.isEmpty else { return }
        let c = centre(t), far = hypot(c.x - start.x, c.y - start.y)
        switch mode {
        case .waiting where far > (pencil ? 3 : 9):
            hold?.cancel()
            if pencil { mode = .dragging; tell(.down, start); tell(.drag, c) } else {
                mode = .swiping; tell(.swipe, start)
                let x = abs(c.x - start.x), y = abs(c.y - start.y)
                lock = CGPoint(x: y > x * 1.6 ? 0 : 1, y: x > y * 1.6 ? 0 : 1)
                // Go on from here, so the page doesn't jump by the distance it took to notice the swipe.
                last = c; speed = .zero; lastTime = e?.timestamp ?? 0
                tell(.move, c)
            }
        case .ready where far > 6:
            showRing(false); mode = .dragging
            tell(.down, start); tell(.drag, c)
        case .dragging: tell(.drag, t[0].location(in: view))
        case .swiping: follow(t[0].location(in: view), .move, e)
        case .scrolling where t.count == 2:
            moved += hypot(c.x - last.x, c.y - last.y)
            if moved > 5 { follow(c, .scroll, e) } else { last = c }
        default: break
        }
    }

    private func follow(_ c: CGPoint, _ act: Touch.Act, _ e: UIEvent?) {
        let dx = (c.x - last.x) * lock.x, dy = (c.y - last.y) * lock.y
        last = c
        let now = e?.timestamp ?? 0, dt = max(now - lastTime, 0.004); lastTime = now
        speed = CGPoint(x: speed.x * 0.5 + dx / dt * 0.5, y: speed.y * 0.5 + dy / dt * 0.5)
        tell(act, act == .scroll ? start : c, dx: dx, dy: dy)
    }

    /// The finger left a scroll: glide on if it was flicked.
    private func let_go(_ p: CGPoint, _ e: UIEvent?) {
        let flick = (e?.timestamp ?? 0) - lastTime < 0.06 && hypot(speed.x, speed.y) > 120
        tell(.lift, p, dx: flick ? 1 : 0)
        if flick { startGlide() }
    }

    func ended(_ e: UIEvent?, _ ending: Set<UITouch>) {
        let left = live(e).count, p = ending.first?.location(in: view) ?? start
        if mode == .scrolling, left < 2 {
            if moved <= 5 { tell(.right, start) } else { let_go(start, e) }
            mode = .done
        }
        guard left == 0 else { return }
        hold?.cancel(); showRing(false)
        switch mode {
        case .waiting: if !swallow { tell(.tap, start) }
        case .ready: tell(.right, start)
        case .dragging: tell(.up, p)
        case .swiping: let_go(p, e)
        case .three: onThree?()
        default: break
        }
        mode = .none
    }

    func cancel() {
        hold?.cancel(); stopGlide(); showRing(false)
        if mode == .dragging { tell(.up, last) } else if mode == .swiping || mode == .scrolling { tell(.lift, last) }
        mode = .none
    }

    private func startGlide() {
        let l = CADisplayLink(target: self, selector: #selector(step)); l.add(to: .main, forMode: .common); glide = l
    }
    private func stopGlide() {
        guard let g = glide else { return }
        g.invalidate(); glide = nil
        tell(.glide, start)
    }
    /// Slows down the way iPad pages do.
    @objc private func step(_ l: CADisplayLink) {
        let dt = max(l.targetTimestamp - l.timestamp, 0.004)
        tell(.glide, start, dx: speed.x * dt, dy: speed.y * dt)
        let k = pow(0.135, dt); speed = CGPoint(x: speed.x * k, y: speed.y * k)
        if hypot(speed.x, speed.y) < 20 { stopGlide() }
    }
}
