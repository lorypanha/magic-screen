//! Linux virtual display backend for Wayland (Sway/Hyprland/KDE/GNOME) and X11 (`xrandr` + `cvt`).

use std::process::Command;

/// Geometry of the virtual display on the desktop (pixels).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DisplayBounds {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

/// Detected Linux display server environment.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DisplayServer {
    WaylandSway,
    WaylandHyprland,
    WaylandKde,
    WaylandGnome,
    WaylandGeneric,
    X11,
    Unsupported,
}

impl DisplayServer {
    pub fn detect() -> Self {
        #[cfg(target_os = "linux")]
        {
            if std::env::var("WAYLAND_DISPLAY").is_ok() {
                if std::env::var("SWAYSOCK").is_ok() {
                    return Self::WaylandSway;
                }
                if std::env::var("HYPRLAND_INSTANCE_SIGNATURE").is_ok() {
                    return Self::WaylandHyprland;
                }
                let desktop = std::env::var("XDG_CURRENT_DESKTOP")
                    .unwrap_or_default()
                    .to_ascii_lowercase();
                if desktop.contains("kde") || desktop.contains("plasma") {
                    return Self::WaylandKde;
                }
                if desktop.contains("gnome") {
                    return Self::WaylandGnome;
                }
                return Self::WaylandGeneric;
            }
            if std::env::var("DISPLAY").is_ok() {
                return Self::X11;
            }
            Self::Unsupported
        }
        #[cfg(not(target_os = "linux"))]
        {
            Self::Unsupported
        }
    }

    pub fn is_wayland(self) -> bool {
        matches!(
            self,
            Self::WaylandSway
                | Self::WaylandHyprland
                | Self::WaylandKde
                | Self::WaylandGnome
                | Self::WaylandGeneric
        )
    }
}

/// Active virtual display handle; automatically tears down the virtual output on `Drop`.
pub struct VirtualDisplay {
    pub server: DisplayServer,
    pub output_name: String,
    pub mode_name: Option<String>,
    pub bounds: DisplayBounds,
    active: bool,
}

impl VirtualDisplay {
    /// Creates a virtual display matching `(width, height)` pixels.
    pub fn create(width: i32, height: i32) -> Result<Self, String> {
        let server = DisplayServer::detect();
        match server {
            DisplayServer::X11 => Self::create_x11(width, height),
            DisplayServer::WaylandSway => Self::create_sway(width, height),
            DisplayServer::WaylandHyprland => Self::create_hyprland(width, height),
            DisplayServer::WaylandKde
            | DisplayServer::WaylandGnome
            | DisplayServer::WaylandGeneric => Ok(Self {
                server,
                output_name: "wayland-portal".to_string(),
                mode_name: None,
                bounds: DisplayBounds {
                    x: 0,
                    y: 0,
                    width,
                    height,
                },
                active: true,
            }),
            DisplayServer::Unsupported => Err(
                "No supported Linux X11 or Wayland session detected (DISPLAY/WAYLAND_DISPLAY unset)"
                    .into(),
            ),
        }
    }

    /// Parses `cvt` output to extract `(mode_name, modeline_args)`.
    pub fn parse_cvt_modeline(cvt_stdout: &str) -> Option<(String, Vec<String>)> {
        for line in cvt_stdout.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("Modeline ") {
                let mut parts = rest.split_whitespace();
                let raw_name = parts.next()?.trim_matches('"').to_string();
                let args: Vec<String> = parts.map(|s| s.to_string()).collect();
                if !raw_name.is_empty() && args.len() >= 9 {
                    return Some((raw_name, args));
                }
            }
        }
        None
    }

    /// Finds a usable disconnected or `VIRTUAL*` output and primary output from `xrandr --query`.
    pub fn parse_xrandr_outputs(xrandr_stdout: &str) -> (Option<String>, Option<(String, i32)>) {
        let mut virtual_out: Option<String> = None;
        let mut fallback_disconnected: Option<String> = None;
        let mut primary: Option<(String, i32)> = None;

        for line in xrandr_stdout.lines() {
            let tokens: Vec<&str> = line.split_whitespace().collect();
            if tokens.len() < 2 {
                continue;
            }
            let name = tokens[0];
            let status = tokens[1];
            if status == "connected" {
                let is_primary = tokens.get(2) == Some(&"primary");
                let geom_tok = if is_primary {
                    tokens.get(3)
                } else {
                    tokens.get(2)
                };
                if let Some(geom) = geom_tok {
                    if let Some(w_str) = geom.split('x').next() {
                        if let Ok(w) = w_str.parse::<i32>() {
                            if is_primary || primary.is_none() {
                                primary = Some((name.to_string(), w));
                            }
                        }
                    }
                }
            } else if status == "disconnected" {
                if name.starts_with("VIRTUAL") && virtual_out.is_none() {
                    virtual_out = Some(name.to_string());
                } else if fallback_disconnected.is_none() {
                    fallback_disconnected = Some(name.to_string());
                }
            }
        }
        (virtual_out.or(fallback_disconnected), primary)
    }

    fn create_x11(width: i32, height: i32) -> Result<Self, String> {
        let q = Command::new("xrandr")
            .arg("--query")
            .output()
            .map_err(|e| format!("failed to run xrandr: {e}"))?;
        let q_out = String::from_utf8_lossy(&q.stdout);
        let (target_opt, primary_opt) = Self::parse_xrandr_outputs(&q_out);
        let output_name = target_opt.ok_or_else(|| {
            "No disconnected or VIRTUAL xrandr output found. Enable a virtual output or dummy plug."
                .to_string()
        })?;

        let cvt = Command::new("cvt")
            .args([&width.to_string(), &height.to_string(), "60"])
            .output()
            .map_err(|e| format!("failed to run cvt: {e}"))?;
        let cvt_out = String::from_utf8_lossy(&cvt.stdout);
        let (raw_name, modeline_args) =
            Self::parse_cvt_modeline(&cvt_out).ok_or("failed to parse cvt modeline")?;
        let mode_name = format!("MagicScreen_{raw_name}");

        let mut newmode = Command::new("xrandr");
        newmode.arg("--newmode").arg(&mode_name).args(&modeline_args);
        let _ = newmode.status();

        let add_ok = Command::new("xrandr")
            .args(["--addmode", &output_name, &mode_name])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if !add_ok {
            return Err(format!("xrandr --addmode failed for {output_name}"));
        }

        let mut enable = Command::new("xrandr");
        enable.args(["--output", &output_name, "--mode", &mode_name]);
        let offset_x = if let Some((ref prim_name, prim_w)) = primary_opt {
            enable.args(["--right-of", prim_name]);
            prim_w
        } else {
            0
        };
        let en_ok = enable.status().map(|s| s.success()).unwrap_or(false);
        if !en_ok {
            let _ = Command::new("xrandr")
                .args(["--delmode", &output_name, &mode_name])
                .status();
            let _ = Command::new("xrandr").args(["--rmmode", &mode_name]).status();
            return Err(format!("xrandr --output {output_name} enable failed"));
        }

        Ok(Self {
            server: DisplayServer::X11,
            output_name,
            mode_name: Some(mode_name),
            bounds: DisplayBounds {
                x: offset_x,
                y: 0,
                width,
                height,
            },
            active: true,
        })
    }

    fn create_sway(width: i32, height: i32) -> Result<Self, String> {
        let status = Command::new("swaymsg")
            .args(["create_output"])
            .status()
            .map_err(|e| format!("swaymsg create_output failed: {e}"))?;
        if !status.success() {
            return Err("swaymsg create_output returned non-zero".into());
        }
        let output_name = "HEADLESS-1".to_string();
        let mode = format!("{width}x{height}@60Hz");
        let _ = Command::new("swaymsg")
            .args(["output", &output_name, "resolution", &mode])
            .status();
        Ok(Self {
            server: DisplayServer::WaylandSway,
            output_name,
            mode_name: Some(mode),
            bounds: DisplayBounds {
                x: 0,
                y: 0,
                width,
                height,
            },
            active: true,
        })
    }

    fn create_hyprland(width: i32, height: i32) -> Result<Self, String> {
        let output_name = "MagicScreen-1".to_string();
        let status = Command::new("hyprctl")
            .args(["output", "create", "headless", &output_name])
            .status()
            .map_err(|e| format!("hyprctl output create headless failed: {e}"))?;
        if !status.success() {
            return Err("hyprctl output create headless returned non-zero".into());
        }
        let rule = format!("{output_name},{width}x{height}@60,auto,1");
        let _ = Command::new("hyprctl")
            .args(["keyword", "monitor", &rule])
            .status();
        Ok(Self {
            server: DisplayServer::WaylandHyprland,
            output_name,
            mode_name: None,
            bounds: DisplayBounds {
                x: 0,
                y: 0,
                width,
                height,
            },
            active: true,
        })
    }

    pub fn teardown(&mut self) {
        if !self.active {
            return;
        }
        self.active = false;
        match self.server {
            DisplayServer::X11 => {
                let _ = Command::new("xrandr")
                    .args(["--output", &self.output_name, "--off"])
                    .status();
                if let Some(ref mode) = self.mode_name {
                    let _ = Command::new("xrandr")
                        .args(["--delmode", &self.output_name, mode])
                        .status();
                    let _ = Command::new("xrandr").args(["--rmmode", mode]).status();
                }
            }
            DisplayServer::WaylandSway => {
                let _ = Command::new("swaymsg")
                    .args(["output", &self.output_name, "unplug"])
                    .status();
            }
            DisplayServer::WaylandHyprland => {
                let _ = Command::new("hyprctl")
                    .args(["output", "remove", &self.output_name])
                    .status();
            }
            _ => {}
        }
    }
}

impl Drop for VirtualDisplay {
    fn drop(&mut self) {
        self.teardown();
    }
}
