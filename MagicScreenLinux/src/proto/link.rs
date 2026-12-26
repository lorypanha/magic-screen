//! Magic Screen Wire v4 encrypted link state machine.
//!
//! 100% byte-exact with `MagicScreen/Shared/Link.swift`:
//! - Curve25519 ephemeral key agreement with SHA-256 commit-reveal
//! - HKDF-SHA256 key derivation (`salt = host_nonce || receiver_nonce`,
//!   `info = "magic screen 1 <what>" || SHA256(transcript)`)
//! - AES-256-GCM authenticated framing (`nonce = 0x00000000 || u64_be(counter)`)
//! - HMAC-SHA256 returning-peer proof + 6-digit SAS code (`"%03d %03d"`)
//! - Keepalive `Ping`, clean `Bye`, unknown `Kind` skip in `Ready`, `TCP_NODELAY`

use std::io::{self, ErrorKind, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use aes_gcm::aead::Aead;
use aes_gcm::{Aes256Gcm, KeyInit, Nonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rand::rngs::OsRng;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use x25519_dalek::{PublicKey, StaticSecret};

use crate::proto::secrets::SecretStore;

type HmacSha256 = Hmac<Sha256>;

/// Wire v4 protocol constants matching `Wire` in `Link.swift`.
pub struct Wire;

impl Wire {
    pub const SERVICE: &'static str = "_magicscreen._tcp.local.";
    pub const PORT: u16 = 52931;
    pub const VERSION: i32 = 4;
    pub const OLDEST: i32 = 4;
    pub const MAX_HANDSHAKE_FRAME: usize = 4096;
    pub const MAX_READY_FRAME: usize = 24_000_000;
}

/// Encrypted message kinds matching `Kind` in `Link.swift`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Kind {
    Proof = 1,
    Agree = 2,
    Video = 3,
    Ack = 4,
    Size = 5,
    NeedKey = 6,
    Ping = 7,
    Bye = 8,
    Touch = 9,
    Pointer = 10,
    Cursor = 11,
    Brightness = 12,
}

impl Kind {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Proof),
            2 => Some(Self::Agree),
            3 => Some(Self::Video),
            4 => Some(Self::Ack),
            5 => Some(Self::Size),
            6 => Some(Self::NeedKey),
            7 => Some(Self::Ping),
            8 => Some(Self::Bye),
            9 => Some(Self::Touch),
            10 => Some(Self::Pointer),
            11 => Some(Self::Cursor),
            12 => Some(Self::Brightness),
            _ => None,
        }
    }
}

/// Logical display size & scale sent in `Reply` and `Kind::Size`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ScreenSize {
    pub width: f64,
    pub height: f64,
    pub scale: f64,
}

impl ScreenSize {
    pub fn new(width: f64, height: f64, scale: f64) -> Self {
        Self {
            width,
            height,
            scale,
        }
    }

    pub fn is_sane(&self) -> bool {
        self.width.is_finite()
            && self.height.is_finite()
            && self.scale.is_finite()
            && (200.0..=4000.0).contains(&self.width)
            && (200.0..=4000.0).contains(&self.height)
            && (1.0..=4.0).contains(&self.scale)
    }
}

/// Peer identity and negotiated capabilities.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Peer {
    pub id: String,
    pub name: String,
    pub model: Option<String>,
    /// `"avc"` when the receiver requests H.264; `None` means HEVC.
    pub codec: Option<String>,
    /// `[max_width, max_height]` hardware decode ceiling at 60 fps.
    pub max_decode: Option<[i32; 2]>,
}

impl Peer {
    pub fn new(id: impl Into<String>, name: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            name: name.into(),
            model: None,
            codec: None,
            max_decode: None,
        }
    }
}

/// Events emitted by a running `Link`.
#[derive(Debug, Clone)]
pub enum Event {
    Compare {
        code: String,
        peer: Peer,
    },
    Ready {
        peer: Peer,
        size: Option<ScreenSize>,
    },
    Message(Kind, Vec<u8>),
    Closed(Option<String>),
}

/// Configuration for starting a `Link` as either host (`is_host = true`) or receiver (`is_host = false`).
#[derive(Debug, Clone)]
pub struct LinkConfig {
    pub is_host: bool,
    pub me: Peer,
    pub my_size: Option<ScreenSize>,
    pub speaks: i32,
    /// Host codecs advertised in `Hello.codecs`. Defaults to `Some(["hevc", "avc"])`.
    pub codecs: Option<Vec<String>>,
    /// Receiver OS tag sent in `Reply.os`. Defaults to `Some("linux")`.
    pub reply_os: Option<String>,
    /// Optional receiver codec preference sent in `Reply.codec` (e.g., `Some("avc")`).
    pub reply_codec: Option<String>,
    /// Optional receiver hardware decode ceiling (`Reply.maxW`, `Reply.maxH`).
    pub reply_max_w: Option<i32>,
    pub reply_max_h: Option<i32>,
}

impl LinkConfig {
    pub fn host(me: Peer) -> Self {
        Self {
            is_host: true,
            me,
            my_size: None,
            speaks: Wire::VERSION,
            codecs: Some(vec!["hevc".to_string(), "avc".to_string()]),
            reply_os: None,
            reply_codec: None,
            reply_max_w: None,
            reply_max_h: None,
        }
    }

    pub fn receiver(me: Peer, size: ScreenSize) -> Self {
        Self {
            is_host: false,
            me,
            my_size: Some(size),
            speaks: Wire::VERSION,
            codecs: None,
            reply_os: Some("linux".to_string()),
            reply_codec: None,
            reply_max_w: None,
            reply_max_h: None,
        }
    }
}

mod b64_bytes {
    use base64::engine::general_purpose::STANDARD;
    use base64::Engine;
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(bytes: &[u8], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&STANDARD.encode(bytes))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        let text = String::deserialize(d)?;
        STANDARD.decode(text).map_err(serde::de::Error::custom)
    }
}

#[derive(Serialize, Deserialize)]
struct Hello {
    v: i32,
    id: String,
    name: String,
    #[serde(with = "b64_bytes")]
    commit: Vec<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    codecs: Option<Vec<String>>,
}

#[derive(Serialize, Deserialize)]
struct Reply {
    v: i32,
    id: String,
    name: String,
    #[serde(with = "b64_bytes")]
    key: Vec<u8>,
    #[serde(with = "b64_bytes")]
    nonce: Vec<u8>,
    size: ScreenSize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    os: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    codec: Option<String>,
    #[serde(rename = "maxW", default, skip_serializing_if = "Option::is_none")]
    max_w: Option<i32>,
    #[serde(rename = "maxH", default, skip_serializing_if = "Option::is_none")]
    max_h: Option<i32>,
}

#[derive(Serialize, Deserialize)]
struct Reveal {
    #[serde(with = "b64_bytes")]
    key: Vec<u8>,
    #[serde(with = "b64_bytes")]
    nonce: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stage {
    Hello,
    Reply,
    Reveal,
    Proof,
    Comparing,
    Ready,
    Closed,
}

struct TxState {
    writer: TcpStream,
    send_key: Option<Aes256Gcm>,
    sent: u64,
    closed: bool,
}

impl TxState {
    fn write_frame(&mut self, payload: &[u8]) -> io::Result<()> {
        if self.closed {
            return Err(io::Error::new(ErrorKind::BrokenPipe, "link closed"));
        }
        let head = (payload.len() as u32).to_be_bytes();
        self.writer.write_all(&head)?;
        self.writer.write_all(payload)?;
        self.writer.flush()
    }

    fn send_encrypted(&mut self, raw_kind: u8, body: &[u8]) -> io::Result<()> {
        if self.closed {
            return Err(io::Error::new(ErrorKind::BrokenPipe, "link closed"));
        }
        let Some(cipher) = &self.send_key else {
            return Err(io::Error::new(ErrorKind::NotConnected, "not locked"));
        };
        let mut plain = Vec::with_capacity(1 + body.len());
        plain.push(raw_kind);
        plain.extend_from_slice(body);
        let nonce_bytes = make_nonce(self.sent);
        let sealed = cipher
            .encrypt(Nonce::from_slice(&nonce_bytes), plain.as_slice())
            .map_err(|_| io::Error::new(ErrorKind::Other, "aes-gcm seal failed"))?;
        self.sent += 1;
        self.write_frame(&sealed)
    }
}

struct ProtoState {
    stage: Stage,
    config: LinkConfig,
    secrets: Arc<dyn SecretStore>,
    my_secret: StaticSecret,
    my_public: PublicKey,
    my_nonce: [u8; 32],
    peer: Option<Peer>,
    peer_size: Option<ScreenSize>,
    commit: Vec<u8>,
    transcript: Vec<u8>,
    recv_key: Option<Aes256Gcm>,
    received: u64,
    new_secret: Vec<u8>,
    code: String,
    they_know_us: bool,
    they_trust_old_secret: bool,
    peer_judged: bool,
    judged: bool,
    i_agree: bool,
    they_agree: bool,
    events: Sender<Event>,
}

impl ProtoState {
    fn send_plain<T: Serialize>(&mut self, tx: &Mutex<TxState>, msg: &T) -> io::Result<()> {
        let bytes = serde_json::to_vec(msg)
            .map_err(|e| io::Error::new(ErrorKind::InvalidData, e.to_string()))?;
        self.transcript.extend_from_slice(&bytes);
        tx.lock().unwrap().write_frame(&bytes)
    }

    fn proof_text(&self, mac_side: bool) -> Vec<u8> {
        let prefix = if mac_side { b"mac".as_slice() } else { b"ipad".as_slice() };
        let mut out = Vec::with_capacity(prefix.len() + self.transcript.len());
        out.extend_from_slice(prefix);
        out.extend_from_slice(&self.transcript);
        out
    }

    fn lock(
        &mut self,
        tx: &Mutex<TxState>,
        their_key: &[u8],
        mac_nonce: &[u8],
        pad_nonce: &[u8],
    ) -> Result<(), &'static str> {
        if their_key.len() != 32 {
            return Err("invalid peer key length");
        }
        let mut pk_bytes = [0u8; 32];
        pk_bytes.copy_from_slice(their_key);
        let their_pk = PublicKey::from(pk_bytes);
        let shared = self.my_secret.diffie_hellman(&their_pk);

        let transcript_hash = Sha256::digest(&self.transcript).to_vec();
        self.transcript = transcript_hash;

        let mut salt = Vec::with_capacity(mac_nonce.len() + pad_nonce.len());
        salt.extend_from_slice(mac_nonce);
        salt.extend_from_slice(pad_nonce);
        let hk = Hkdf::<Sha256>::new(Some(&salt), shared.as_bytes());

        let derive = |what: &str| -> [u8; 32] {
            let mut info = format!("magic screen 1 {what}").into_bytes();
            info.extend_from_slice(&self.transcript);
            let mut okm = [0u8; 32];
            hk.expand(&info, &mut okm)
                .expect("32-byte HKDF expand cannot fail");
            okm
        };

        let send_raw = derive(if self.config.is_host { "to ipad" } else { "to mac" });
        let recv_raw = derive(if self.config.is_host { "to mac" } else { "to ipad" });
        self.new_secret = derive("remember").to_vec();
        let code_raw = derive("code");
        let n = u64::from_be_bytes([
            code_raw[0],
            code_raw[1],
            code_raw[2],
            code_raw[3],
            code_raw[4],
            code_raw[5],
            code_raw[6],
            code_raw[7],
        ]) % 1_000_000;
        self.code = format!("{:03} {:03}", n / 1000, n % 1000);

        let send_cipher = Aes256Gcm::new_from_slice(&send_raw).expect("32-byte AES key");
        let recv_cipher = Aes256Gcm::new_from_slice(&recv_raw).expect("32-byte AES key");
        self.recv_key = Some(recv_cipher);
        {
            let mut t = tx.lock().unwrap();
            t.send_key = Some(send_cipher);
        }

        self.stage = Stage::Proof;

        let peer_id = self.peer.as_ref().map(|p| p.id.as_str()).unwrap_or("");
        let old_secret = self.secrets.secret(peer_id).unwrap_or_else(|| {
            let mut rnd = vec![0u8; 32];
            OsRng.fill_bytes(&mut rnd);
            rnd
        });
        let mut mac =
            <HmacSha256 as Mac>::new_from_slice(&old_secret).map_err(|_| "hmac init failed")?;
        mac.update(&self.proof_text(self.config.is_host));
        let tag = mac.finalize().into_bytes();
        tx.lock()
            .unwrap()
            .send_encrypted(Kind::Proof as u8, &tag)
            .map_err(|_| "failed sending proof")?;
        Ok(())
    }

    fn open(&mut self, data: &[u8]) -> Result<Vec<u8>, &'static str> {
        let Some(cipher) = &self.recv_key else {
            return Err("not locked");
        };
        if data.len() <= 16 {
            return Err("short ciphertext");
        }
        let nonce_bytes = make_nonce(self.received);
        self.received += 1;
        cipher
            .decrypt(Nonce::from_slice(&nonce_bytes), data)
            .map_err(|_| "aes-gcm open failed")
    }

    fn settle(&mut self) {
        if self.stage != Stage::Comparing || !self.peer_judged {
            return;
        }
        if self.they_know_us && self.they_trust_old_secret {
            self.become_ready();
            return;
        }
        if self.i_agree && self.they_agree {
            if let Some(peer) = &self.peer {
                self.secrets.save(&peer.id, &self.new_secret);
            }
            self.become_ready();
            return;
        }
        if !self.judged {
            self.judged = true;
            if let Some(peer) = self.peer.clone() {
                let _ = self.events.send(Event::Compare {
                    code: self.code.clone(),
                    peer,
                });
            }
        }
    }

    fn become_ready(&mut self) {
        self.stage = Stage::Ready;
        if let Some(peer) = self.peer.clone() {
            let _ = self.events.send(Event::Ready {
                peer,
                size: self.peer_size,
            });
        }
    }

    fn close(&mut self, tx: &Mutex<TxState>, reason: Option<String>) {
        if self.stage == Stage::Closed {
            return;
        }
        self.stage = Stage::Closed;
        {
            let mut t = tx.lock().unwrap();
            t.closed = true;
            let _ = t.writer.shutdown(Shutdown::Both);
        }
        let _ = self.events.send(Event::Closed(reason));
    }

    fn handle_frame(&mut self, tx: &Mutex<TxState>, data: &[u8]) -> Result<(), Option<String>> {
        match self.stage {
            Stage::Hello => {
                let h: Hello = serde_json::from_slice(data)
                    .map_err(|_| Some("The link could not be secured. Try again.".into()))?;
                let my_size = self
                    .config
                    .my_size
                    .unwrap_or_else(|| ScreenSize::new(1920.0, 1080.0, 1.0));
                if h.v < Wire::OLDEST {
                    let _ = self.send_plain(
                        tx,
                        &Reply {
                            v: self.config.speaks,
                            id: self.config.me.id.clone(),
                            name: self.config.me.name.clone(),
                            key: Vec::new(),
                            nonce: Vec::new(),
                            size: my_size,
                            os: self.config.reply_os.clone(),
                            model: None,
                            codec: None,
                            max_w: None,
                            max_h: None,
                        },
                    );
                    return Err(Some("Update Magic Screen on both devices.".into()));
                }
                let truncated_name: String = h.name.chars().take(60).collect();
                self.peer = Some(Peer::new(h.id, truncated_name));
                self.commit = h.commit;
                self.transcript.extend_from_slice(data);
                self.stage = Stage::Reveal;

                let host_supports_avc = h
                    .codecs
                    .as_ref()
                    .map(|c| c.iter().any(|x| x == "avc"))
                    .unwrap_or(false);
                let negotiated_codec = match self.config.reply_codec.as_deref() {
                    Some("avc") if host_supports_avc => Some("avc".to_string()),
                    _ => None,
                };

                self.send_plain(
                    tx,
                    &Reply {
                        v: h.v.min(self.config.speaks),
                        id: self.config.me.id.clone(),
                        name: self.config.me.name.clone(),
                        key: self.my_public.as_bytes().to_vec(),
                        nonce: self.my_nonce.to_vec(),
                        size: my_size,
                        os: self.config.reply_os.clone(),
                        model: None,
                        codec: negotiated_codec,
                        max_w: self.config.reply_max_w,
                        max_h: self.config.reply_max_h,
                    },
                )
                .map_err(|_| Some("The link was cut.".into()))?;
                Ok(())
            }
            Stage::Reply => {
                let r: Reply = serde_json::from_slice(data)
                    .map_err(|_| Some("The link could not be secured. Try again.".into()))?;
                if r.v < Wire::OLDEST || r.v > self.config.speaks || r.key.is_empty() {
                    return Err(Some("Update Magic Screen on both devices.".into()));
                }
                if !r.size.is_sane() {
                    return Err(Some("The link could not be secured. Try again.".into()));
                }
                let max_decode = match (r.max_w, r.max_h) {
                    (Some(w), Some(h)) if (320..=8192).contains(&w) && (240..=8192).contains(&h) => {
                        Some([w, h])
                    }
                    _ => None,
                };
                let truncated_name: String = r.name.chars().take(60).collect();
                let model = if r.os.as_deref() == Some("android") {
                    Some(r.model.unwrap_or_default().chars().take(60).collect())
                } else {
                    None
                };
                let codec = if r.codec.as_deref() == Some("avc") {
                    Some("avc".to_string())
                } else {
                    None
                };
                self.peer = Some(Peer {
                    id: r.id,
                    name: truncated_name,
                    model,
                    codec,
                    max_decode,
                });
                self.peer_size = Some(r.size);
                self.transcript.extend_from_slice(data);

                self.send_plain(
                    tx,
                    &Reveal {
                        key: self.my_public.as_bytes().to_vec(),
                        nonce: self.my_nonce.to_vec(),
                    },
                )
                .map_err(|_| Some("The link was cut.".into()))?;

                let my_nonce = self.my_nonce;
                self.lock(tx, &r.key, &my_nonce, &r.nonce)
                    .map_err(|_| Some("The link could not be secured. Try again.".into()))?;
                Ok(())
            }
            Stage::Reveal => {
                let r: Reveal = serde_json::from_slice(data)
                    .map_err(|_| Some("The link could not be secured. Try again.".into()))?;
                let mut h = Sha256::new();
                h.update(&r.key);
                h.update(&r.nonce);
                if h.finalize().as_slice() != self.commit.as_slice() {
                    return Err(Some("The link could not be secured. Try again.".into()));
                }
                self.transcript.extend_from_slice(data);
                let my_nonce = self.my_nonce;
                self.lock(tx, &r.key, &r.nonce, &my_nonce)
                    .map_err(|_| Some("The link could not be secured. Try again.".into()))?;
                Ok(())
            }
            Stage::Proof | Stage::Comparing | Stage::Ready => {
                let plain = self
                    .open(data)
                    .map_err(|_| Some("The link could not be secured. Try again.".into()))?;
                let Some(&first) = plain.first() else {
                    return Err(Some("The link could not be secured. Try again.".into()));
                };
                let Some(kind) = Kind::from_u8(first) else {
                    if self.stage == Stage::Ready {
                        // Unknown future Kind in Ready stage: skip safely.
                        return Ok(());
                    }
                    return Err(Some("The link could not be secured. Try again.".into()));
                };
                let body = &plain[1..];
                if kind == Kind::Ping {
                    return Ok(());
                }
                if kind == Kind::Bye {
                    return Err(None);
                }
                match (self.stage, kind) {
                    (Stage::Proof, Kind::Proof) => {
                        let peer_id = self.peer.as_ref().map(|p| p.id.as_str()).unwrap_or("");
                        if let Some(secret) = self.secrets.secret(peer_id) {
                            if let Ok(mut mac) = <HmacSha256 as Mac>::new_from_slice(&secret) {
                                mac.update(&self.proof_text(!self.config.is_host));
                                if mac.verify_slice(body).is_ok() {
                                    self.they_know_us = true;
                                }
                            }
                        }
                        let agree_byte = if self.they_know_us { 1u8 } else { 0u8 };
                        tx.lock()
                            .unwrap()
                            .send_encrypted(Kind::Agree as u8, &[agree_byte])
                            .map_err(|_| Some("The link was cut.".into()))?;
                        self.stage = Stage::Comparing;
                        self.judged = false;
                        self.settle();
                        Ok(())
                    }
                    (Stage::Proof, Kind::Agree) | (Stage::Comparing, Kind::Agree) => {
                        if body.first() == Some(&1) && !self.peer_judged {
                            self.they_trust_old_secret = true;
                        } else if body.first() == Some(&2) {
                            self.they_agree = true;
                        }
                        self.peer_judged = true;
                        self.settle();
                        Ok(())
                    }
                    (Stage::Ready, _) => {
                        let _ = self.events.send(Event::Message(kind, body.to_vec()));
                        Ok(())
                    }
                    _ => Err(Some("The link could not be secured. Try again.".into())),
                }
            }
            Stage::Closed => Ok(()),
        }
    }
}

/// Thread-safe handle to control an active `Link`.
#[derive(Clone)]
pub struct LinkHandle {
    state: Arc<Mutex<ProtoState>>,
    tx: Arc<Mutex<TxState>>,
}

impl LinkHandle {
    /// Confirms that the 6-digit SAS code matches the peer's display.
    pub fn agree(&self) {
        let mut st = self.state.lock().unwrap();
        if st.stage != Stage::Comparing || st.i_agree {
            return;
        }
        st.i_agree = true;
        if self
            .tx
            .lock()
            .unwrap()
            .send_encrypted(Kind::Agree as u8, &[2])
            .is_err()
        {
            st.close(&self.tx, Some("The link was cut.".into()));
            return;
        }
        st.settle();
    }

    /// Sends an encrypted Wire v4 message of the given `Kind`.
    pub fn send(&self, kind: Kind, body: &[u8]) -> io::Result<()> {
        self.send_raw(kind as u8, body)
    }

    /// Sends an encrypted message with an arbitrary raw kind byte (used for forward-compat testing).
    pub fn send_raw(&self, raw_kind: u8, body: &[u8]) -> io::Result<()> {
        self.tx.lock().unwrap().send_encrypted(raw_kind, body)
    }

    /// Sends `Kind::Bye` and closes the link cleanly.
    pub fn stop(&self) {
        let mut st = self.state.lock().unwrap();
        if st.stage == Stage::Closed {
            return;
        }
        let _ = self.tx.lock().unwrap().send_encrypted(Kind::Bye as u8, &[]);
        st.close(&self.tx, None);
    }

    /// Cuts the link immediately without sending `Kind::Bye`.
    pub fn cut(&self, reason: Option<String>) {
        let mut st = self.state.lock().unwrap();
        st.close(&self.tx, reason);
    }
}

/// Entrypoint for spawning a Wire v4 `Link` over a connected `TcpStream`.
pub struct Link;

impl Link {
    pub fn start(
        stream: TcpStream,
        config: LinkConfig,
        secrets: Arc<dyn SecretStore>,
    ) -> io::Result<(LinkHandle, Receiver<Event>)> {
        stream.set_nodelay(true)?;
        stream.set_read_timeout(Some(Duration::from_millis(500)))?;
        let writer = stream.try_clone()?;

        let my_secret = StaticSecret::random_from_rng(OsRng);
        let my_public = PublicKey::from(&my_secret);
        let mut my_nonce = [0u8; 32];
        OsRng.fill_bytes(&mut my_nonce);

        let (events_tx, events_rx) = mpsc::channel();
        let initial_stage = if config.is_host {
            Stage::Reply
        } else {
            Stage::Hello
        };

        let tx = Arc::new(Mutex::new(TxState {
            writer,
            send_key: None,
            sent: 0,
            closed: false,
        }));

        let state = Arc::new(Mutex::new(ProtoState {
            stage: initial_stage,
            config,
            secrets,
            my_secret,
            my_public,
            my_nonce,
            peer: None,
            peer_size: None,
            commit: Vec::new(),
            transcript: Vec::new(),
            recv_key: None,
            received: 0,
            new_secret: Vec::new(),
            code: String::new(),
            they_know_us: false,
            they_trust_old_secret: false,
            peer_judged: false,
            judged: false,
            i_agree: false,
            they_agree: false,
            events: events_tx,
        }));

        // Host immediately sends Hello upon opening.
        {
            let mut st = state.lock().unwrap();
            if st.config.is_host {
                let mut hasher = Sha256::new();
                hasher.update(st.my_public.as_bytes());
                hasher.update(&st.my_nonce);
                let commit = hasher.finalize().to_vec();
                let hello = Hello {
                    v: st.config.speaks,
                    id: st.config.me.id.clone(),
                    name: st.config.me.name.clone(),
                    commit,
                    codecs: st.config.codecs.clone(),
                };
                if st.send_plain(&tx, &hello).is_err() {
                    st.close(&tx, Some("The link was cut.".into()));
                }
            }
        }

        let handle = LinkHandle {
            state: Arc::clone(&state),
            tx: Arc::clone(&tx),
        };

        thread::Builder::new()
            .name("magicscreen-link".into())
            .spawn(move || reader_loop(stream, state, tx))?;

        Ok((handle, events_rx))
    }
}

fn reader_loop(mut reader: TcpStream, state: Arc<Mutex<ProtoState>>, tx: Arc<Mutex<TxState>>) {
    let mut last_heard = Instant::now();
    let mut last_ping = Instant::now();
    let mut len_buf = [0u8; 4];

    loop {
        if !read_exact_loop(&mut reader, &mut len_buf, &state, &tx, &mut last_heard, &mut last_ping)
        {
            return;
        }
        let n = u32::from_be_bytes(len_buf) as usize;
        let max_len = {
            let st = state.lock().unwrap();
            if st.stage == Stage::Closed {
                return;
            }
            if st.stage == Stage::Ready {
                Wire::MAX_READY_FRAME
            } else {
                Wire::MAX_HANDSHAKE_FRAME
            }
        };
        if n == 0 || n > max_len {
            let mut st = state.lock().unwrap();
            st.close(&tx, Some("The other device sent something unexpected.".into()));
            return;
        }

        let mut payload = vec![0u8; n];
        if !read_exact_loop(&mut reader, &mut payload, &state, &tx, &mut last_heard, &mut last_ping)
        {
            return;
        }
        last_heard = Instant::now();

        let mut st = state.lock().unwrap();
        if st.stage == Stage::Closed {
            return;
        }
        if let Err(reason) = st.handle_frame(&tx, &payload) {
            st.close(&tx, reason);
            return;
        }
    }
}

fn read_exact_loop(
    reader: &mut TcpStream,
    buf: &mut [u8],
    state: &Arc<Mutex<ProtoState>>,
    tx: &Arc<Mutex<TxState>>,
    last_heard: &mut Instant,
    last_ping: &mut Instant,
) -> bool {
    let mut filled = 0usize;
    while filled < buf.len() {
        match reader.read(&mut buf[filled..]) {
            Ok(0) => {
                let mut st = state.lock().unwrap();
                st.close(tx, Some("The link was cut.".into()));
                return false;
            }
            Ok(k) => {
                filled += k;
                *last_heard = Instant::now();
            }
            Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::TimedOut => {
                let mut st = state.lock().unwrap();
                if st.stage == Stage::Closed {
                    return false;
                }
                if last_heard.elapsed() > Duration::from_secs(6) {
                    st.close(tx, Some("The other device stopped answering.".into()));
                    return false;
                }
                if last_ping.elapsed() >= Duration::from_millis(1500)
                    && matches!(st.stage, Stage::Comparing | Stage::Ready)
                {
                    *last_ping = Instant::now();
                    if tx
                        .lock()
                        .unwrap()
                        .send_encrypted(Kind::Ping as u8, &[])
                        .is_err()
                    {
                        st.close(tx, Some("The link was cut.".into()));
                        return false;
                    }
                }
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => {
                let mut st = state.lock().unwrap();
                st.close(tx, Some("The link was cut.".into()));
                return false;
            }
        }
    }
    true
}

fn make_nonce(counter: u64) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[4..12].copy_from_slice(&counter.to_be_bytes());
    nonce
}
