use std::io::Read;
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::AtomicU32;
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use magicscreen::host::display::{DisplayBounds, DisplayServer, VirtualDisplay};
use magicscreen::host::encoder::{extract_next_frame, fit_size, FlowControl, VideoCodec};
use magicscreen::host::input::InputInjector;
use magicscreen::proto::{
    annex_b_to_avcc, avcc_to_annex_b, is_hevc_sets, Act, Event, FileSecretStore, Frame, Kind, Link,
    LinkConfig, MemorySecretStore, Peer, ScreenSize, SecretStore, Touch, Wire,
};

struct MeetResult {
    host_code: Option<String>,
    recv_code: Option<String>,
    host_ready: bool,
    recv_ready: bool,
    host_peer: Option<Peer>,
    host_size: Option<ScreenSize>,
    got_video: Option<Vec<u8>>,
    host_closed: bool,
    recv_closed: bool,
}

fn meet(
    host_mem: Arc<MemorySecretStore>,
    recv_mem: Arc<MemorySecretStore>,
    host_cfg: LinkConfig,
    recv_cfg: LinkConfig,
    agree_host: bool,
    agree_recv: bool,
    send_payload: bool,
) -> MeetResult {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
    let addr = listener.local_addr().expect("local_addr");

    let recv_thread = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let (handle, events) = Link::start(stream, recv_cfg, recv_mem).expect("recv Link::start");
        let mut code = None;
        let mut ready = false;
        let mut got_video = None;
        let mut closed = false;
        let deadline = Instant::now() + Duration::from_secs(4);

        while Instant::now() < deadline {
            match events.recv_timeout(Duration::from_millis(50)) {
                Ok(Event::Compare { code: c, .. }) => {
                    code = Some(c);
                    if agree_recv {
                        handle.agree();
                    }
                }
                Ok(Event::Ready { .. }) => {
                    ready = true;
                }
                Ok(Event::Message(Kind::Video, data)) => {
                    got_video = Some(data);
                }
                Ok(Event::Message(_, _)) => {}
                Ok(Event::Closed(_)) => {
                    closed = true;
                    break;
                }
                Err(_) => {
                    if !agree_host || !agree_recv {
                        // Wait a bit to confirm ready does not happen.
                        if code.is_some() && Instant::now() + Duration::from_millis(3200) > deadline
                        {
                            // keep briefly
                        }
                    }
                }
            }
        }
        handle.stop();
        (code, ready, got_video, closed)
    });

    let stream = TcpStream::connect(addr).expect("connect");
    let (handle, events) = Link::start(stream, host_cfg, host_mem).expect("host Link::start");

    let mut host_code = None;
    let mut host_ready = false;
    let mut host_peer = None;
    let mut host_size = None;
    let mut host_closed = false;
    let mut sent = false;

    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        match events.recv_timeout(Duration::from_millis(50)) {
            Ok(Event::Compare { code: c, .. }) => {
                host_code = Some(c);
                if agree_host {
                    handle.agree();
                } else {
                    thread::sleep(Duration::from_millis(150));
                    handle.stop();
                }
            }
            Ok(Event::Ready { peer, size }) => {
                host_ready = true;
                host_peer = Some(peer);
                host_size = size;
                if send_payload && !sent {
                    sent = true;
                    // Unknown future Kind (200) must be skipped safely in Ready stage.
                    let _ = handle.send_raw(200, &[1, 2, 3]);
                    // Large 3 MB video payload.
                    let _ = handle.send(Kind::Video, &vec![7u8; 3_000_000]);
                }
                // Give receiver time to process the 3 MB frame before sending Bye.
                thread::sleep(Duration::from_millis(250));
                handle.stop();
            }
            Ok(Event::Closed(_)) => {
                host_closed = true;
                break;
            }
            Ok(_) => {}
            Err(_) => {
                if (!agree_host || !agree_recv) && host_code.is_some() {
                    handle.stop();
                }
            }
        }
    }
    handle.stop();
    let (recv_code, recv_ready, got_video, recv_closed) = recv_thread.join().expect("recv join");

    MeetResult {
        host_code,
        recv_code,
        host_ready,
        recv_ready,
        host_peer,
        host_size,
        got_video,
        host_closed,
        recv_closed,
    }
}

#[test]
fn wire_v4_first_pairing_reconnect_and_security() {
    let host_mem = Arc::new(MemorySecretStore::new());
    let recv_mem = Arc::new(MemorySecretStore::new());

    // 1. First-time pairing: matching 6-digit SAS code, saved secret, 3 MB video frame, unknown Kind skipped, Bye clean close.
    let r = meet(
        Arc::clone(&host_mem),
        Arc::clone(&recv_mem),
        LinkConfig::host(Peer::new("linux-host", "Linux Host")),
        LinkConfig::receiver(
            Peer::new("pad", "iPad"),
            ScreenSize::new(1194.0, 834.0, 2.0),
        ),
        true,
        true,
        true,
    );
    assert!(r.host_code.is_some());
    assert_eq!(r.host_code, r.recv_code, "both sides must display identical 6-digit SAS code");
    assert_eq!(r.host_code.as_deref().unwrap().len(), 7, "format must be 'NNN NNN'");
    assert!(r.host_ready && r.recv_ready);
    assert_eq!(r.host_size, Some(ScreenSize::new(1194.0, 834.0, 2.0)));
    assert_eq!(
        r.got_video.as_ref().map(|v| v.len()),
        Some(3_000_000),
        "unknown future Kind skipped and 3 MB frame delivered intact"
    );
    assert!(r.host_closed && r.recv_closed, "Bye closes both ends cleanly");
    assert!(host_mem.secret("pad").is_some());
    assert_eq!(
        host_mem.secret("pad"),
        recv_mem.secret("linux-host"),
        "both sides persist identical 32-byte pairing secret"
    );

    // 2. Second-time reconnect: zero SAS code prompt!
    let r2 = meet(
        Arc::clone(&host_mem),
        Arc::clone(&recv_mem),
        LinkConfig::host(Peer::new("linux-host", "Linux Host")),
        LinkConfig::receiver(
            Peer::new("pad", "iPad"),
            ScreenSize::new(1194.0, 834.0, 2.0),
        ),
        true,
        true,
        false,
    );
    assert!(r2.host_code.is_none() && r2.recv_code.is_none(), "second connect needs no code");
    assert!(r2.host_ready && r2.recv_ready);

    // 3. Stranger using a known peer ID without secret still requires code confirmation.
    let r3 = meet(
        Arc::clone(&host_mem),
        Arc::new(MemorySecretStore::new()),
        LinkConfig::host(Peer::new("linux-host", "Linux Host")),
        LinkConfig::receiver(
            Peer::new("pad", "iPad"),
            ScreenSize::new(1194.0, 834.0, 2.0),
        ),
        false,
        true,
        false,
    );
    assert!(!r3.host_ready && !r3.recv_ready && r3.host_code.is_some());

    // 4. Wrong secret is rejected.
    let bad_mem = Arc::new(MemorySecretStore::new());
    bad_mem.save("linux-host", &[1u8; 32]);
    let r4 = meet(
        Arc::clone(&host_mem),
        bad_mem,
        LinkConfig::host(Peer::new("linux-host", "Linux Host")),
        LinkConfig::receiver(
            Peer::new("pad", "iPad"),
            ScreenSize::new(1194.0, 834.0, 2.0),
        ),
        false,
        true,
        false,
    );
    assert!(!r4.host_ready && !r4.recv_ready);
    assert_eq!(r4.host_code, r4.recv_code);

    // 5. One side agreeing alone cannot enter Ready.
    let r5 = meet(
        Arc::new(MemorySecretStore::new()),
        Arc::new(MemorySecretStore::new()),
        LinkConfig::host(Peer::new("linux-host", "Linux Host")),
        LinkConfig::receiver(
            Peer::new("pad", "iPad"),
            ScreenSize::new(1194.0, 834.0, 2.0),
        ),
        true,
        false,
        false,
    );
    assert!(!r5.host_ready && !r5.recv_ready);
}

#[test]
fn wire_v4_codec_and_decode_limit_negotiation() {
    // Receiver asks for AVC and reports maxW/maxH 1920x1200.
    let mut recv_cfg = LinkConfig::receiver(
        Peer::new("deck", "Steam Deck"),
        ScreenSize::new(1280.0, 800.0, 1.0),
    );
    recv_cfg.reply_codec = Some("avc".into());
    recv_cfg.reply_max_w = Some(1920);
    recv_cfg.reply_max_h = Some(1200);

    let r = meet(
        Arc::new(MemorySecretStore::new()),
        Arc::new(MemorySecretStore::new()),
        LinkConfig::host(Peer::new("host", "Linux")),
        recv_cfg,
        true,
        true,
        false,
    );
    assert!(r.host_ready && r.recv_ready);
    let peer = r.host_peer.expect("host learned peer");
    assert_eq!(peer.codec.as_deref(), Some("avc"));
    assert_eq!(peer.max_decode, Some([1920, 1200]));

    // Legacy host omitting `Hello.codecs` still pairs cleanly and receiver falls back to HEVC (codec = None).
    let mut legacy_host = LinkConfig::host(Peer::new("old-mac", "Mac"));
    legacy_host.codecs = None;
    let mut avc_recv = LinkConfig::receiver(
        Peer::new("deck", "Steam Deck"),
        ScreenSize::new(1280.0, 800.0, 1.0),
    );
    avc_recv.reply_codec = Some("avc".into());

    let r_legacy = meet(
        Arc::new(MemorySecretStore::new()),
        Arc::new(MemorySecretStore::new()),
        legacy_host,
        avc_recv,
        true,
        true,
        false,
    );
    assert!(r_legacy.host_ready && r_legacy.recv_ready);
    assert_eq!(
        r_legacy.host_peer.unwrap().codec,
        None,
        "legacy host without Hello.codecs must receive default HEVC (codec = None)"
    );

    // Version compatibility: newer speaks=9 works; outdated speaks=3 is rejected.
    assert_eq!(Wire::VERSION, 4);
    assert_eq!(Wire::PORT, 52931);
    assert_eq!(Wire::SERVICE, "_magicscreen._tcp.local.");
    let mut newer_host = LinkConfig::host(Peer::new("h", "Host"));
    newer_host.speaks = 9;
    let r_new = meet(
        Arc::new(MemorySecretStore::new()),
        Arc::new(MemorySecretStore::new()),
        newer_host,
        LinkConfig::receiver(Peer::new("p", "Pad"), ScreenSize::new(1024.0, 768.0, 2.0)),
        true,
        true,
        false,
    );
    assert!(r_new.host_ready && r_new.recv_ready);

    let mut old_host = LinkConfig::host(Peer::new("h", "Host"));
    old_host.speaks = 3;
    let r_old = meet(
        Arc::new(MemorySecretStore::new()),
        Arc::new(MemorySecretStore::new()),
        old_host,
        LinkConfig::receiver(Peer::new("p", "Pad"), ScreenSize::new(1024.0, 768.0, 2.0)),
        true,
        true,
        false,
    );
    assert!(!r_old.host_ready && !r_old.recv_ready && r_old.host_closed && r_old.recv_closed);
}

#[test]
fn frame_pack_unpack_and_nal_conversion() {
    let f = Frame::new(70_000, vec![vec![1, 2], vec![3]], vec![9, 9, 9]);
    let packed = f.pack();
    let unpacked = Frame::unpack(&packed).expect("valid frame");
    assert_eq!(unpacked, f);
    assert!(unpacked.is_key());

    // Every truncated prefix before the picture bytes must be rejected.
    for cut in 0..(packed.len() - 3) {
        assert!(
            Frame::unpack(&packed[..cut]).is_none(),
            "truncated frame of len {cut} must be rejected"
        );
    }

    // Annex-B <-> AVCC round-trip.
    let annex_b = [
        0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1e, // SPS
        0x00, 0x00, 0x01, 0x68, 0xce, 0x38, 0x80, // PPS
    ];
    let avcc = annex_b_to_avcc(&annex_b);
    let back = avcc_to_annex_b(&avcc).expect("valid avcc");
    assert_eq!(
        back,
        vec![
            0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1e, 0x00, 0x00, 0x00, 0x01, 0x68, 0xce,
            0x38, 0x80
        ]
    );

    // HEVC vs AVC detection from parameter sets.
    assert!(is_hevc_sets(&[vec![0x40, 0x01], vec![0x42, 0x01], vec![0x44, 0x01]]));
    assert!(!is_hevc_sets(&[vec![0x67, 0x42], vec![0x68, 0xce]]));
}

#[test]
fn touch_pack_unpack_and_validation() {
    let t = Touch::new(Act::Scroll, 0.25, 0.75, -3.5, 12.0);
    let packed = t.pack();
    assert_eq!(packed.len(), 17);
    assert_eq!(Touch::unpack(&packed), Some(t));
    assert!(Touch::unpack(&packed[..16]).is_none(), "short touch rejected");
    assert!(Touch::unpack(&[0xFF; 17]).is_none(), "invalid Act rejected");
    assert!(Touch::unpack(&[0x00; 17]).is_none(), "Act 0 rejected");

    // NaN rejected.
    let mut nan_bytes = t.pack();
    nan_bytes[1..5].copy_from_slice(&f32::NAN.to_bits().to_be_bytes());
    assert!(Touch::unpack(&nan_bytes).is_none());

    // Out-of-range coordinates clamped.
    let clamped = Touch::unpack(&Touch::new(Act::Tap, -5.0, 2.5, -9999.0, 9999.0).pack()).unwrap();
    assert_eq!(clamped.x, 0.0);
    assert_eq!(clamped.y, 1.0);
    assert_eq!(clamped.dx, -2000.0);
    assert_eq!(clamped.dy, 2000.0);
}

#[test]
fn fit_size_matches_sharing_swift() {
    assert_eq!(fit_size(2560, 1600, None), (2560, 1600));
    assert_eq!(fit_size(1920, 1080, Some([1920, 1080])), (1920, 1080));
    assert_eq!(fit_size(2560, 1600, Some([100, 100])), (2560, 1600));
    assert_eq!(fit_size(2560, 1600, Some([1920, 1200])), (1920, 1200));
    assert_eq!(fit_size(1600, 2560, Some([1920, 1200])), (1200, 1920));
    assert_eq!(fit_size(2880, 1800, Some([1920, 1080])), (1728, 1080));
}

#[test]
fn helpers_flow_control_display_parsers_and_file_secrets() {
    // FlowControl
    let mut fc = FlowControl::new(14_000);
    assert!(fc.can_send());
    fc.on_sent();
    fc.on_sent();
    fc.on_sent();
    assert!(!fc.can_send());
    fc.on_congestion();
    assert!(fc.bitrate_kbps() < 14_000);
    fc.on_ack();
    assert!(fc.can_send());

    // cvt & xrandr parsers
    let cvt = "# 1920x1080 59.96 Hz (CVT 2.07M9) hsync: 67.16 kHz; pclk: 173.00 MHz\n\
               Modeline \"1920x1080_60.00\"  173.00  1920 2048 2248 2576  1080 1083 1088 1120 -hsync +vsync\n";
    let (mode, args) = VirtualDisplay::parse_cvt_modeline(cvt).expect("cvt parse");
    assert_eq!(mode, "1920x1080_60.00");
    assert_eq!(args.len(), 11);

    let xrandr = "Screen 0: minimum 320 x 200\n\
                  DP-1 connected primary 2560x1440+0+0\n\
                  HDMI-1 disconnected\n\
                  VIRTUAL1 disconnected\n";
    let (vout, prim) = VirtualDisplay::parse_xrandr_outputs(xrandr);
    assert_eq!(vout.as_deref(), Some("VIRTUAL1"));
    assert_eq!(prim, Some(("DP-1".into(), 2560)));

    // InputInjector coordinate mapping
    let inj = InputInjector::new(
        DisplayServer::X11,
        DisplayBounds {
            x: 2560,
            y: 0,
            width: 1920,
            height: 1080,
        },
    );
    assert_eq!(inj.map_point(0.0, 0.0), (2560, 0));
    assert_eq!(inj.map_point(1.0, 1.0), (2560 + 1919, 1079));

    // FileSecretStore round-trip & 0600 permissions
    let tmp = std::env::temp_dir().join(format!("magicscreen-test-{}.json", std::process::id()));
    let store = FileSecretStore::new(&tmp);
    store.save("peer-1", &[42u8; 32]);
    assert_eq!(store.secret("peer-1"), Some(vec![42u8; 32]));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&tmp).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
    let _ = std::fs::remove_file(&tmp);
}

#[test]
fn wire_v4_hello_json_wire_format() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();

    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut head = [0u8; 4];
        stream.read_exact(&mut head).unwrap();
        let len = u32::from_be_bytes(head) as usize;
        assert!(len > 0 && len <= Wire::MAX_HANDSHAKE_FRAME);
        let mut body = vec![0u8; len];
        stream.read_exact(&mut body).unwrap();
        body
    });

    let stream = TcpStream::connect(addr).unwrap();
    let (handle, _events) = Link::start(
        stream,
        LinkConfig::host(Peer::new("linux-1", "Linux Box")),
        Arc::new(MemorySecretStore::new()),
    )
    .unwrap();

    let raw_hello = server.join().unwrap();
    handle.cut(None);

    let v: serde_json::Value = serde_json::from_slice(&raw_hello).expect("valid Hello JSON");
    assert_eq!(v["v"], 4);
    assert_eq!(v["id"], "linux-1");
    assert_eq!(v["name"], "Linux Box");
    assert_eq!(v["codecs"], serde_json::json!(["hevc", "avc"]));
    assert!(v["commit"].as_str().unwrap().len() >= 43);
}

#[test]
fn encoder_extracts_multiple_access_units_without_coalescing() {
    // Two AVC access units in a single buffer:
    // Frame 0: SPS (0x67) + PPS (0x68) + IDR (0x65)
    // Frame 1: P-slice (0x41)
    // Trailing incomplete next NAL (0x41)
    let mut buf = vec![
        0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1e, // SPS
        0, 0, 0, 1, 0x68, 0xce, 0x38, 0x80, // PPS
        0, 0, 0, 1, 0x65, 0xaa, 0xbb, // IDR
        0, 0, 0, 1, 0x41, 0xcc, 0xdd, // P-frame
        0, 0, 0, 1, 0x41, 0xee, // trailing incomplete frame
    ];
    let mut cached = Vec::new();
    let num = AtomicU32::new(0);

    let f0 = extract_next_frame(&mut buf, VideoCodec::Avc, &mut cached, &num)
        .expect("frame 0 (IDR) extracted");
    assert_eq!(f0.number, 0);
    assert!(f0.is_key());
    assert_eq!(f0.sets.len(), 2);

    let f1 = extract_next_frame(&mut buf, VideoCodec::Avc, &mut cached, &num)
        .expect("frame 1 (P-frame) extracted separately");
    assert_eq!(f1.number, 1);
    assert!(!f1.is_key());
    assert!(f1.sets.is_empty());

    // Only the trailing incomplete NAL remains, so no third frame yet.
    assert!(extract_next_frame(&mut buf, VideoCodec::Avc, &mut cached, &num).is_none());
}
