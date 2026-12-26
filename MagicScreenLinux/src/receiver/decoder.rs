//! Hardware-accelerated GStreamer video decoder for Linux Receiver mode.

use std::io::Write;
use std::process::{Child, ChildStdin, Command, Stdio};

use crate::proto::frame::{avcc_to_annex_b, is_hevc_sets, Frame};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DecoderCodec {
    Hevc,
    Avc,
}

/// Builds the `gst-launch-1.0` argument list for decoding Annex-B HEVC or H.264 from stdin.
pub fn build_decoder_args(codec: DecoderCodec) -> Vec<String> {
    let has_element = |name: &str| -> bool {
        Command::new("gst-inspect-1.0")
            .arg(name)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    };

    let (parse, dec) = match codec {
        DecoderCodec::Hevc => {
            let dec = if has_element("vah265dec") {
                "vah265dec"
            } else {
                "decodebin"
            };
            ("h265parse", dec)
        }
        DecoderCodec::Avc => {
            let dec = if has_element("vah264dec") {
                "vah264dec"
            } else {
                "decodebin"
            };
            ("h264parse", dec)
        }
    };

    vec![
        "-q".into(),
        "fdsrc".into(),
        "!".into(),
        parse.into(),
        "!".into(),
        dec.into(),
        "!".into(),
        "videoconvert".into(),
        "!".into(),
        "autovideosink".into(),
        "sync=false".into(),
    ]
}

/// Spawns and feeds a GStreamer decoder pipeline, auto-detecting HEVC vs H.264 from `Frame.sets`.
pub struct VideoDecoder {
    codec: Option<DecoderCodec>,
    child: Option<Child>,
    stdin: Option<ChildStdin>,
    has_keyframe: bool,
}

impl VideoDecoder {
    pub fn new() -> Self {
        Self {
            codec: None,
            child: None,
            stdin: None,
            has_keyframe: false,
        }
    }

    /// Feeds one Wire v4 `Frame` to the decoder. Returns `Err(true)` if a keyframe is needed.
    pub fn feed(&mut self, frame: &Frame) -> Result<(), bool> {
        if frame.is_key() {
            let detected = if is_hevc_sets(&frame.sets) {
                DecoderCodec::Hevc
            } else {
                DecoderCodec::Avc
            };
            if self.codec != Some(detected) || self.stdin.is_none() {
                self.stop();
                self.spawn(detected).map_err(|_| true)?;
            }
            self.has_keyframe = true;
        } else if !self.has_keyframe {
            return Err(true);
        }

        let Some(ref mut stdin) = self.stdin else {
            return Err(true);
        };

        // Write parameter sets first on keyframes (Annex-B start codes).
        for set in &frame.sets {
            if stdin.write_all(&[0x00, 0x00, 0x00, 0x01]).is_err() || stdin.write_all(set).is_err()
            {
                self.stop();
                return Err(true);
            }
        }

        // Convert AVCC/HVCC picture payload to Annex-B and feed to GStreamer.
        let Some(annex_b) = avcc_to_annex_b(&frame.picture) else {
            return Err(false);
        };
        if stdin.write_all(&annex_b).is_err() || stdin.flush().is_err() {
            self.stop();
            return Err(true);
        }
        Ok(())
    }

    fn spawn(&mut self, codec: DecoderCodec) -> Result<(), String> {
        let args = build_decoder_args(codec);
        let mut child = Command::new("gst-launch-1.0")
            .args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("failed to launch gst-launch-1.0 decoder: {e}"))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "failed to open gst-launch-1.0 stdin".to_string())?;
        self.codec = Some(codec);
        self.child = Some(child);
        self.stdin = Some(stdin);
        Ok(())
    }

    pub fn stop(&mut self) {
        self.stdin = None;
        self.has_keyframe = false;
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Default for VideoDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for VideoDecoder {
    fn drop(&mut self) {
        self.stop();
    }
}
