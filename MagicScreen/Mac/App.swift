import SwiftUI
import ServiceManagement

@main struct MagicScreenApp: App {
    @StateObject private var sharing = Sharing()
    @StateObject private var receiver = MacReceiver()
    var body: some Scene {
        Window("Magic Screen", id: "main") { MainView(s: sharing, r: receiver).frame(width: 420, height: 500) }
            .windowResizability(.contentSize)
        Window("Extra Screen", id: "receiver") { ReceiverWindow(r: receiver) }
            .defaultSize(width: 1280, height: 800)
        MenuBarExtra("Magic Screen", systemImage: "ipad.landscape") { MenuItems(s: sharing, r: receiver) }
    }
}

struct MenuItems: View {
    @ObservedObject var s: Sharing
    @ObservedObject var r: MacReceiver
    @Environment(\.openWindow) private var openWindow
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    var body: some View {
        if case .on(let n) = s.state {
            Text("\(n), \(s.onCable ? "USB cable" : "Wi-Fi")")
            Button("Disconnect") { s.stop() }
        } else if case .on(let n) = r.state {
            Text("Receiving from \(n)")
            Button("Disconnect") { r.disconnect() }
        } else {
            Text("Not connected")
        }
        Divider()
        Toggle("Launch at Login", isOn: Binding(
            get: { launchAtLogin },
            set: { on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    launchAtLogin = SMAppService.mainApp.status == .enabled
                } catch {
                    launchAtLogin = SMAppService.mainApp.status == .enabled
                }
            }
        ))
        Button("Open Magic Screen") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button("Quit") { r.stop(); s.quit() }
    }
}

struct ReceiverWindow: View {
    @ObservedObject var r: MacReceiver
    @State private var hovering = false
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            MacPlayerView(player: r.player).ignoresSafeArea()
            Button("Disconnect") { r.disconnect() }
                .buttonStyle(.borderedProminent).controlSize(.regular)
                .keyboardShortcut(.cancelAction)
                .padding(16)
                .opacity(hovering ? 1 : 0.001)
                .animation(.easeInOut(duration: 0.15), value: hovering)
        }
        .frame(minWidth: 480, minHeight: 300)
        .onHover { hovering = $0 }
        .onDisappear { if case .on = r.state { r.disconnect() } }
    }
}

private let blue = Color(red: 0.16, green: 0.36, blue: 0.95)
private func wide(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold).width(.expanded) }

struct MainView: View {
    enum Mode: String, CaseIterable { case extend = "Extend", receive = "Receive" }
    @ObservedObject var s: Sharing
    @ObservedObject var r: MacReceiver
    @State private var mode = Mode.extend
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(spacing: 18) {
            if canSwitchMode {
                Picker("Mode", selection: $mode) { ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 220)
            }
            Image(systemName: icon).font(.system(size: 54, weight: .thin)).foregroundStyle(isOn ? blue : .secondary).frame(height: 70).accessibilityHidden(true)
            if mode == .extend { content } else { receiveContent }
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [.primary.opacity(0.07), .clear], startPoint: .top, endPoint: .bottom))
        .tint(blue)
        .onChange(of: mode) { _, m in
            if m == .receive { s.pauseLooking(); r.start() } else { r.stop(); s.resumeLooking() }
        }
        .onChange(of: r.state) { _, st in
            if case .on = st { openWindow(id: "receiver") } else { dismissWindow(id: "receiver") }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in s.checkPermission() }
    }

    private var canSwitchMode: Bool { s.state == .looking && (r.state == .idle || r.state == .waiting) }
    private var isOn: Bool {
        if mode == .extend { if case .on = s.state { return true }; return false }
        if case .on = r.state { return true }; return false
    }
    private var icon: String {
        if mode == .receive { return isOn ? "display" : "macbook" }
        return !s.allowed ? "lock.display" : isOn ? "display.and.arrow.down" : "ipad.landscape"
    }

    @ViewBuilder private var receiveContent: some View {
        switch r.state {
        case .idle, .waiting:
            words("Ready as a screen", "Open Magic Screen on another Mac or PC and choose \(Host.current().localizedName ?? "this Mac").")
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Waiting for connection").foregroundStyle(.secondary) }.padding(.top, 6)
            if let p = r.problem { Text(p).font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
        case .compare(let code, let name, let agreed):
            words("Same code?", agreed ? "Now click Codes match on \(name)." : "Check that \(name) shows this code. You only do this once.")
            Text(code).font(.system(size: 40, weight: .medium, design: .monospaced)).textSelection(.enabled)
            HStack {
                Button("Cancel") { r.disconnect() }.controlSize(.large)
                Button("Connect") { r.agree() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(agreed).controlSize(.large)
            }
        case .on(let n):
            words("Receiving", "Showing the extra screen from \(n). Press Escape in the screen window to disconnect.")
            Button("Show Extra Screen") { openWindow(id: "receiver") }.buttonStyle(.borderedProminent).controlSize(.large)
            Button("Disconnect") { r.disconnect() }.controlSize(.large)
        }
    }

    @ViewBuilder private var content: some View {
        if !s.allowed { permission } else {
            switch s.state {
            case .looking: looking
            case .connecting(let n): words("Connecting", "Reaching \(n). If it asks, tap OK there."); ProgressView().controlSize(.small); cancel
            case .compare(let code, let name, let agreed):
                words("Same code?", agreed ? "Now tap Connect on \(name)." : "Check that \(name) shows this code. You only do this once.")
                Text(code).font(.system(size: 40, weight: .medium, design: .monospaced)).textSelection(.enabled)
                HStack { cancel; Button("Codes match") { s.agree() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(agreed) }.controlSize(.large)
            case .on(let n):
                words("Connected", "\(n) is now an extra screen. Drag windows onto it.")
                Label(s.onCable ? "USB cable, lowest delay" : "Wi-Fi. Plug in the cable for the lowest delay.", systemImage: s.onCable ? "cable.connector" : "wifi")
                    .font(.callout.weight(.medium)).foregroundStyle(s.onCable ? blue : .secondary)
                Picker("Size", selection: $s.size) { ForEach(Sharing.Size.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Size of things on the extra screen")
                HStack(spacing: 10) {
                    Image(systemName: "sun.min").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { s.brightness }, set: { s.setBrightness($0) }), in: 0...1).accessibilityLabel("Brightness of \(n)")
                    Image(systemName: "sun.max").foregroundStyle(.secondary)
                }.help("With the pointer on the extra screen, the Mac's brightness keys do the same.")
                if s.touchAllowed { Text("Tap to click, swipe to scroll. Hold for a right-click, or hold and move to drag.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                else { Button("Allow Touch…") { s.askTouch() }.controlSize(.large).help("Lets taps on the device click on this Mac. macOS calls this Accessibility.") }
                Button("Arrange Displays…") { openURL(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!) }.buttonStyle(.link)
                Button("Disconnect") { s.stop() }.controlSize(.large)
            case .returning(let n): words("Reconnecting", "Open Magic Screen on \(n)."); ProgressView().controlSize(.small); cancel
            }
        }
    }

    private var cancel: some View { Button("Cancel") { s.stop() }.controlSize(.large) }

    private func words(_ title: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Text(title).font(wide(24))
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var looking: some View {
        if let url = s.webURL {
            words("Scan on any device", "Open this link in any browser (Huawei HarmonyOS, Linux, Windows, or tablet) on the same Wi-Fi.")
            if let qr = s.webQR {
                Image(nsImage: qr).interpolation(.none).resizable().scaledToFit().frame(width: 150, height: 150)
                    .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 12))
            }
            Text(url).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1)
            Button("Back") { s.stopWeb() }.controlSize(.large)
        } else {
            words("Choose your screen", "Open Magic Screen on your iPad, iPhone or Android tablet. Use the same Wi-Fi, or plug in a USB cable.")
            if s.pads.isEmpty { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for devices").foregroundStyle(.secondary) }.padding(.top, 6) }
            VStack(spacing: 8) {
                ForEach(Array(s.pads.enumerated()), id: \.offset) { _, p in
                    Button { s.connect(p) } label: {
                        HStack { Image(systemName: p.cable != nil ? "cable.connector" : "wifi").frame(width: 22); Text(p.name).lineLimit(1); Spacer(); Text("Connect").foregroundStyle(blue) }
                            .padding(12).contentShape(Rectangle()).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }
            Button("Connect via Browser / Huawei QR…") { s.startWeb() }.buttonStyle(.link).padding(.top, 4)
            if let p = s.problem { Text(p).font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
        }
    }

    @ViewBuilder private var permission: some View {
        words("One permission", "To send the extra screen to your device, macOS needs you to allow Screen Recording for Magic Screen. The picture goes only to that device, encrypted.")
        Button("Allow Screen Recording") { s.askPermission() }.buttonStyle(.borderedProminent).controlSize(.large)
        Text("After you switch it on, reopen the app.").font(.callout).foregroundStyle(.secondary)
        Button("Reopen Magic Screen") { s.reopen() }.buttonStyle(.link)
    }
}
