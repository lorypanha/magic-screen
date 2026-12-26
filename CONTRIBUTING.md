# Contributing to Magic Screen

Thank you for helping make Magic Screen better. Whether you are testing on a Windows PC, trying the APK on an Android tablet or older Huawei device, filing a clear bug report, or sending a pull request, your help directly shapes what gets fixed next.

## Most Needed Right Now

Magic Screen is currently proven on **Mac + iPad by USB**. Real-world testing is especially helpful on:

- **Windows 10 / 11 (x64 and Arm64):** If something fails or feels off, click **Copy report** in the Windows app and include it in a GitHub issue.
- **Android phones, tablets, and foldables (Android 8+):** Both Wi-Fi and USB cable (AOA).
- **Older Huawei EMUI devices (Android 8+ without Google Play Services):** Confirming installation, Wi-Fi, and USB behavior.

---

## Building from Source

Run each command from the directory listed.

### Mac (`MagicScreen/`)

Requires Apple silicon (M1 or later), macOS 14+, and Xcode Command Line Tools.

```zsh
cd MagicScreen
./build.sh
```

To build a development copy that sends a test image without requiring Screen Recording permission:

```zsh
./build.sh test
```

> **Note on signing:** The release `build.sh` signs with the maintainer's local certificate so macOS preserves Screen Recording and Accessibility permissions across updates. For local development, you can replace the `--sign` identity with your own certificate or ad-hoc signing (`-`), and never commit signing changes or identities.

### Android (`MagicScreen/Android/`)

Built with plain Java and the Android SDK only — no Gradle bloat and zero Google Play Services.

```zsh
cd MagicScreen/Android
./build.sh
```

To build a debug copy that also accepts a simulated cable for testing:

```zsh
./build.sh test
```

The build script creates a local signing keystore in `~/Library/Application Support/Magic Screen/Android key` if one does not exist. Keep your keystore outside the repository.

### iPad & iPhone (`MagicScreen/`)

Open `Magic Screen for iPad and iPhone.xcodeproj` in Xcode, select your Apple ID under **Signing & Capabilities**, choose your connected device, and press **Run**.

### Windows (`MagicScreenWindows/`)

If you have the companion Windows host repository (`MagicScreenWindows/`), build it from its folder:

```zsh
cd MagicScreenWindows
./build.sh
```

---

## Running Tests

The shared link, pairing, encryption, and protocol tests live in `Tests/main.swift` and run both sides of the connection locally on macOS:

```zsh
cd MagicScreen
mkdir -p .build
swiftc Shared/*.swift Tests/main.swift -o .build/tests
./.build/tests
```

Make sure all checks print `ok` before opening a pull request.

---

## Engineering Rules

Magic Screen is intentionally small, native, and fast. Please keep these rules in mind when contributing:

1. **Keep it lean and fast.** Prefer native platform APIs and minimal dependencies. Avoid pulling in heavy frameworks or runtime bloat — the Mac binary is ~500 KB and the Android APK is ~108 KB for a reason.
2. **Never bump `Wire.version = 4`.** Older and newer versions of Magic Screen must continue to connect seamlessly. To add new capabilities, add optional JSON fields or introduce a new message `Kind` instead of changing the protocol version.
3. **Zero Google Play Services on Android.** Keep the Android app pure Java + standard Android SDK so it works on de-Googled devices and older Huawei EMUI devices without Play Services.
4. **Never change capture configuration during active touch.** Calling `updateConfiguration` mid-touch causes a brief black-and-white flash on the receiver.
5. **Keep iPad listening on port `52931`.** USB cable discovery depends on it.
6. **Never commit secrets or private files.** Never commit signing keys, `.jks` / `.keystore` files, certificates, passwords, or private tooling.
7. **Stay honest about platform support.** Never claim a platform is tested or verified unless it has actually been run on real hardware.

---

## Pull Request Checklist

- [ ] Built cleanly on your target platform(s)
- [ ] `Tests/main.swift` passes with zero failures
- [ ] `Wire.version` remains `4` (backward/forward compatible)
- [ ] No keys, binaries, or store folders included in the diff
- [ ] Clear description of what changed and what hardware you tested it on
