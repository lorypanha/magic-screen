# Magic Screen for Linux

A lean, single-binary Rust implementation of **Magic Screen (Wire v4)** for Linux — works both as a **Host** (extend your Linux desktop to an iPad, iPhone, Android tablet, Mac, or another Linux device) and as a **Receiver** (turn a spare Linux laptop, tablet, or Steam Deck into an extended display).

- **100% Wire v4 compatible** with Magic Screen for macOS, iOS/iPadOS, Android, and Windows:
  - Curve25519 ephemeral key agreement with commit-reveal anti-MITM handshake
  - HKDF-SHA256 key derivation + AES-256-GCM authenticated encryption
  - 6-digit SAS pairing code on first connect, automatic HMAC-SHA256 reconnect thereafter
  - mDNS discovery (`_magicscreen._tcp.local.` on TCP port `52931`)
  - HEVC (`hevc`) and H.264 (`avc`) negotiation + receiver decode-limit clamping (`maxW`/`maxH`)
- **Zero C-library build dependencies** — pure-Rust crypto and networking; compiles cleanly on both Linux and macOS.

## Building

```bash
cargo build --release
```

The single binary is output to `target/release/magicscreen`.

Run the full Wire v4 interoperability and unit test suite:

```bash
cargo test
```

## Runtime Requirements (Linux)

### Host mode (`magicscreen host`)
- **GStreamer 1.0** (`gst-launch-1.0`) with plugins:
  - `gstreamer1.0-plugins-base`, `gstreamer1.0-plugins-good`, `gstreamer1.0-plugins-bad`, `gstreamer1.0-plugins-ugly`
  - Optional hardware encoding: `gstreamer1.0-vaapi` / `gstreamer1.0-plugins-bad` (`vah264enc`/`vah265enc` for Intel/AMD, `nvh264enc`/`nvh265enc` for NVIDIA); automatically falls back to software `x264enc`/`x265enc`.
- **Display & Virtual Output**:
  - **X11**: `xrandr` + `cvt` (for creating a virtual output mode) and `xdotool` (for touch/pointer injection).
  - **Wayland**: PipeWire (`pipewiresrc`), compositor virtual output support (Sway `swaymsg`, Hyprland `hyprctl`, KDE `kscreen-doctor`, or GNOME/Mutter), and `ydotool` (for touch/pointer injection).

### Receiver mode (`magicscreen receive`)
- **GStreamer 1.0** (`gst-launch-1.0`) with `h265parse`/`h264parse`, hardware decoder (`vah265dec`/`vah264dec` or `decodebin`), and `autovideosink`.

## Usage

### List Magic Screen receivers on the local network
```bash
magicscreen list
```

### Extend your Linux desktop to a receiver (Host mode)
```bash
# Auto-discover receivers on LAN and connect (negotiates HEVC or H.264)
magicscreen host

# Force H.264 (AVC) or connect directly to a specific IP:port
magicscreen host --codec avc
magicscreen host --connect 192.168.1.42:52931
```

### Use this Linux device as an extended display (Receiver mode)
```bash
# Advertise over mDNS and listen on TCP port 52931
magicscreen receive

# Specify custom logical resolution, scale, or preferred codec
magicscreen receive --width 1920 --height 1080 --scale 1 --codec avc
```

Pairing secrets are stored per-peer in `~/.local/share/magicscreen/secrets.json` with `0600` permissions.
