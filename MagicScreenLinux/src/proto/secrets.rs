//! Per-peer shared secret storage (`~/.local/share/magicscreen/secrets.json` with `0600` perms).

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Trait matching Swift's `SecretStore` protocol.
pub trait SecretStore: Send + Sync {
    fn secret(&self, peer_id: &str) -> Option<Vec<u8>>;
    fn save(&self, peer_id: &str, secret: &[u8]);
}

/// In-memory secret store for tests and ephemeral sessions.
#[derive(Default)]
pub struct MemorySecretStore {
    map: Mutex<HashMap<String, Vec<u8>>>,
}

impl MemorySecretStore {
    pub fn new() -> Self {
        Self::default()
    }
}

impl SecretStore for MemorySecretStore {
    fn secret(&self, peer_id: &str) -> Option<Vec<u8>> {
        self.map.lock().ok()?.get(peer_id).cloned()
    }

    fn save(&self, peer_id: &str, secret: &[u8]) {
        if let Ok(mut m) = self.map.lock() {
            m.insert(peer_id.to_string(), secret.to_vec());
        }
    }
}

/// File-backed JSON secret store persisted with `0600` permissions on Unix.
pub struct FileSecretStore {
    path: PathBuf,
    lock: Mutex<()>,
}

impl FileSecretStore {
    /// Default path: `$XDG_DATA_HOME/magicscreen/secrets.json` or `~/.local/share/magicscreen/secrets.json`.
    pub fn default_path() -> PathBuf {
        if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
            if !xdg.is_empty() {
                return PathBuf::from(xdg).join("magicscreen").join("secrets.json");
            }
        }
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
        PathBuf::from(home)
            .join(".local")
            .join("share")
            .join("magicscreen")
            .join("secrets.json")
    }

    pub fn open_default() -> Self {
        Self::new(Self::default_path())
    }

    pub fn new<P: AsRef<Path>>(path: P) -> Self {
        Self {
            path: path.as_ref().to_path_buf(),
            lock: Mutex::new(()),
        }
    }

    fn load_map(&self) -> HashMap<String, String> {
        let Ok(text) = fs::read_to_string(&self.path) else {
            return HashMap::new();
        };
        serde_json::from_str(&text).unwrap_or_default()
    }

    fn write_map(&self, map: &HashMap<String, String>) {
        if let Some(parent) = self.path.parent() {
            let _ = fs::create_dir_all(parent);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
            }
        }
        let Ok(json) = serde_json::to_string_pretty(map) else {
            return;
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            if let Ok(mut f) = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&self.path)
            {
                let _ = f.write_all(json.as_bytes());
                let _ = fs::set_permissions(&self.path, fs::Permissions::from_mode(0o600));
            }
        }
        #[cfg(not(unix))]
        {
            let _ = fs::write(&self.path, json);
        }
    }
}

impl SecretStore for FileSecretStore {
    fn secret(&self, peer_id: &str) -> Option<Vec<u8>> {
        let _g = self.lock.lock().ok()?;
        let map = self.load_map();
        let encoded = map.get(peer_id)?;
        B64.decode(encoded).ok()
    }

    fn save(&self, peer_id: &str, secret: &[u8]) {
        let Ok(_g) = self.lock.lock() else { return };
        let mut map = self.load_map();
        map.insert(peer_id.to_string(), B64.encode(secret));
        self.write_map(&map);
    }
}
