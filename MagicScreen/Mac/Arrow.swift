import AppKit

/// Tells the device where the Mac's pointer is and what it looks like, and the device draws it. That way the picture never has to be sent again just
/// because the pointer moved, and hiding it for touch changes nothing in the screen capture.
@MainActor final class Arrow {
    private let bounds: () -> CGRect, send: (Kind, Data) -> Void
    private var watches: [Any] = [], shown = false, shape = Data(), checked = 0.0, again: DispatchWorkItem?

    init(bounds: @escaping () -> CGRect, send: @escaping (Kind, Data) -> Void) {
        self.bounds = bounds; self.send = send
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let w = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: { [weak self] e in MainActor.assumeIsolated { self?.moved(e.cgEvent) } }) { watches.append(w) }
        if let w = NSEvent.addLocalMonitorForEvents(matching: kinds, handler: { [weak self] e in MainActor.assumeIsolated { self?.moved(e.cgEvent) }; return e }) { watches.append(w) }
        moved(CGEvent(source: nil))
    }
    func stop() { watches.forEach(NSEvent.removeMonitor); watches = []; again?.cancel() }

    /// A finger is in use.
    func hide() { guard shown else { return }; shown = false; send(.pointer, Data()) }

    func moved(_ e: CGEvent?) {
        guard let e, e.getIntegerValueField(.eventSourceUserData) != Pointer.mark else { return }          // made by a finger
        let b = bounds(), p = e.location
        guard b.width > 1, b.contains(p) else { return hide() }
        look(b)
        shown = true
        send(.pointer, Arrow.pack([(p.x - b.minX) / b.width, (p.y - b.minY) / b.height]))
        // Once more when it rests: the shape often changes just after it arrives.
        again?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { guard let self, self.shown else { return }; self.checked = 0; self.look(self.bounds()) } }
        again = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: w)
    }

    private func look(_ b: CGRect) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - checked > 0.06 else { return }
        checked = now
        let c = NSCursor.currentSystem ?? .arrow, i = c.image, reps = i.representations
        // Two pixels a point is as sharp as the picture.
        guard i.size.width > 0, i.size.height > 0, let best = reps.min(by: { abs(Double($0.pixelsWide) - i.size.width * 2) < abs(Double($1.pixelsWide) - i.size.width * 2) }),
              let g = best.cgImage(forProposedRect: nil, context: nil, hints: nil), let png = NSBitmapImageRep(cgImage: g).representation(using: .png, properties: [:]), png.count < 300_000 else { return }
        let d = Arrow.pack([c.hotSpot.x / b.width, c.hotSpot.y / b.height, i.size.width / b.width, i.size.height / b.height]) + png
        if d != shape { shape = d; send(.cursor, d) }
    }

    static func pack(_ v: [Double]) -> Data { var d = Data(); for x in v { Frame.put(Float(x).bitPattern, &d) }; return d }
}
