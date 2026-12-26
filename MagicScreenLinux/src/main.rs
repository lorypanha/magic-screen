use std::env;
use std::fs;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::process;
use std::time::Duration;

use rand::rngs::OsRng;
use rand::RngCore;

use magicscreen::host::encoder::VideoCodec;
use magicscreen::host::{run_host, HostOptions};
use magicscreen::proto::{Discovery, ScreenSize, Wire};
use magicscreen::receiver::{run_receiver, ReceiverOptions};

fn print_usage() {
    eprintln!(
        "Magic Screen for Linux (Wire v{})\n\n\
         USAGE:\n  \
           magicscreen host [--codec avc|hevc] [--connect <ip:port>] [--name <name>]\n  \
           magicscreen receive [--width <W>] [--height <H>] [--scale <S>] [--codec avc|hevc] [--port <P>] [--name <name>]\n  \
           magicscreen list\n",
        Wire::VERSION
    );
}

fn default_hostname() -> String {
    if let Ok(h) = fs::read_to_string("/etc/hostname") {
        let trimmed = h.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    env::var("HOSTNAME")
        .or_else(|_| env::var("USER").map(|u| format!("{u}-linux")))
        .unwrap_or_else(|_| "Linux".to_string())
}

fn load_or_create_device_id() -> String {
    let dir = env::var("XDG_DATA_HOME")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(env::var("HOME").unwrap_or_else(|_| ".".into()))
                .join(".local")
                .join("share")
        })
        .join("magicscreen");
    let path = dir.join("device_id");
    if let Ok(existing) = fs::read_to_string(&path) {
        let id = existing.trim();
        if !id.is_empty() {
            return id.to_string();
        }
    }
    let mut bytes = [0u8; 16];
    OsRng.fill_bytes(&mut bytes);
    let id = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
    let _ = fs::create_dir_all(&dir);
    let _ = fs::write(&path, &id);
    id
}

fn parse_codec(s: &str) -> Result<VideoCodec, String> {
    match s.to_ascii_lowercase().as_str() {
        "avc" | "h264" => Ok(VideoCodec::Avc),
        "hevc" | "h265" => Ok(VideoCodec::Hevc),
        other => Err(format!("Unsupported codec '{other}' (expected avc or hevc)")),
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help" | "help") {
        print_usage();
        return;
    }

    let device_id = load_or_create_device_id();
    let default_name = default_hostname();

    let result = match args[0].as_str() {
        "list" => {
            match Discovery::new().and_then(|d| d.browse(Duration::from_secs(3))) {
                Ok(peers) => {
                    if peers.is_empty() {
                        println!("No Magic Screen receivers found on local network.");
                    } else {
                        for p in peers {
                            let addrs: Vec<String> =
                                p.addrs.iter().map(|a| a.to_string()).collect();
                            println!("{}  [{}]", p.name, addrs.join(", "));
                        }
                    }
                    Ok(())
                }
                Err(e) => Err(e),
            }
        }
        "host" => {
            let mut connect: Option<SocketAddr> = None;
            let mut force_codec: Option<VideoCodec> = None;
            let mut name = default_name;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--codec" => {
                        i += 1;
                        let val = args.get(i).ok_or("--codec requires a value");
                        match val.and_then(|v| parse_codec(v).map_err(|_| "invalid codec")) {
                            Ok(c) => force_codec = Some(c),
                            Err(e) => {
                                eprintln!("Error: {e}");
                                process::exit(2);
                            }
                        }
                    }
                    "--connect" => {
                        i += 1;
                        let Some(val) = args.get(i) else {
                            eprintln!("Error: --connect requires <ip:port>");
                            process::exit(2);
                        };
                        let addr_str = if val.contains(':') {
                            val.clone()
                        } else {
                            format!("{val}:{}", Wire::PORT)
                        };
                        match addr_str.parse::<SocketAddr>() {
                            Ok(a) => connect = Some(a),
                            Err(e) => {
                                eprintln!("Error: invalid address '{addr_str}': {e}");
                                process::exit(2);
                            }
                        }
                    }
                    "--name" => {
                        i += 1;
                        if let Some(v) = args.get(i) {
                            name = v.clone();
                        }
                    }
                    other => {
                        eprintln!("Unknown option for host: {other}");
                        print_usage();
                        process::exit(2);
                    }
                }
                i += 1;
            }
            run_host(HostOptions {
                connect,
                force_codec,
                device_name: name,
                device_id,
            })
        }
        "receive" => {
            let mut width = 1920.0f64;
            let mut height = 1080.0f64;
            let mut scale = 1.0f64;
            let mut port = Wire::PORT;
            let mut preferred_codec: Option<String> = None;
            let mut max_w: Option<i32> = None;
            let mut max_h: Option<i32> = None;
            let mut name = default_name;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--width" => {
                        i += 1;
                        width = args
                            .get(i)
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(width);
                    }
                    "--height" => {
                        i += 1;
                        height = args
                            .get(i)
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(height);
                    }
                    "--scale" => {
                        i += 1;
                        scale = args
                            .get(i)
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(scale);
                    }
                    "--port" => {
                        i += 1;
                        port = args
                            .get(i)
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(port);
                    }
                    "--codec" => {
                        i += 1;
                        if let Some(v) = args.get(i) {
                            match parse_codec(v) {
                                Ok(VideoCodec::Avc) => preferred_codec = Some("avc".into()),
                                Ok(VideoCodec::Hevc) => preferred_codec = None,
                                Err(e) => {
                                    eprintln!("Error: {e}");
                                    process::exit(2);
                                }
                            }
                        }
                    }
                    "--max-w" => {
                        i += 1;
                        max_w = args.get(i).and_then(|v| v.parse().ok());
                    }
                    "--max-h" => {
                        i += 1;
                        max_h = args.get(i).and_then(|v| v.parse().ok());
                    }
                    "--name" => {
                        i += 1;
                        if let Some(v) = args.get(i) {
                            name = v.clone();
                        }
                    }
                    other => {
                        eprintln!("Unknown option for receive: {other}");
                        print_usage();
                        process::exit(2);
                    }
                }
                i += 1;
            }
            let size = ScreenSize::new(width, height, scale);
            if !size.is_sane() {
                eprintln!(
                    "Error: invalid screen size {}x{} @ {}x (width/height 200..=4000, scale 1..=4)",
                    width, height, scale
                );
                process::exit(2);
            }
            run_receiver(ReceiverOptions {
                port,
                size,
                preferred_codec,
                max_w,
                max_h,
                device_name: name,
                device_id,
            })
        }
        other => {
            eprintln!("Unknown subcommand: {other}");
            print_usage();
            process::exit(2);
        }
    };

    if let Err(e) = result {
        eprintln!("Error: {e}");
        process::exit(1);
    }
}
