import Foundation
import CoreGraphics
import ApplicationServices

/// Turns touches into mouse events on the extra display. Works on its own queue, so looking at what is under a finger never holds up the picture.
final class Pointer {
    static let mark: Int64 = 0x4D5343          // on every event made here, to tell them from the real mouse
    let queue = DispatchQueue(label: "magicscreen.pointer", qos: .userInteractive)

    var bounds: () -> CGRect
    var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    var allowed: () -> Bool = { AXIsProcessTrusted() }
    var target: (CGPoint, CGRect) -> CGPoint = { p, _ in p }
    var drags: (CGPoint) -> Bool = { _ in true }
    /// A finger is in use, so the pointer can go.
    var onTouch: (() -> Void)?

    private enum Swipe { case none, drag, scroll }
    private var swipe = Swipe.none, scrolling = false, gliding = false
    private var held = false, place = CGPoint.zero, anchor = CGPoint.zero
    private var lastDown = (time: 0.0, finger: CGPoint.zero, at: CGPoint.zero, count: 0)
    private var restX = 0.0, restY = 0.0

    init(bounds: @escaping () -> CGRect) { self.bounds = bounds }

    func handle(_ t: Touch, now: Double = ProcessInfo.processInfo.systemUptime) {
        guard allowed() else { return }
        let b = bounds()
        guard b.width > 1, b.height > 1 else { return }
        let p = CGPoint(x: b.minX + Double(t.x) * (b.width - 1), y: b.minY + Double(t.y) * (b.height - 1))
        if t.act != .glide { onTouch?() }
        switch t.act {
        case .tap:
            release()
            // A second tap goes exactly where the first one did, so double-taps are easy.
            let again = now - lastDown.time < 0.45 && hypot(p.x - lastDown.finger.x, p.y - lastDown.finger.y) < 26
            let at = again ? lastDown.at : target(p, b)
            lastDown = (now, p, at, again ? min(lastDown.count + 1, 3) : 1)
            mouse(.mouseMoved, at); mouse(.leftMouseDown, at); mouse(.leftMouseUp, at)
        case .down:
            release(); press(p, now)
        case .drag: if held { mouse(.leftMouseDragged, p) }
        case .up: if held { mouse(.leftMouseUp, p); held = false }
        case .right:
            release()
            mouse(.mouseMoved, p); mouse(.rightMouseDown, p, .right); mouse(.rightMouseUp, p, .right)
        case .swipe:
            release()
            anchor = p; restX = 0; restY = 0
            if drags(p) { swipe = .drag; press(p, now) } else { swipe = .scroll; mouse(.mouseMoved, p) }
        case .scroll:
            // Two fingers always scroll, wherever they are.
            if swipe != .scroll { release(); swipe = .scroll; anchor = p; restX = 0; restY = 0; mouse(.mouseMoved, p) }
            wheel(t)
        case .move: if swipe == .drag { if held { mouse(.leftMouseDragged, p) } } else if swipe == .scroll { wheel(t) }
        case .lift:
            // dx is 1 when the page will go on gliding.
            if swipe == .drag { release() } else if swipe == .scroll { endScroll(); if t.dx == 0 { swipe = .none } }
        case .glide:
            guard swipe == .scroll else { return }
            if t.dx == 0, t.dy == 0 { endGlide(); swipe = .none } else { wheel(t, glide: true) }
        }
    }

    private func press(_ p: CGPoint, _ now: Double) {
        lastDown = (now, p, p, 1)
        mouse(.mouseMoved, p); mouse(.leftMouseDown, p); held = true
    }

    /// Never leaves the button held down or a scroll unfinished, whatever happens to the link.
    func release() {
        if held { held = false; mouse(.leftMouseUp, place) }
        endScroll(); endGlide(); swipe = .none
    }

    private func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton = .left) {
        place = p
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        if type != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: Int64(button == .right ? 1 : max(lastDown.count, 1))) }
        send(e)
    }

    // MARK: Scrolling, told the way a trackpad does, so apps scroll smoothly and bounce at the ends

    private func wheel(_ t: Touch, glide: Bool = false) {
        restX += Double(t.dx); restY += Double(t.dy)
        let x = restX.rounded(.towardZero), y = restY.rounded(.towardZero)
        restX -= x; restY -= y
        guard x != 0 || y != 0 else { return }
        if glide { scroll(x, y, phase: 0, glide: gliding ? 2 : 1); gliding = true } else { scroll(x, y, phase: scrolling ? 2 : 1, glide: 0); scrolling = true }
    }
    private func endScroll() { if scrolling { scrolling = false; scroll(0, 0, phase: 4, glide: 0) } }
    private func endGlide() { if gliding { gliding = false; scroll(0, 0, phase: 0, glide: 3) } }
    private func scroll(_ x: Double, _ y: Double, phase: Int64, glide: Int64) {
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0) else { return }
        e.location = anchor
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase); e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: glide)
        send(e)
    }

    private func send(_ e: CGEvent) { e.setIntegerValueField(.eventSourceUserData, value: Pointer.mark); post(e) }
}
