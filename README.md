<div align="center">

<img src="docs/icon.png" alt="Magic Screen" width="96" />

# Magic Screen

**Turn any phone, tablet, or extra laptop into a second screen — free, private, no account required.**

[![License: MIT](https://img.shields.io/badge/License-MIT-1D46C8.svg)](LICENSE)
[![Version](https://img.shields.io/badge/Version-0.6.1%20(Test)-black.svg)](#supported-platforms)
[![macOS](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-black.svg)](#installation--usage)
[![Android](https://img.shields.io/badge/Android-8%2B%20(~109%20KB)-black.svg)](#installation--usage)
[![iOS / iPadOS](https://img.shields.io/badge/iPadOS%20%2F%20iOS-16%2B-black.svg)](#installation--usage)
[![Windows](https://img.shields.io/badge/Windows-10%20%2F%2011%20(Test)-black.svg)](#supported-platforms)
[![Linux](https://img.shields.io/badge/Linux-Rust%20(~882%20KB)-black.svg)](#supported-platforms)

<br />

<img src="docs/hero.png" alt="Magic Screen — Turn your tablet into a second screen" width="800" />

</div>

Magic Screen is an independent, open-source second-display app built for freelancers, video editors, digital marketers, and anyone working on a single laptop screen. No subscriptions. No sign-in. No ads. No cloud server.

---

## Features

<div align="center">
  <img src="docs/features.png" alt="Magic Screen features" width="760" />
</div>

- **Low-Latency Hardware Video:** Hardware-accelerated HEVC & H.264 streaming for crisp text and smooth motion.
- **Wi-Fi & Zero-Setup USB:** Works over your local Wi-Fi, or plug in a USB cable for the lowest latency. On Mac, Magic Screen automatically switches to the cable when plugged in and falls back to Wi-Fi when unplugged.
- **Touch, Pen & Brightness Sync:** Tap, double-click, two-finger scroll, hold to right-click, hold and move to drag, draw with Apple Pencil or a stylus, and adjust display brightness with the slider or your Mac's brightness keys.
- **End-to-End Encrypted:** Direct device-to-device traffic encrypted with **AES-256-GCM**. Compare a 6-digit code once — after that, your devices reconnect automatically.
- **Remarkably Lightweight:** Native code with minimal overhead — roughly **~690 KB** for the Mac binary and **~108 KB** for the Android APK, with **zero Google Play Services**.
- **Foldable & Version Friendly:** Fold or unfold anytime and the extra display adapts automatically. Versions from 0.6 onward stay compatible without requiring an exact version match.

---

## Supported Platforms

<div align="center">
  <img src="docs/any-device.png" alt="Works across Mac, Windows, iPad, Android, Huawei and Linux" width="760" />
</div>

Magic Screen is a **test version (0.6.1)**. Here is the honest status of every platform:

| Platform | Role | Requirements | Real-Device Status |
|---|---|---|---|
| **Mac** | Host | Apple silicon (M1+), macOS 14+ | **Tested on real hardware** (Wi-Fi & USB) |
| **iPad / iPhone** | Display | iPadOS / iOS 16+ | **Tested on real iPad by USB** (Xcode install until App Store / TestFlight) |
| **Windows** | Host | Windows 10 / 11 (x64 & Arm64) + [Virtual Display Driver](#windows-virtual-display-driver) | **Test version — untested on a real PC** (automated tests pass; Android via Wi-Fi only for now) |
| **Android & Foldables** | Display | Android 8+ | **Test version — emulator only** (not yet tested on a real device) |
| **Older Huawei (EMUI)** | Display | Android 8+ (no Google Play Services required) | **Expected to work — untested** (uses zero Google Play Services) |
| **HarmonyOS 5+ / Linux / ChromeOS / Extra Laptops** | Display | Modern web browser (Universal Web Receiver) | **Browser / QR receiver path** for devices that cannot install native Android or iOS apps |

> If you try Magic Screen on Windows, Android, or an older Huawei device, please [open an issue](.github/ISSUE_TEMPLATE/bug_report.md) and tell us how it went — good or bad. Your feedback decides what gets fixed next.

---

## Installation & Usage

### Mac (Host)

1. Download the Mac build from [Gumroad](https://nhajuly.gumroad.com/l/magic-screen) or [Payhip](https://payhip.com/b/PHIGB) (or build from source with `./build.sh`).
2. Drag **Magic Screen** into your **Applications** folder and open it.
3. Click **Allow Screen Recording**, enable Magic Screen in macOS System Settings, and click **Reopen Magic Screen**.

### Android (Display)

No account, no cable, and no developer mode required — and it never expires after 7 days.

1. Send `Magic Screen for Android.apk` to your phone or tablet.
2. Open the APK, allow your browser or file manager to install apps, and tap **Install**.
3. Open **Magic Screen**.
4. *(Optional USB)* Plug in a USB cable and click your device in the Mac app. Tap **OK** once when Android asks to open Magic Screen for the USB accessory.

### iPad & iPhone (Display)

Magic Screen is not yet on the App Store (which requires Apple's $99/year developer membership). Until then, you can install it via Xcode:

1. Connect your iPad or iPhone to your Mac with a USB cable and tap **Trust**.
2. Open `Magic Screen for iPad and iPhone.xcodeproj` in Xcode.
3. Under **Signing & Capabilities**, choose your Apple ID as the **Team** (add a few characters to the bundle identifier if Xcode says it is taken).
4. Pick your device at the top of Xcode and press **Run**.
5. On first install, enable **Settings → Privacy & Security → Developer Mode**, then trust your Apple ID under **Settings → General → VPN & Device Management**, and press **Run** again.
6. Allow **Local Network** when prompted.

> With a free Apple ID, iOS apps expire after 7 days — simply plug in and press **Run** again.

### Windows (Host — Test Version)

1. Download the Windows build (x64, or Arm64 for Snapdragon PCs) from [Gumroad](https://nhajuly.gumroad.com/l/magic-screen) or [Payhip](https://payhip.com/b/PHIGB).
2. For a **real extended second screen**, install the free third-party **Virtual Display Driver (VDD)** linked inside the app. Without VDD, Magic Screen mirrors your primary display.
3. Connect your Android or iOS device over the same Wi-Fi network. *(Android USB on Windows is not yet supported.)*

### Browser / QR (Universal Web Receiver)

For extra laptops, Linux, ChromeOS, or HarmonyOS 5+ devices that cannot run native Android/iOS builds, open the Universal Web Receiver in a modern browser on the same local network (or scan the pairing QR code from the host app).

### Connecting & Using

1. Open **Magic Screen** on both your computer and your second device.
2. Click your device on the computer.
3. On the first connection, verify that both screens show the same **6-digit code** and confirm on both.
4. Drag windows onto your new screen. Next time, both devices reconnect automatically.
5. To stop, click **Disconnect** on the computer, or tap the display with **three fingers** and choose **Disconnect**.

---

## Configuration

- **Display Size Presets & Foldables:** Pick a comfortable display preset from the host app. Foldable devices automatically reshape the virtual display when folded or unfolded.
- **Brightness Sync:** Adjust brightness using the slider in the Mac app, or move your pointer onto the extra screen and press your Mac's brightness keys (requires Accessibility permission). Original brightness is restored when you disconnect.
- **Touch & Pen:** Click **Allow Touch** in the Mac app and enable Magic Screen under **System Settings → Privacy & Security → Accessibility**. Use the floating hand icon on the display to toggle touch on (blue) or off (grey), or drag it out of the way.
  - Tap: click · Double-tap: double-click · Swipe: scroll (or drag on title bars/sliders) · Two fingers: always scroll · Hold & lift: right-click · Hold & move: drag · Pen / Apple Pencil: immediate drag for drawing.
- **Launch at Login:** Enable Launch at Login in the host app menu if you want Magic Screen ready in the menu bar whenever you start your computer.
- **Arrange Displays:** Click **Arrange Displays** to open system display settings and choose which side of your main screen your tablet or phone sits on.

---

## Troubleshooting

### Local Network Permission
If your devices cannot see each other on Wi-Fi, make sure both are on the same network (5 GHz recommended) and that **Local Network** access is enabled for Magic Screen in macOS / iOS privacy settings.

### Screen Recording & Accessibility Permissions (Mac)
- If the second screen stays black or won't start, confirm Magic Screen is enabled under **System Settings → Privacy & Security → Screen & System Audio Recording**, then restart the app.
- If touch or Mac brightness keys do not respond, confirm Magic Screen is enabled under **System Settings → Privacy & Security → Accessibility**.

### Lag or Stutter on Mac (`replayd`)
If Magic Screen suddenly lags, open **Activity Monitor** and check `replayd` first. Leftover hidden browser processes can flood macOS's `replayd` service and cause capture lag even when Magic Screen itself is working fine. Quitting the offending background process or restarting `replayd` resolves it immediately.

### USB Cable (AOA) on Android & Older Huawei
When plugging in a USB cable, tap **OK** on the Android accessory prompt so Magic Screen can claim the connection. Standard USB file transfer pauses while the cable is streaming video and returns automatically when you disconnect.

### Windows Virtual Display Driver (VDD)
Windows does not include a built-in virtual monitor API for apps. Install the free **Virtual Display Driver** (the Windows app guides you to it) to extend your desktop onto a second screen; without it, Magic Screen can only mirror your primary monitor. If you hit any bug on Windows, click **Copy report** in the app and paste it into a GitHub issue.

---

## Support the Project

<div align="center">
  <img src="docs/goal.png" alt="$250 release goal breakdown" width="760" />
</div>

Hi — I'm **NhaJuly**, a full-time video editor and colorist in Phnom Penh, Cambodia, building Magic Screen after work for freelancers, digital marketers, video editors, and everyday laptop users.

**Magic Screen will always be free** whether or not you donate. Contributions go directly toward our **$250 release goal** to bring Magic Screen to official app stores (Apple Developer $99/yr for iPad & iPhone, Google Play $25 one-time, a domain $15/yr, year-two renewal, and payment fees):

- **Gumroad ($0+):** [nhajuly.gumroad.com/l/magic-screen](https://nhajuly.gumroad.com/l/magic-screen)
- **Payhip ($0+):** [payhip.com/b/PHIGB](https://payhip.com/b/PHIGB)
- **Patreon:** [patreon.com/c/NhaJuly](https://www.patreon.com/c/NhaJuly)
- **GitHub Sponsors:** [github.com/sponsors/lorypanha](https://github.com/sponsors/lorypanha)

### KHQR (Cambodia & ASEAN)

For supporters in Cambodia and across ASEAN using **ABA**, **Bakong**, or any **KHQR**-enabled banking app:

- **ABA Pay / KHQR Link:** [pay.ababank.com/oRF8/zwt01c69](https://pay.ababank.com/oRF8/zwt01c69)

<img src="docs/khqr.png" alt="KHQR — ABA / Bakong" width="220" />

*Thank you for supporting independent software from Phnom Penh.*

---

## Contributors

Built with ❤️ by:
- **NhaJuly** ([@lorypanha](https://github.com/lorypanha)) — Creator, design & direction
- **Claude Code** — Engineering & architecture
- **Antigravity** — Cross-platform engineering, QA & release automation

---

## Contributing & License

Pull requests, bug reports, and real-device test reports are warmly welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) to get started.

Magic Screen is released under the [MIT License](LICENSE).

<sub>Magic Screen is an independent open-source project and is not affiliated with or endorsed by Apple, Google, Microsoft, Huawei, or the makers of Virtual Display Driver.</sub>
