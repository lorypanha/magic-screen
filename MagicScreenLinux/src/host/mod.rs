//! Linux Host mode: extend Linux desktop to an iPad/iPhone/Android/Mac/Linux receiver.

pub mod display;
pub mod encoder;
pub mod input;

use std::io::{self, Write};
use std::net::{SocketAddr, TcpStream};
use std::sync::Arc;
use std::time::Duration;

use crate::host::display::{DisplayBounds, DisplayServer, VirtualDisplay};
use crate::host::encoder::{fit_size, VideoCodec, VideoEncoder};
use crate::host::input::InputInjector;
use crate::proto::discovery::Discovery;
use crate::proto::link::{Event, Kind, Link, LinkConfig, Peer};
use crate::proto::secrets::FileSecretStore;
use crate::proto::touch::Touch;

pub struct HostOptions {
    pub connect: Option<SocketAddr>,
    pub force_codec: Option<VideoCodec>,
    pub device_name: String,
    pub device_id: String,
}

pub fn run_host(opts: HostOptions) -> Result<(), String> {
    let target = match opts.connect {
        Some(addr) => addr,
        None => {
            println!("Searching for Magic Screen receivers on local network...");
            let disc = Discovery::new()?;
            let peers = disc.browse(Duration::from_secs(3))?;
            if peers.is_empty() {
                return Err(
                    "No Magic Screen receivers found. Use --connect <ip:52931> or start receiver first."
                        .into(),
                );
            }
            let chosen = &peers[0];
            println!("Found receiver '{}' at {}", chosen.name, chosen.addrs[0]);
            chosen.addrs[0]
        }
    };

    println!("Connecting to {target}...");
    let stream = TcpStream::connect_timeout(&target, Duration::from_secs(8))
        .map_err(|e| format!("TCP connect failed: {e}"))?;

    let mut cfg = LinkConfig::host(Peer::new(opts.device_id, opts.device_name));
    if let Some(VideoCodec::Avc) = opts.force_codec {
        cfg.codecs = Some(vec!["avc".to_string()]);
    }

    let secrets = Arc::new(FileSecretStore::open_default());
    let (handle, events) =
        Link::start(stream, cfg, secrets).map_err(|e| format!("Link start failed: {e}"))?;

    let mut _vdisp: Option<VirtualDisplay> = None;
    let mut encoder: Option<VideoEncoder> = None;
    let mut injector: Option<InputInjector> = None;

    for ev in events {
        match ev {
            Event::Compare { code, peer } => {
                print!(
                    "Pair with '{}'? Confirm code [{}] matches on receiver (y/N): ",
                    peer.name, code
                );
                let _ = io::stdout().flush();
                let mut line = String::new();
                if io::stdin().read_line(&mut line).is_ok()
                    && matches!(line.trim().to_ascii_lowercase().as_str(), "y" | "yes")
                {
                    handle.agree();
                } else {
                    handle.stop();
                    return Err("Pairing declined by user.".into());
                }
            }
            Event::Ready { peer, size } => {
                let sz = size.unwrap_or_else(|| crate::proto::ScreenSize::new(1920.0, 1080.0, 1.0));
                let raw_w = ((sz.width * sz.scale).round() as i32 & !1).max(320);
                let raw_h = ((sz.height * sz.scale).round() as i32 & !1).max(240);
                let (out_w, out_h) = fit_size(raw_w, raw_h, peer.max_decode);
                let codec = opts
                    .force_codec
                    .unwrap_or_else(|| VideoCodec::from_peer_pref(peer.codec.as_deref()));

                println!(
                    "Connected to '{}' ({}x{} -> encode {}x{} @ {})",
                    peer.name,
                    raw_w,
                    raw_h,
                    out_w,
                    out_h,
                    codec.as_str()
                );

                let server = DisplayServer::detect();
                let bounds = match VirtualDisplay::create(raw_w, raw_h) {
                    Ok(vd) => {
                        let b = vd.bounds;
                        println!(
                            "Virtual display '{}' active at {}x{}+{}+{}",
                            vd.output_name, b.width, b.height, b.x, b.y
                        );
                        _vdisp = Some(vd);
                        b
                    }
                    Err(e) => {
                        eprintln!("Virtual display unavailable ({e}); capturing primary display.");
                        DisplayBounds {
                            x: 0,
                            y: 0,
                            width: out_w,
                            height: out_h,
                        }
                    }
                };

                injector = Some(InputInjector::new(server, bounds));

                let tx_handle = handle.clone();
                match VideoEncoder::start(
                    server,
                    bounds,
                    out_w,
                    out_h,
                    codec,
                    14_000,
                    move |frame| {
                        let packed = frame.pack();
                        let _ = tx_handle.send(Kind::Video, &packed);
                    },
                ) {
                    Ok(enc) => encoder = Some(enc),
                    Err(e) => {
                        eprintln!("Encoder error: {e}");
                        handle.stop();
                        return Err(e);
                    }
                }
            }
            Event::Message(Kind::Ack, _) => {
                if let Some(ref enc) = encoder {
                    enc.ack();
                }
            }
            Event::Message(Kind::NeedKey, _) => {
                // GStreamer encoder periodically emits IDR frames with config-interval=-1.
            }
            Event::Message(Kind::Touch, body) => {
                if let (Some(ref mut inj), Some(touch)) = (injector.as_mut(), Touch::unpack(&body))
                {
                    inj.handle(touch);
                }
            }
            Event::Message(Kind::Size, _) => {}
            Event::Message(_, _) => {}
            Event::Closed(reason) => {
                if let Some(ref mut inj) = injector {
                    inj.release();
                }
                if let Some(enc) = encoder.take() {
                    enc.stop();
                }
                if let Some(r) = reason {
                    println!("Disconnected: {r}");
                } else {
                    println!("Disconnected cleanly.");
                }
                break;
            }
        }
    }

    Ok(())
}
