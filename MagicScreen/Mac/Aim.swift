import Foundation
import AppKit
import ApplicationServices

/// Looks at what is under a finger, so touch suits a Mac: taps that just miss a small button still hit it, and a swipe scrolls or drags as the place asks for.
/// Every look is short: an app that doesn't answer in time is treated as if nothing was found.
final class Aim {
    private let system = AXUIElementCreateSystemWide()
    private var webby: [pid_t: Bool] = [:]
    init() { AXUIElementSetMessagingTimeout(system, 0.03) }

    private static let press: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXLink", "AXDisclosureTriangle", "AXComboBox", "AXIncrementor", "AXColorWell", "AXMenuBarItem", "AXMenuItem", "AXDockItem", "AXTextField", "AXSwitch"]
    private static let text: Set<String> = ["AXTextArea"]
    private static let grab: Set<String> = ["AXSlider", "AXScrollBar", "AXValueIndicator", "AXSplitter", "AXHandle", "AXGrowArea", "AXColorWell", "AXDockItem", "AXToolbar", "AXTabGroup", "AXMenuBar", "AXRuler", "AXLayoutArea", "AXLayoutItem"]
    private static let scrolls: Set<String> = ["AXScrollArea", "AXWebArea", "AXTable", "AXOutline", "AXList", "AXBrowser", "AXCollection", "AXMenu"]

    private func at(_ p: CGPoint) -> AXUIElement? {
        var e: AXUIElement?
        return AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &e) == .success ? e : nil
    }
    private func text(_ e: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v as? String ?? "" : ""
    }
    private func parent(_ e: AXUIElement) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &v) == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    private func frame(_ e: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?, o = CGPoint.zero, z = CGSize.zero
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &p) == .success, AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &s) == .success,
              let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &z), z.width > 0, z.height > 0 else { return nil }
        return CGRect(origin: o, size: z)
    }

    /// Something to press here, itself or one step up (an icon inside its button).
    private func pressable(_ e: AXUIElement) -> AXUIElement? {
        if Self.press.contains(text(e, kAXRoleAttribute)) { return e }
        if let q = parent(e), Self.press.contains(text(q, kAXRoleAttribute)) { return q }
        return nil
    }

    /// Where a tap at `p` should land: `p` itself, or the edge of a button a finger's width away.
    func target(_ p: CGPoint, inside b: CGRect) -> CGPoint {
        let end = ProcessInfo.processInfo.systemUptime + 0.045
        guard let e = at(p) else { return p }
        if Self.text.contains(text(e, kAXRoleAttribute)) || pressable(e) != nil { return p }
        for r in [9.0, 18.0] {
            var best: (d: Double, p: CGPoint)?
            for i in 0..<8 {
                guard ProcessInfo.processInfo.systemUptime < end else { return best?.p ?? p }
                let a = Double(i) * .pi / 4, q = CGPoint(x: p.x + cos(a) * r, y: p.y + sin(a) * r)
                guard b.contains(q), let near = at(q), let hit = pressable(near), let f = frame(hit) else { continue }
                // Never close a window by a near miss, and leave big things alone: those are easy to hit.
                if text(hit, kAXSubroleAttribute) == "AXCloseButton" || f.height > 44 { continue }
                let inset = f.insetBy(dx: min(4, f.width / 3), dy: min(4, f.height / 3))
                let s = CGPoint(x: min(max(p.x, inset.minX), inset.maxX), y: min(max(p.y, inset.minY), inset.maxY)), d = hypot(s.x - p.x, s.y - p.y)
                if d <= 24, d < best?.d ?? .infinity { best = (d, s) }
            }
            if let best { return best.p }
        }
        return p
    }

    /// Whether a swipe starting at `p` should move something (a window, a slider) instead of scrolling.
    func drags(_ p: CGPoint) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + 0.045
        guard var e = at(p) else { return false }
        var pid: pid_t = 0; AXUIElementGetPid(e, &pid)
        // The top strip moves the window, even where a page reaches up behind it.
        var w: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXWindowAttribute as CFString, &w) == .success, let w, CFGetTypeID(w) == AXUIElementGetTypeID(), let f = frame(w as! AXUIElement), p.y - f.minY < 30 { return true }
        for _ in 0..<14 {
            let r = text(e, kAXRoleAttribute)
            if Self.grab.contains(r) { return true }
            if Self.scrolls.contains(r) { return false }
            if r == "AXWindow" || r == "AXSheet" {
                // Browsers and web-based apps may not say what they show, but they scroll. Others are canvases and timelines, where a drag means a drag.
                if let f = frame(e), p.y - f.minY < 40 { return true }
                return !isWebby(pid)
            }
            guard ProcessInfo.processInfo.systemUptime < end, let q = parent(e) else { break }
            e = q
        }
        return false
    }

    private func isWebby(_ pid: pid_t) -> Bool {
        if let w = webby[pid] { return w }
        var w = false
        if let u = NSRunningApplication(processIdentifier: pid)?.bundleURL?.appendingPathComponent("Contents/Frameworks"), let n = try? FileManager.default.contentsOfDirectory(atPath: u.path) {
            w = n.contains { f in ["Electron", "Chrome", "Chromium", "Brave", "Edge", "Arc"].contains { f.hasPrefix($0) || f.contains("\($0) Framework") } }
        }
        webby[pid] = w; return w
    }
}
