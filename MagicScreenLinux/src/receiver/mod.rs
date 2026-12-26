//! Linux Receiver mode: advertise over mDNS, accept TCP 52931, pair, and decode video.

pub mod decoder;

use std::io::{self, Write};
use std::net::TcpListener;
use std::sync::Arc;

use crate::proto::discovery::Discovery;
use crate::proto::frame::Frame;
use crate::proto::link::{Event, Kind, Link, LinkConfig, Peer, ScreenSize, Wire};
use crate::proto::secrets::{FileSecretStore, SecretStore};
use crate::receiver::decoder::VideoDecoder;

pub struct ReceiverOptions {
    pub port: u16,
    pub size: ScreenSize,
    pub preferred_codec: Option<String>,
    pub max_w: Option<i32>,
    pub max_h: Option<i32>,
    pub device_name: String,
    pub device_id: String,
}

pub fn run_receiver(opts: ReceiverOptions) -> Result<(), String> {
    let listener = TcpListener::bind(("0.0.0.0", opts.port))
        .map_err(|e| format!("failed to bind TCP port {}: {e}", opts.port))?;
    let local_port = listener
        .local_addr()
        .map(|a| a.port())
        .unwrap_or(opts.port);

    let mut disc = Discovery::new()?;
    disc.advertise(&opts.device_name, local_port)?;

    println!(
        "Magic Screen Receiver '{}' listening on TCP {} (mDNS {})",
        opts.device_name,
        local_port,
        Wire::SERVICE
    );
    println!(
        "Advertising {}x{} @ {}x scale. Waiting for host...",
        opts.size.width, opts.size.height, opts.size.scale
    );

    let secrets: Arc<dyn SecretStore> = Arc::new(FileSecretStore::open_default());

    for incoming in listener.incoming() {
        let Ok(stream) = incoming else { continue };
        let peer_addr = stream
            .peer_addr()
            .map(|a| a.to_string())
            .unwrap_or_else(|_| "unknown".into());
        println!("Incoming connection from {peer_addr}");

        let mut cfg = LinkConfig::receiver(
            Peer::new(opts.device_id.clone(), opts.device_name.clone()),
            opts.size,
        );
        cfg.reply_codec = opts.preferred_codec.clone();
        cfg.reply_max_w = opts.max_w;
        cfg.reply_max_h = opts.max_h;

        let Ok((handle, events)) = Link::start(stream, cfg, Arc::clone(&secrets)) else {
            continue;
        };

        let mut dec = VideoDecoder::new();
        for ev in events {
            match ev {
                Event::Compare { code, peer } => {
                    print!(
                        "Pair with '{}'? Confirm code [{}] matches on host (y/N): ",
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
                        break;
                    }
                }
                Event::Ready { peer, .. } => {
                    println!("Paired & streaming from '{}'!", peer.name);
                }
                Event::Message(Kind::Video, body) => {
                    if let Some(frame) = Frame::unpack(&body) {
                        match dec.feed(&frame) {
                            Ok(()) => {
                                let _ = handle.send(Kind::Ack, &frame.number.to_be_bytes());
                            }
                            Err(need_key) => {
                                if need_key {
                                    let _ = handle.send(Kind::NeedKey, &[]);
                                }
                            }
                        }
                    }
                }
                Event::Message(_, _) => {}
                Event::Closed(reason) => {
                    dec.stop();
                    if let Some(r) = reason {
                        println!("Session ended: {r}");
                    } else {
                        println!("Session ended cleanly.");
                    }
                    break;
                }
            }
        }
        println!("Waiting for next host...");
    }

    Ok(())
}
