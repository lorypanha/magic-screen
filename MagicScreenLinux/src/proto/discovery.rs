//! mDNS-SD discovery & advertisement for `_magicscreen._tcp.local.` on port 52931.

use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};

use crate::proto::link::Wire;

/// A Magic Screen receiver discovered on the local network.
#[derive(Debug, Clone)]
pub struct DiscoveredPeer {
    pub name: String,
    pub fullname: String,
    pub addrs: Vec<SocketAddr>,
}

/// Wrapper around `mdns_sd::ServiceDaemon` for browsing and advertising Magic Screen.
pub struct Discovery {
    daemon: ServiceDaemon,
    registered_fullname: Option<String>,
}

impl Discovery {
    pub fn new() -> Result<Self, String> {
        let daemon = ServiceDaemon::new().map_err(|e| format!("mdns daemon init failed: {e}"))?;
        Ok(Self {
            daemon,
            registered_fullname: None,
        })
    }

    /// Advertises this Linux device as a Magic Screen receiver on `_magicscreen._tcp.local.`.
    pub fn advertise(&mut self, instance_name: &str, port: u16) -> Result<(), String> {
        let host_name = format!(
            "{}.local.",
            instance_name
                .chars()
                .map(|c| if c.is_ascii_alphanumeric() || c == '-' {
                    c
                } else {
                    '-'
                })
                .collect::<String>()
        );
        let props: HashMap<String, String> = HashMap::new();
        let info = ServiceInfo::new(
            Wire::SERVICE,
            instance_name,
            &host_name,
            "",
            port,
            Some(props),
        )
        .map_err(|e| format!("mdns service info error: {e}"))?
        .enable_addr_auto();

        let fullname = info.get_fullname().to_string();
        self.daemon
            .register(info)
            .map_err(|e| format!("mdns register failed: {e}"))?;
        self.registered_fullname = Some(fullname);
        Ok(())
    }

    /// Browses for Magic Screen receivers on the LAN for `timeout`.
    pub fn browse(&self, timeout: Duration) -> Result<Vec<DiscoveredPeer>, String> {
        let rx = self
            .daemon
            .browse(Wire::SERVICE)
            .map_err(|e| format!("mdns browse failed: {e}"))?;

        let deadline = Instant::now() + timeout;
        let mut found: HashMap<String, DiscoveredPeer> = HashMap::new();

        while Instant::now() < deadline {
            let remaining = deadline.saturating_duration_since(Instant::now());
            let wait = remaining.min(Duration::from_millis(200));
            match rx.recv_timeout(wait) {
                Ok(ServiceEvent::ServiceResolved(info)) => {
                    let fullname = info.get_fullname().to_string();
                    let name = fullname
                        .strip_suffix(&format!(".{}", Wire::SERVICE))
                        .unwrap_or(&fullname)
                        .to_string();
                    let port = info.get_port();
                    let mut addrs: Vec<SocketAddr> = info
                        .get_addresses()
                        .iter()
                        .map(|ip: &IpAddr| SocketAddr::new(*ip, port))
                        .collect();
                    // Prefer IPv4 addresses first for reliability.
                    addrs.sort_by_key(|a| if a.is_ipv4() { 0 } else { 1 });
                    if !addrs.is_empty() {
                        found.insert(
                            fullname.clone(),
                            DiscoveredPeer {
                                name,
                                fullname,
                                addrs,
                            },
                        );
                    }
                }
                Ok(_) => {}
                Err(_) => {}
            }
        }

        let _ = self.daemon.stop_browse(Wire::SERVICE);
        Ok(found.into_values().collect())
    }
}

impl Drop for Discovery {
    fn drop(&mut self) {
        if let Some(fullname) = self.registered_fullname.take() {
            let _ = self.daemon.unregister(&fullname);
        }
        let _ = self.daemon.shutdown();
    }
}
