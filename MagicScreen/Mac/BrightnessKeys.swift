import AppKit

/// While the pointer is on the extra display, the Mac's brightness keys dim that device instead of the Mac. Every other key passes straight through, unread and unrecorded.
@MainActor final class BrightnessKeys {
    private let mine: () -> Bool, step: (Double) -> Void
    private var tap: CFMachPort?, source: CFRunLoopSource?

    /// `mine` says whether the keys belong to the device right now. Needs the same Accessibility permission as touch.
    init(mine: @escaping () -> Bool, step: @escaping (Double) -> Void) { self.mine = mine; self.step = step }

    func start() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let kinds = CGEventMask(1 << 14 | 1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: kinds, callback: { _, type, e, me in
            let keys = Unmanaged<BrightnessKeys>.fromOpaque(me!).takeUnretainedValue()
            return MainActor.assumeIsolated { keys.take(type, e) } ? nil : Unmanaged.passUnretained(e)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        source = CFMachPortCreateRunLoopSource(nil, tap, 0); CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
    }

    /// True keeps the key from reaching macOS.
    private func take(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let tap { CGEvent.tapEnable(tap: tap, enable: true) }; return false }
        guard let k = BrightnessKeys.read(type, e), mine() else { return false }
        if k.down { step(k.up ? 1.0 / 16 : -1.0 / 16) }
        return true
    }

    /// Some keyboards send these as a system event, others as key 144 and 145.
    nonisolated static func read(_ type: CGEventType, _ e: CGEvent) -> (up: Bool, down: Bool)? {
        if type == .keyDown || type == .keyUp {
            let c = e.getIntegerValueField(.keyboardEventKeycode)
            return c == 144 || c == 145 ? (c == 144, type == .keyDown) : nil
        }
        guard type.rawValue == 14, let n = NSEvent(cgEvent: e), n.subtype.rawValue == 8 else { return nil }
        let key = n.data1 >> 16 & 0xffff, state = n.data1 >> 8 & 0xff
        return key == 2 || key == 3 ? (key == 2, state == 0x0a) : nil
    }
}
