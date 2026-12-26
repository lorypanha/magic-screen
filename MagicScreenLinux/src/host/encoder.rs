//! Hardware-accelerated GStreamer video encoder pipeline, flow control, and `fit_size`.

use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use crate::host::display::{DisplayBounds, DisplayServer};
use crate::proto::frame::{annex_b_to_avcc, split_annex_b_nals, Frame};

/// Video codec negotiated with the receiver.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoCodec {
    Hevc,
    Avc,
}

impl VideoCodec {
    pub fn from_peer_pref(pref: Option<&str>) -> Self {
        match pref {
            Some("avc") => Self::Avc,
            _ => Self::Hevc,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Hevc => "hevc",
            Self::Avc => "avc",
        }
    }
}

/// Fits a capture size inside the receiver's hardware decode ceiling, preserving aspect ratio
/// and even 4:2:0 dimensions. Matches `Sharing.fitSize` in `MagicScreen/Mac/Sharing.swift`.
pub fn fit_size(width: i32, height: i32, limit: Option<[i32; 2]>) -> (i32, i32) {
    let Some(lim) = limit else {
        return (width, height);
    };
    if lim[0] < 320 || lim[1] < 240 {
        return (width, height);
    }
    let (max_w, max_h) = if (height > width) == (lim[1] > lim[0]) {
        (lim[0], lim[1])
    } else {
        (lim[1], lim[0])
    };
    if width <= max_w && height <= max_h {
        return (width, height);
    }
    let k = (max_w as f64 / width as f64).min(max_h as f64 / height as f64);
    let w = ((width as f64 * k).round() as i32 & !1).max(16);
    let h = ((height as f64 * k).round() as i32 & !1).max(16);
    (w, h)
}

/// In-flight flow control (`limit = 3`) and adaptive bitrate tracker.
#[derive(Debug)]
pub struct FlowControl {
    pub limit: u32,
    in_flight: u32,
    bitrate_kbps: u32,
    min_kbps: u32,
    max_kbps: u32,
    consecutive_acks: u32,
}

impl FlowControl {
    pub fn new(initial_kbps: u32) -> Self {
        Self {
            limit: 3,
            in_flight: 0,
            bitrate_kbps: initial_kbps.clamp(2_000, 40_000),
            min_kbps: 2_000,
            max_kbps: 40_000,
            consecutive_acks: 0,
        }
    }

    pub fn can_send(&self) -> bool {
        self.in_flight < self.limit
    }

    pub fn in_flight(&self) -> u32 {
        self.in_flight
    }

    pub fn on_sent(&mut self) {
        self.in_flight = self.in_flight.saturating_add(1);
    }

    pub fn on_ack(&mut self) {
        self.in_flight = self.in_flight.saturating_sub(1);
        self.consecutive_acks += 1;
        if self.consecutive_acks >= 60 {
            self.consecutive_acks = 0;
            self.bitrate_kbps = (self.bitrate_kbps + 1_000).min(self.max_kbps);
        }
    }

    pub fn on_congestion(&mut self) {
        self.consecutive_acks = 0;
        self.bitrate_kbps = ((self.bitrate_kbps as f32 * 0.75) as u32).max(self.min_kbps);
    }

    pub fn bitrate_kbps(&self) -> u32 {
        self.bitrate_kbps
    }
}

/// Selects the best available GStreamer encoder element for the requested codec.
pub fn select_gst_encoder(codec: VideoCodec, bitrate_kbps: u32) -> Vec<String> {
    let has_element = |name: &str| -> bool {
        Command::new("gst-inspect-1.0")
            .arg(name)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    };

    match codec {
        VideoCodec::Hevc => {
            if has_element("vah265enc") {
                vec![
                    "vah265enc".into(),
                    format!("bitrate={bitrate_kbps}"),
                    "key-int-max=120".into(),
                ]
            } else if has_element("nvh265enc") {
                vec![
                    "nvh265enc".into(),
                    "preset=low-latency-hq".into(),
                    format!("bitrate={bitrate_kbps}"),
                    "gop-size=120".into(),
                ]
            } else {
                vec![
                    "x265enc".into(),
                    "speed-preset=ultrafast".into(),
                    "tune=zerolatency".into(),
                    format!("bitrate={bitrate_kbps}"),
                    "key-int-max=120".into(),
                ]
            }
        }
        VideoCodec::Avc => {
            if has_element("vah264enc") {
                vec![
                    "vah264enc".into(),
                    format!("bitrate={bitrate_kbps}"),
                    "key-int-max=120".into(),
                ]
            } else if has_element("nvh264enc") {
                vec![
                    "nvh264enc".into(),
                    "preset=low-latency-hq".into(),
                    format!("bitrate={bitrate_kbps}"),
                    "gop-size=120".into(),
                ]
            } else {
                vec![
                    "x264enc".into(),
                    "speed-preset=ultrafast".into(),
                    "tune=zerolatency".into(),
                    format!("bitrate={bitrate_kbps}"),
                    "key-int-max=120".into(),
                ]
            }
        }
    }
}

/// Builds the `gst-launch-1.0` argument list for capturing and encoding a Linux desktop region.
pub fn build_encoder_args(
    server: DisplayServer,
    bounds: DisplayBounds,
    out_w: i32,
    out_h: i32,
    codec: VideoCodec,
    bitrate_kbps: u32,
) -> Vec<String> {
    let mut args = vec!["-q".to_string()];
    if server.is_wayland() {
        args.push("pipewiresrc".into());
        args.push("do-timestamp=true".into());
    } else {
        args.push("ximagesrc".into());
        args.push("use-damage=false".into());
        args.push("show-pointer=false".into());
        args.push(format!("startx={}", bounds.x));
        args.push(format!("starty={}", bounds.y));
        args.push(format!("endx={}", bounds.x + bounds.width - 1));
        args.push(format!("endy={}", bounds.y + bounds.height - 1));
    }

    args.extend([
        "!".into(),
        "video/x-raw,framerate=60/1".into(),
        "!".into(),
        "videoconvert".into(),
        "!".into(),
        "videoscale".into(),
        "!".into(),
        format!("video/x-raw,format=NV12,width={out_w},height={out_h}"),
        "!".into(),
    ]);

    args.extend(select_gst_encoder(codec, bitrate_kbps));

    let (parse, caps) = match codec {
        VideoCodec::Hevc => ("h265parse", "video/x-h265,stream-format=byte-stream,alignment=au"),
        VideoCodec::Avc => ("h264parse", "video/x-h264,stream-format=byte-stream,alignment=au"),
    };
    args.extend([
        "!".into(),
        parse.into(),
        "config-interval=-1".into(),
        "!".into(),
        caps.into(),
        "!".into(),
        "fdsink".into(),
        "fd=1".into(),
    ]);
    args
}

/// Running GStreamer capture+encode child process that streams Wire v4 `Frame`s.
pub struct VideoEncoder {
    child: Arc<Mutex<Option<Child>>>,
    stop: Arc<AtomicBool>,
    pub flow: Arc<Mutex<FlowControl>>,
    frame_num: Arc<AtomicU32>,
}

impl VideoEncoder {
    pub fn start<F>(
        server: DisplayServer,
        bounds: DisplayBounds,
        out_w: i32,
        out_h: i32,
        codec: VideoCodec,
        initial_kbps: u32,
        mut on_frame: F,
    ) -> Result<Self, String>
    where
        F: FnMut(Frame) + Send + 'static,
    {
        let args = build_encoder_args(server, bounds, out_w, out_h, codec, initial_kbps);
        let mut child = Command::new("gst-launch-1.0")
            .args(&args)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("failed to launch gst-launch-1.0: {e}"))?;

        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| "failed to capture gst-launch-1.0 stdout".to_string())?;

        let child_arc = Arc::new(Mutex::new(Some(child)));
        let stop = Arc::new(AtomicBool::new(false));
        let flow = Arc::new(Mutex::new(FlowControl::new(initial_kbps)));
        let frame_num = Arc::new(AtomicU32::new(0));

        let stop_r = Arc::clone(&stop);
        let flow_r = Arc::clone(&flow);
        let num_r = Arc::clone(&frame_num);

        thread::Builder::new()
            .name("magicscreen-encoder".into())
            .spawn(move || {
                let mut buf = [0u8; 65536];
                let mut acc: Vec<u8> = Vec::with_capacity(262144);
                let mut cached_sets: Vec<Vec<u8>> = Vec::new();

                while !stop_r.load(Ordering::Relaxed) {
                    match stdout.read(&mut buf) {
                        Ok(0) => break,
                        Ok(n) => {
                            acc.extend_from_slice(&buf[..n]);
                            while let Some(frame) =
                                extract_next_frame(&mut acc, codec, &mut cached_sets, &num_r)
                            {
                                let can_send = {
                                    let mut fc = flow_r.lock().unwrap();
                                    if fc.can_send() {
                                        fc.on_sent();
                                        true
                                    } else {
                                        fc.on_congestion();
                                        false
                                    }
                                };
                                if can_send || frame.is_key() {
                                    on_frame(frame);
                                }
                            }
                        }
                        Err(_) => break,
                    }
                }
            })
            .map_err(|e| format!("encoder reader thread spawn failed: {e}"))?;

        Ok(Self {
            child: child_arc,
            stop,
            flow,
            frame_num,
        })
    }

    pub fn ack(&self) {
        self.flow.lock().unwrap().on_ack();
    }

    pub fn frames_sent(&self) -> u32 {
        self.frame_num.load(Ordering::Relaxed)
    }

    pub fn stop(&self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(mut c) = self.child.lock().unwrap().take() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }
}

impl Drop for VideoEncoder {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Extracts one complete access unit from an Annex-B buffer into a Wire v4 `Frame`.
///
/// Splits strictly on access-unit boundaries so multiple frames arriving in a single
/// read are never coalesced into one `Frame`.
pub fn extract_next_frame(
    acc: &mut Vec<u8>,
    codec: VideoCodec,
    cached_sets: &mut Vec<Vec<u8>>,
    frame_num: &AtomicU32,
) -> Option<Frame> {
    let nals = split_annex_b_nals(acc);
    if nals.len() < 2 {
        return None;
    }

    let mut sets = Vec::new();
    let mut is_idr = false;
    let mut has_vcl = false;
    let mut vcl_bytes = Vec::new();
    let mut split_idx: Option<usize> = None;

    // Inspect complete NALs (all except the last, which may still be receiving bytes).
    for (idx, nal) in nals[..nals.len() - 1].iter().enumerate() {
        if nal.is_empty() {
            continue;
        }
        let (is_param, is_aud, is_vcl, is_key_vcl) = match codec {
            VideoCodec::Hevc => {
                let ntype = (nal[0] >> 1) & 0x3f;
                (
                    matches!(ntype, 32 | 33 | 34),
                    ntype == 35,
                    ntype <= 31,
                    matches!(ntype, 19 | 20),
                )
            }
            VideoCodec::Avc => {
                let ntype = nal[0] & 0x1f;
                (
                    matches!(ntype, 7 | 8),
                    ntype == 9,
                    matches!(ntype, 1..=5),
                    ntype == 5,
                )
            }
        };

        // Once we have a VCL NAL, any new VCL, parameter set, or AUD begins the next access unit.
        if has_vcl && (is_vcl || is_param || is_aud) {
            split_idx = Some(idx);
            break;
        }

        if is_param {
            sets.push(nal.to_vec());
        } else if is_vcl {
            if is_key_vcl {
                is_idr = true;
            }
            has_vcl = true;
            vcl_bytes.extend_from_slice(&[0, 0, 0, 1]);
            vcl_bytes.extend_from_slice(nal);
        }
    }

    if !has_vcl {
        // Keep parameter sets we've already seen, drop only non-VCL prefix if buffer grew,
        // and wait for the VCL NAL + following start code.
        if !sets.is_empty() {
            *cached_sets = sets;
        }
        return None;
    }

    let keep_from = split_idx.unwrap_or(nals.len() - 1);
    if !sets.is_empty() {
        *cached_sets = sets;
    }

    // Rebuild `acc` starting from `keep_from` so no subsequent frame bytes are lost.
    let mut remainder = Vec::new();
    for nal in &nals[keep_from..] {
        remainder.extend_from_slice(&[0, 0, 0, 1]);
        remainder.extend_from_slice(nal);
    }
    *acc = remainder;

    let picture = annex_b_to_avcc(&vcl_bytes);
    if picture.is_empty() {
        return None;
    }
    let out_sets = if is_idr {
        cached_sets.clone()
    } else {
        Vec::new()
    };
    let num = frame_num.fetch_add(1, Ordering::Relaxed);
    Some(Frame::new(num, out_sets, picture))
}
