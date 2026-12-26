import SwiftUI

@main struct MagicScreenPadApp: App {
    @StateObject private var r = Receiver()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            PadView(r: r)
                .onAppear { r.wake() }
                .onChange(of: phase) { p in if p == .background && !onMac { r.sleep() } else if p == .active { r.wake() } }
        }
    }
}

private let phone = UIDevice.current.userInterfaceIdiom == .phone || UserDefaults.standard.bool(forKey: "pretendPhone")
#if targetEnvironment(macCatalyst)
private let onMac = true       // the copy for testing on a Mac, where a covered window counts as the background
#else
private let onMac = false
#endif
private let blue = Color(red: 0.16, green: 0.36, blue: 0.95)

struct Screen: UIViewRepresentable {
    let player: Player
    func makeUIView(context: Context) -> Player { player }
    func updateUIView(_ v: Player, context: Context) {}
}

/// One icon that turns touch on and off. It can be dragged anywhere, and stays where it was put.
struct TouchSwitch: View {
    @Binding var on: Bool
    @AppStorage("switchX") private var x = 1.0
    @AppStorage("switchY") private var y = 0.5
    @GestureState private var drag = CGSize.zero

    var body: some View {
        GeometryReader { g in
            let w = max(g.size.width - 64, 1), h = max(g.size.height - 64, 1)
            Image(systemName: on ? "hand.tap.fill" : "hand.tap")
                .font(.system(size: 20, weight: .medium)).foregroundStyle(.white)
                .overlay { if !on { Capsule().fill(.white).frame(width: 2.5, height: 30).rotationEffect(.degrees(-45)) } }
                .frame(width: 44, height: 44)
                .background(on ? blue : Color(white: 0.28), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                .opacity(drag == .zero ? 0.7 : 1)
                .contentShape(Circle())
                .position(x: 32 + min(max(x * w + drag.width, 0), w), y: 32 + min(max(y * h + drag.height, 0), h))
                .onTapGesture { on.toggle() }
                .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global).updating($drag) { v, s, _ in s = v.translation }
                    .onEnded { v in x = min(max(x + v.translation.width / w, 0), 1); y = min(max(y + v.translation.height / h, 0), 1) })
                .accessibilityElement().accessibilityLabel("Touch").accessibilityValue(on ? "On" : "Off").accessibilityAddTraits(.isButton).accessibilityAction { on.toggle() }
        }
    }
}

struct PadView: View {
    @ObservedObject var r: Receiver
    private var isOn: Bool { if case .on = r.state { return true }; return false }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // An iPhone's camera cut-out and round corners would hide part of the desktop, so stay inside them there.
            if phone { Screen(player: r.player) } else { Screen(player: r.player).ignoresSafeArea() }
            if case .on = r.state {
                TouchSwitch(on: $r.touch)
                if r.bar {
                    VStack {
                        VStack(spacing: 10) {
                            Button("Disconnect") { r.stop() }.buttonStyle(.borderedProminent).controlSize(.large)
                            Text("Tap with three fingers to see this again").font(.footnote).foregroundStyle(.secondary)
                        }.padding(16).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18)).padding(.top, 20)
                        Spacer()
                    }
                }
            } else { front }
        }
        .tint(blue)
        .preferredColorScheme(.dark)
        .statusBarHidden(isOn)
        .defersSystemGestures(on: isOn ? .all : [])       // a drag near the edge belongs to the Mac first
        .persistentSystemOverlays(isOn ? .hidden : .automatic)
    }

    private var front: some View {
        GeometryReader { g in
            let tight = phone && g.size.height < 420
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: tight ? 8 : (phone ? 12 : 22)) {
                    Image(systemName: phone ? "iphone.landscape" : "ipad.landscape").font(.system(size: tight ? 34 : (phone ? 48 : 84), weight: .thin)).foregroundStyle(.secondary).accessibilityHidden(true)
                    switch r.state {
                    case .compare(let code, let name, let agreed):
                        title("Same code?")
                        text(agreed ? "Now click Codes match on \(name)." : "Check that \(name) shows this code. You only do this once.")
                        Text(code).font(.system(size: tight ? 34 : (phone ? 40 : 60), weight: .medium, design: .monospaced))
                        HStack(spacing: 14) {
                            Button("Cancel") { r.stop() }.buttonStyle(.bordered)
                            Button("Connect") { r.agree() }.buttonStyle(.borderedProminent).disabled(agreed)
                        }.controlSize(tight ? .regular : .large)
                    default:
                        title("Ready for your computer")
                        text("Open Magic Screen on your Mac or PC and choose this \(phone ? "iPhone" : "iPad").\nUse the same Wi-Fi, or plug in a USB cable.")
                        if let p = r.problem { Text(p).foregroundStyle(.orange).multilineTextAlignment(.center) }
                    }
                }
                .padding(tight ? 12 : (phone ? 16 : 40))
                .frame(maxWidth: .infinity, minHeight: g.size.height)
            }
        }
        .background(Color(red: 0.035, green: 0.043, blue: 0.06).ignoresSafeArea())
    }
    private func title(_ s: String) -> some View { Text(s).font(.system(size: phone ? 24 : 34, weight: .semibold).width(.expanded)) }
    private func text(_ s: String) -> some View { Text(s).font(phone ? .callout : .title3).foregroundStyle(.secondary).multilineTextAlignment(.center) }
}
