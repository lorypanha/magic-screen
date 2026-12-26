<div align="center">

<img src="docs/icon.png" alt="Magic Screen" width="96" />

# Magic Screen

**Turn any phone, tablet, or extra laptop into a second screen — free, private, no account required.**

[![License: MIT](https://img.shields.io/badge/License-MIT-1D46C8.svg)](LICENSE)
[![Release](https://img.shields.io/badge/Release-v0.6.1%20(Test)-black.svg)](https://github.com/lorypanha/magic-screen/releases)
[![macOS](https://img.shields.io/badge/macOS-14%2B-black.svg)](#download)
[![Windows](https://img.shields.io/badge/Windows-10%20%2F%2011-black.svg)](#download)
[![Android](https://img.shields.io/badge/Android-8%2B%20(109%20KB)-black.svg)](#download)
[![iPadOS / iOS](https://img.shields.io/badge/iPadOS%20%2F%20iOS-16%2B-black.svg)](#download)
[![Linux](https://img.shields.io/badge/Linux-Rust-black.svg)](#download)

<p>
  <a href="#download">Download</a> ·
  <a href="#features">Features</a> ·
  <a href="#supported-platforms">Platforms</a> ·
  <a href="#for-contributors">For Contributors</a> ·
  <a href="#troubleshooting">Troubleshooting</a> ·
  <a href="#support-the-project">Support</a>
</p>

<img src="docs/hero.png" alt="Magic Screen — Turn your tablet into a second screen" width="800" />

</div>

---

Magic Screen is a free, open-source second-display app built for freelancers, video editors, digital marketers, and anyone working on a single laptop screen. **No subscriptions. No sign-in. No ads. No cloud server.**

---

## Download

Get the latest test builds from **[GitHub Releases](https://github.com/lorypanha/magic-screen/releases)** (also mirrored on [Gumroad](https://nhajuly.gumroad.com/l/magic-screen) and [Payhip](https://payhip.com/b/PHIGB)):

| Device | Download | Notes |
|---|---|---|
| **Mac** (Apple Silicon, macOS 14+) | `Magic-Screen-for-Mac.dmg` (1.0 MB) | Host + Mac Receiver mode + Browser QR |
| **Android & Older Huawei** (Android 8+) | `Magic-Screen-for-Android.apk` (109 KB) | Zero Google Play Services; works on foldables |
| **Windows** (Intel / AMD) | `Magic-Screen-for-Windows-x64.zip` (44 MB) | Test version; includes `Read Me First.txt` |
| **Windows on Arm** (Snapdragon) | `Magic-Screen-for-Windows-Arm64.zip` (42 MB) | Test version; includes `Read Me First.txt` |
| **Huawei HarmonyOS 5+ / ChromeOS / Any Browser** | *No install needed* | Click **Connect via Browser / Huawei QR…** on Mac or Windows |
| **iPad & iPhone** (iOS / iPadOS 16+) | Build from Xcode | Until App Store / TestFlight is funded |
| **Linux** (Wayland / X11) | Build from `MagicScreenLinux/` | Single 882 KB Rust binary (`cargo build --release`) |

---

## Features

<div align="center">
  <img src="docs/features.png" alt="Magic Screen features" width="760" />
</div>

- **Hardware-Accelerated Video:** Low-latency HEVC & H.264 streaming with automatic bitrate adaptation and decode-limit clamping.
- **Wi-Fi, USB & Browser QR:** Works over local Wi-Fi, zero-setup USB on Mac ↔ iPad/Android, or straight in any browser via QR code.
- **Touch, Pen & Brightness Sync:** Tap, double-tap, two-finger scroll, hold to right-click, hold & move to drag, Apple Pencil / stylus drawing, and Mac brightness key sync.
- **End-to-End Encrypted:** Direct LAN / USB connection encrypted with **AES-256-GCM**. Compare a 6-digit code once; devices reconnect automatically after that.
- **Ultra-Lightweight:** **~690 KB** Mac binary, **109 KB** Android APK (zero Google Play Services), **~882 KB** Linux binary.

---

## Supported Platforms

<div align="center">
  <img src="docs/any-device.png" alt="Works across Mac, Windows, iPad, Android, Huawei and Linux" width="760" />
</div>

Magic Screen is an active **test version (`v0.6.1`)**. Here is the honest real-device status of every platform:

| Platform | Role | Real-Device Status |
|---|---|---|
| **Mac** | Host & Receiver | **Tested on real Mac** (Host ↔ iPad by USB & Wi-Fi) |
| **iPad / iPhone** | Display | **Tested on real iPad by USB** (HEVC + H.264 ready) |
| **Windows** (x64 & Arm64) | Host | **Untested on a real PC** (51/51 automated tests pass; needs VDD for extend) |
| **Android & Foldables** | Display | **Emulator only** (not yet tested on real hardware) |
| **Older Huawei (EMUI / HarmonyOS 2–4)** | Display | **Untested** (zero Google Play Services; Kirin & brightness fixes included) |
| **Huawei HarmonyOS 5+ / ChromeOS / Any OS** | Display (Browser) | **Built, needs real-device testing** (zero-install Browser QR) |
| **Linux** (Wayland / X11) | Host & Receiver | **Untested on a real Linux PC** (8/8 Rust protocol tests pass) |

> Tried Magic Screen on Windows, Android, Huawei, or Linux? Please [open a report](.github/ISSUE_TEMPLATE/bug_report.md) — good or bad, real-device feedback decides what gets fixed next.

---

## Quick Setup Guides

<details>
<summary><strong>Mac (Host & Receiver)</strong></summary>

1. Open `Magic-Screen-for-Mac.dmg` and drag **Magic Screen** to **Applications**.
2. Click **Allow Screen Recording**, enable it in **System Settings**, and click **Reopen Magic Screen**.
3. Pick your iPad, Android device, or click **Connect via Browser / Huawei QR…**.
4. Switch to **Receive** at the top of the window to use a smaller MacBook as a monitor for another computer. Enable **Launch at Login** from the menu bar icon.

</details>

<details>
<summary><strong>Android, Foldables & Older Huawei (Android 8+)</strong></summary>

1. Transfer `Magic-Screen-for-Android.apk` (109 KB) to your phone or tablet and install it (no Play Store or developer mode needed).
2. Open **Magic Screen** on the same Wi-Fi, or plug in a USB cable to your Mac and tap **OK** when Android asks about the USB accessory.
3. Fold/unfold anytime — the virtual display resizes automatically.

</details>

<details>
<summary><strong>iPad & iPhone (Xcode Install)</strong></summary>

1. Connect your iPad or iPhone to your Mac and tap **Trust**.
2. Open `MagicScreen/Magic Screen for iPad and iPhone.xcodeproj` in Xcode.
3. Under **Signing & Capabilities**, select your Apple ID as **Team** (add a short suffix to the bundle ID if needed).
4. Select your device and press **Run**, then enable **Developer Mode** and trust your Apple ID in iOS Settings.

*(Free Apple IDs require re-running from Xcode every 7 days until App Store / TestFlight is funded.)*

</details>

<details>
<summary><strong>Windows (Host — Test Version)</strong></summary>

1. Extract `Magic-Screen-for-Windows-x64.zip` (or `Arm64` for Snapdragon PCs) and run `Magic Screen.exe`.
2. For a **real extended screen**, install the free open-source **Virtual Display Driver (VDD)** linked inside the app. Without VDD, Magic Screen mirrors your main screen.
3. Connect over Wi-Fi, Apple USB (`usbmuxd`), optional `adb` USB, or click **Connect via Browser / Huawei MatePad…**.

</details>

<details>
<summary><strong>Linux (Host & Receiver)</strong></summary>

See [MagicScreenLinux/README.md](MagicScreenLinux/README.md) for distro packages (`gstreamer1.0`, `xrandr` / Wayland portal) and `cargo build --release` instructions.

</details>

---

## For Contributors

Contributions, bug reports, and real-device test reports are warmly welcome! Read [CONTRIBUTING.md](CONTRIBUTING.md) for the full guide.

### Repository Structure

| Folder | Platform & Stack | Build / Test Command |
|---|---|---|
| [`MagicScreen/`](MagicScreen/) | Mac (Swift), iPad/iPhone (Swift), Android (Plain Java, zero deps), Shared Wire v4 | `cd MagicScreen && ./build.sh` · `cd MagicScreen/Android && ./build.sh` |
| [`MagicScreenWindows/`](MagicScreenWindows/) | Windows x64 & Arm64 (C# / .NET / Avalonia / DXGI / Media Foundation) | `cd MagicScreenWindows && dotnet run --project Tests` · `./build.sh` |
| [`MagicScreenLinux/`](MagicScreenLinux/) | Linux Host & Receiver (Rust single binary, Wire v4, GStreamer, Wayland/X11) | `cd MagicScreenLinux && cargo test` · `cargo build --release` |

### Where Help Is Needed Most
- **Real-device testing:** Windows PCs (click **Copy report** in the app), Android phones/tablets/foldables, Huawei MatePads (EMUI & HarmonyOS 5+), and Linux Wayland/X11 desktops.
- **Linux capture & input polish:** Testing Wayland `VIRTUAL` portal / PipeWire and X11 `xrandr` across distros.
- **Mac Receiver input:** Forwarding local Mac mouse/trackpad clicks & scroll back to the host.
- **Core rule:** Keep Magic Screen **fast, lean, and uncluttered**, and never break `Wire.version = 4` backward compatibility.

---

## Troubleshooting

<details>
<summary><strong>Common fixes (Permissions, Mac <code>replayd</code> lag, USB, Windows VDD)</strong></summary>

- **Devices can't find each other on Wi-Fi:** Ensure both devices are on the same network (5 GHz recommended) and **Local Network** permission is allowed in macOS / iOS settings.
- **Black screen or touch not working on Mac:** Enable Magic Screen under **System Settings → Privacy & Security → Screen & System Audio Recording** and **Accessibility**, then reopen the app.
- **Sudden lag on Mac (`replayd`):** Check `replayd` in **Activity Monitor** — leftover hidden browser processes can flood `replayd` and slow down capture even when Magic Screen is healthy.
- **USB on Android / Huawei:** Tap **OK** on the USB accessory prompt (dismiss HiSuite if it pops up). File transfer returns automatically after disconnecting.
- **Windows issues:** Click **Copy report** inside the app and paste it into a [GitHub issue](.github/ISSUE_TEMPLATE/bug_report.md).

</details>

---

## Support the Project

<div align="center">
  <img src="docs/goal.png" alt="$250 release goal breakdown" width="760" />
</div>

### About Me

Hi — I'm **Panha Lory (NhaJuly)**, a video editor, colorist, and motion graphics specialist based in Phnom Penh, Cambodia (7+ years, 100+ projects, Blackmagic Design certified in DaVinci Resolve 20).

Magic Screen is **not** an "AI-powered" app — it is a fast, lightweight, private native tool. As a working editor rather than a software company, **AI coding tools gave me the ability to build this myself** to solve a real problem I faced on my own desk, and I want to share it freely so freelancers, editors, digital marketers, and creators have a simpler, better way to work.

- **Portfolio:** [nhajuly.pages.dev](https://nhajuly.pages.dev)
- **Social:** [YouTube](https://www.youtube.com/@NhaJuly) · [Instagram](https://www.instagram.com/nha7uly/) · [TikTok](https://www.tiktok.com/@nha7uly) · [Facebook](https://www.facebook.com/Nha7uly/) · [LinkedIn](https://www.linkedin.com/in/panhalory/) · [Telegram](https://t.me/nhajuly)

**Magic Screen will always be free** whether or not you donate. Contributions go directly toward the **$250 goal** for Apple Developer ($99/yr), Google Play ($25 once), a domain ($15/yr), year-two renewal, and payment fees:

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

## License

Released under the [MIT License](LICENSE).

<sub>Magic Screen is an independent open-source project and is not affiliated with or endorsed by Apple, Google, Microsoft, Huawei, or the makers of Virtual Display Driver.</sub>
